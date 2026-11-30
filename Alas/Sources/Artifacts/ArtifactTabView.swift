import AlasCore
import AppKit
import SwiftUI

/// An artifact in a center tab: the picked Version, the latest one, or the file on disk.
struct ArtifactTabView: View {
    let state: AppState
    let worktree: Worktree
    let tab: ArtifactTabState

    /// The tab's owner when it is the selected worktree's local owner; only then is
    /// the folder watched and the Working copy offered. Never for a kept tab: a
    /// live owner with the same key is a different owner.
    private var folderOwner: ArtifactFolderOwner? {
        guard tab.keptScope == nil else { return nil }
        return state.artifactFolderOwner(for: worktree).flatMap { $0.ownerKey == tab.ownerKey ? $0 : nil }
    }

    var body: some View {
        let library = tab.keptScope.map { state.host.artifacts.keptLibrary(scope: $0, ownerKey: tab.ownerKey) }
            ?? state.host.artifacts.library(forOwnerKey: tab.ownerKey)
        let owner = folderOwner
        content(library: library, owner: owner)
            .task(id: owner?.ownerKey) {
                guard let owner else { return }
                state.retainArtifactFolder(owner)
                // Runs until the tab disappears or its owner changes.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3600))
                }
                state.releaseArtifactFolder(owner)
            }
    }

    @ViewBuilder private func content(library: ArtifactLibrary, owner: ArtifactFolderOwner?) -> some View {
        let artifact = library.artifact(path: tab.path)
        // An unpublished file past the rail's cap still counts: the listing keeps its path.
        let workingCopyExists = owner != nil && (artifact != nil
            ? (library.workingCopyStates[tab.path] ?? .missing) != .missing
            : library.folder.contains(path: tab.path))
        if !library.isLoaded {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if artifact != nil || workingCopyExists {
            ArtifactContentView(
                state: state, worktree: worktree, tab: tab, library: library, artifact: artifact,
                workingCopyExists: workingCopyExists,
                ownerRoot: owner?.root,
                typography: ACPChatTypography(
                    fontFamily: state.config.agents.chatFontFamily,
                    fontSize: state.config.agents.chatFontSize
                ))
        } else {
            // A card mirrored from another instance can name an artifact this
            // library has not read yet.
            ArtifactUnavailableView()
                .task(id: tab.path) { await library.reload() }
        }
    }
}

private struct ArtifactContentView: View {
    let state: AppState
    let worktree: Worktree
    let tab: ArtifactTabState
    let library: ArtifactLibrary
    /// Nil for an Unpublished file, which only has its working copy.
    let artifact: Artifact?
    let workingCopyExists: Bool
    /// Where Save a Copy starts; nil for an owner that is not a live local one.
    let ownerRoot: URL?
    let typography: ACPChatTypography

    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme
    @State private var showsSource = false
    @State private var content: Data?
    @State private var contentKey: ContentKey?
    @State private var loadError: String?
    @State private var failure: String?
    @State private var isConfirmingRemoval = false
    @State private var keepHovered = false

    private enum Selection: Hashable {
        case workingCopy, latest, version(Int)
    }

    private enum ContentKey: Hashable {
        case version(path: String, number: Int)
        case workingCopy(path: String, revision: Int)
    }

    /// Working copy while it is picked, or when nothing else was asked for and
    /// there is no Version, and the file exists; otherwise the Version, so a
    /// file deleted from disk falls back to Latest. A card's numbered Version
    /// whose artifact is gone stays unavailable rather than showing whatever
    /// file now has its path.
    private var selection: Selection {
        if workingCopyExists && (tab.showsWorkingCopy || (artifact == nil && tab.version == nil)) {
            return .workingCopy
        }
        if let number = tab.version { return .version(number) }
        return .latest
    }

