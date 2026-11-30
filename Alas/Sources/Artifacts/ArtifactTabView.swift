import AlasCore
import AppKit
import SwiftUI

/// An artifact in a center tab: the picked Version, the latest one, or the file on disk.
struct ArtifactTabView: View {
    let state: AppState
    let worktree: Worktree
    let tab: ArtifactTabState

    /// The tab's owner when it is the selected worktree's local owner; only then is
    /// the folder watched and the Working copy offered.
    private var folderOwner: ArtifactFolderOwner? {
        state.artifactFolderOwner(for: worktree).flatMap { $0.ownerKey == tab.ownerKey ? $0 : nil }
    }

    var body: some View {
        let library = state.host.artifacts.library(forOwnerKey: tab.ownerKey)
        let owner = folderOwner
        content(library: library, watchesFolder: owner != nil)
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

    @ViewBuilder private func content(library: ArtifactLibrary, watchesFolder: Bool) -> some View {
        let artifact = library.artifact(path: tab.path)
        // An unpublished file past the rail's cap still counts: the listing keeps its path.
        let workingCopyExists = watchesFolder && (artifact != nil
            ? (library.workingCopyStates[tab.path] ?? .missing) != .missing
            : library.folder.contains(path: tab.path))
        if !library.isLoaded {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if artifact != nil || workingCopyExists {
            ArtifactContentView(
                state: state, tab: tab, library: library, artifact: artifact,
                workingCopyExists: workingCopyExists,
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
    let tab: ArtifactTabState
    let library: ArtifactLibrary
    /// Nil for an Unpublished file, which only has its working copy.
    let artifact: Artifact?
    let workingCopyExists: Bool
    let typography: ACPChatTypography

    @Environment(\.designScale) private var scale
    @State private var showsSource = false
    @State private var content: Data?
    @State private var contentKey: ContentKey?
    @State private var loadError: String?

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
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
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
            ownerKey: tab.ownerKey, tabId: tab.id, version: version, showsWorkingCopy: selection == .workingCopy)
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