    var body: some View {
        switch selection {
        case .workingCopy:
            loadedContent(
                key: .workingCopy(path: tab.path, revision: library.folderRevision),
                kind: ArtifactKind.of(path: tab.path), byteSize: nil)
        case .version(let number) where number > (artifact?.latest.number ?? .max):
            // Published by another instance (a mirrored session's card) after
            // this library last read its index: read it again.
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: number) { await library.reload() }
        case .version(let number) where artifact != nil && artifact?.version(number) == nil:
            ContentUnavailableView {
                Label("Version no longer kept", systemImage: "doc.richtext")
            } description: {
                Text("Alas keeps the newest 20 versions of an artifact.")
            } actions: {
                Button("Show latest") { select(.latest) }
            }
        case .latest, .version:
            if let artifact {
                let shown = tab.version.flatMap(artifact.version) ?? artifact.latest
                loadedContent(
                    key: .version(path: tab.path, number: shown.number),
                    kind: artifact.kind, byteSize: shown.byteSize)
            } else {
                ArtifactUnavailableView()
            }
        }
    }

    private func loadedContent(key: ContentKey, kind: ArtifactKind, byteSize: Int?) -> some View {
        VStack(spacing: 0) {
            header(kind: kind)
            Divider()
            shownContent(kind: kind, byteSize: byteSize)
        }
        .alert(
            "Artifact action failed",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
        .confirmationDialog(
            "Remove \(artifact?.title ?? tab.title) from Kept?", isPresented: $isConfirmingRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove from Kept", role: .destructive, action: removeFromKept)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its versions are deleted.")
        }
        .task(id: key) {
            // A newer revision of the same working copy keeps showing the old bytes until the new ones load.
            if !Self.isRefresh(of: contentKey, to: key) {
                content = nil
                loadError = nil
            }
            do {
                let data: Data
                switch key {
                case .version(let path, let number): data = try await library.data(path: path, version: number)
                case .workingCopy(let path, _): data = try await library.workingCopyData(path: path)
                }
                // A superseded load must not overwrite the selection picked since.
                guard !Task.isCancelled else { return }
                // Any file in the folder bumps the revision; bytes that did not
                // change keep the loaded key, so the page is not rebuilt.
                if data == content, Self.isRefresh(of: contentKey, to: key) {
                    loadError = nil
                    return
                }
                content = data
                contentKey = key
                loadError = nil
            } catch {
                guard !Task.isCancelled else { return }
                content = nil
                contentKey = key
                loadError = (error as? ArtifactPublishError)?.message ?? "This artifact is no longer in the store."
            }
        }
    }

    private static func isRefresh(of old: ContentKey?, to new: ContentKey) -> Bool {
        guard case .workingCopy(let oldPath, _) = old, case .workingCopy(let newPath, _) = new else { return false }
        return oldPath == newPath
    }

    private func header(kind: ArtifactKind) -> some View {
        HStack(spacing: scale.space[3]) {
            Text(artifact?.title ?? (tab.path as NSString).lastPathComponent)
                .fontWeight(.semibold)
                .lineLimit(1)
            Spacer()
            if let artifact {
                Picker("Version", selection: Binding(get: { selection }, set: { select($0) })) {
                    if workingCopyExists {
                        Text("Working copy").tag(Selection.workingCopy)
                    }
                    Text("Latest (v\(artifact.latest.number))").tag(Selection.latest)
                    ForEach(artifact.versions.reversed()) { version in
                        Text("v\(version.number) · \(version.publishedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)))")
                            .tag(Selection.version(version.number))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if kind == .html || kind == .markdown {
                Toggle("Source", isOn: $showsSource)
                    .toggleStyle(.button)
            }
            if let artifact {
                keepButton(artifact)
            }
            exportMenu(kind: kind)
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
    }

    /// Keep for a live owner's published artifact. A kept tab's store holds
    /// only Kept artifacts, so there the button removes it from Kept.
    private func keepButton(_ artifact: Artifact) -> some View {
        let isKept = tab.keptScope != nil || artifact.isKept
        let help = isKept ? "Remove from Kept" : "Keep after its worktree or checkout is deleted"
        return Button {
            if tab.keptScope != nil {
                isConfirmingRemoval = true
            } else {
                run {
                    try await state.host.artifacts.setKept(ownerKey: tab.ownerKey, path: tab.path, kept: !artifact.isKept)
                }
            }
        } label: {
            Icon(name: isKept ? "pin.fill" : "pin", size: 13,
                 color: theme.color(isKept ? "accent" : keepHovered ? "fg" : "fg-faint"))
                .toolbarControlSurface(isLit: keepHovered)
        }
        .buttonStyle(.toolbarControl)
        .onHover { keepHovered = $0 }
        .help(help)
        .accessibilityLabel(isKept ? "Kept" : "Keep")
        .accessibilityHint(help)
    }

    /// Acts on the bytes shown, the working copy included.
    private func exportMenu(kind: ArtifactKind) -> some View {
        ToolbarMenuButton(iconName: "square.and.arrow.up", help: "Export") {
            Button("Save a Copy…", action: saveCopy)
            Button("Open in Browser", action: openInBrowser)
            if kind == .html || kind == .markdown {
                Button("Copy Source", action: copySource)
            }
        }
        .disabled(content == nil)
    }

    /// Named after the Version the shown bytes came from; plain for the working copy.
    private var exportName: String {
        var version: Int?
        if case .version(_, let number) = contentKey { version = number }
        return ArtifactExportName.fileName(path: tab.path, version: version)
    }

    private func saveCopy() {
        guard let content else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = exportName
        panel.directoryURL = ownerRoot ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try content.write(to: url, options: .atomic)
        } catch {
            failure = error.localizedDescription
        }
    }

    /// One directory per open, so two Versions of one file never replace each other's page.
    private func openInBrowser() {
        guard let content else { return }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-artifacts", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(exportName)
            try content.write(to: file, options: .atomic)
            FileSystemOpen.open(url: file)
        } catch {
            failure = error.localizedDescription
        }
    }

    private func copySource() {
        guard let content else { return }
        Clipboard.copy(String(decoding: content, as: UTF8.self))
    }

    /// The tab then shows its unavailable state: the kept store no longer lists the path.
    private func removeFromKept() {
        guard let scope = tab.keptScope else { return }
        run { try await state.host.artifacts.deleteKept(scope: scope, ownerKey: tab.ownerKey, path: tab.path) }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task { @MainActor in
            do {
                try await action()
            } catch let error as ArtifactPublishError {
                failure = error.message
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func shownContent(kind: ArtifactKind, byteSize: Int?) -> some View {
        if let loadError {
            ArtifactUnavailableView(message: loadError)
        } else if let content {
            let text = String(decoding: content, as: UTF8.self)
            if showsSource && (kind == .html || kind == .markdown) {
                ScrollView {
                    ACPSyntaxHighlightedText(text: text, sourcePath: tab.path)
                        .padding(scale.space[4])
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                switch kind {
                case .html:
                    ArtifactHTMLView(html: text, typography: typography)
                        .id(contentKey)
                case .markdown:
                    ScrollView {
                        ACPMarkdownText(raw: text, typography: typography)
                            .padding(scale.space[4])
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .image:
                    if let info = ImagePreviewInfo(data: content) {
                        ImagePreviewBody(info: info, name: tab.path)
                    } else {
                        ContentUnavailableView("This image can't be shown.", systemImage: "photo")
                    }
                case .other:
                    ContentUnavailableView(
                        "No preview",
                        systemImage: "doc",
                        description: Text(
                            "\(tab.path) · \(ByteCountFormatter.string(fromByteCount: Int64(byteSize ?? content.count), countStyle: .file))")
                    )
                }
            }
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func select(_ selection: Selection) {
        var version: Int?
        if case .version(let number) = selection { version = number }
        state.tabs.setArtifactSelection(
            ownerKey: tabsKey, tabId: tab.id, version: version, showsWorkingCopy: selection == .workingCopy)
    }

    /// The owner whose tabs hold this one: the shown owner's, which for a row
    /// of the Kept section is not the artifact's owner, else the artifact's.
    private var tabsKey: String {
        let candidates = [state.artifactFolderOwner(for: worktree)?.ownerKey, worktree.id, tab.ownerKey].compactMap { $0 }
        return candidates.first { key in state.tabs.tabs(forWorktree: key).contains { $0.id == tab.id } } ?? tab.ownerKey
    }
}

private struct ArtifactUnavailableView: View {
    var message = "This artifact is no longer in the store."

    var body: some View {
        ContentUnavailableView(
            "Artifact unavailable",
            systemImage: "doc.richtext",
            description: Text(message)
        )
    }
}
