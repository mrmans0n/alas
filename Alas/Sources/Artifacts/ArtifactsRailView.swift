import AlasCore
import SwiftUI

/// The right rail's Artifacts tab: an owner's published artifacts and the
/// files in its Artifacts Folder that are not published yet.
struct ArtifactsRailView: View {
    let state: AppState
    let worktree: Worktree

    var body: some View {
        if let owner = state.artifactFolderOwner(for: worktree) {
            ArtifactsRailList(
                state: state, owner: owner,
                library: state.host.artifacts.library(forOwnerKey: owner.ownerKey))
                .id(owner.ownerKey)
        } else {
            ContentUnavailableView(
                "Artifacts unavailable", systemImage: "doc.richtext",
                description: Text("Artifacts are listed for worktrees on this Mac."))
        }
    }
}

private struct ArtifactsRailList: View {
    let state: AppState
    let owner: ArtifactFolderOwner
    let library: ArtifactLibrary
    @State private var failure: String?
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        let model = ArtifactRailModel.make(
            artifacts: library.artifacts, folder: library.folder, workingCopies: library.workingCopyStates)
        Group {
            if !library.isLoaded {
                RightPaneLoadingSkeletonView(activeTab: .artifacts)
            } else if model.isEmpty {
                ContentUnavailableView(
                    "No artifacts yet", systemImage: "doc.richtext",
                    description: Text("Files an agent writes to .alas/artifacts show up here."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !model.published.isEmpty {
                            RunScopeHeader(title: "Published", count: model.published.count)
                            ForEach(model.published) { row(for: $0) }
                        }
                        if !model.unpublished.isEmpty {
                            RunScopeHeader(title: "Unpublished", count: model.unpublished.count)
                            ForEach(model.unpublished) { row(for: $0) }
                        }
                        if model.isTruncated {
                            Text("Showing the \(ArtifactFolderScan.limit) most recently changed files.")
                                .font(scale.metaFont)
                                .foregroundStyle(theme.color("fg-faint"))
                                .padding(.horizontal, scale.space[3])
                                .padding(.vertical, scale.space[2])
                        }
                    }
                }
            }
        }
        .task { if !library.isLoaded { await library.reload() } }
        .onAppear { state.artifactFolderMonitor(for: owner).retain() }
        .onDisappear { state.artifactFolderMonitor(for: owner).release() }
        .alert(
            "Artifact action failed",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private func row(for row: ArtifactRailRow) -> some View {
        ArtifactRailRowView(
            row: row,
            versionCount: library.artifact(path: row.path)?.versions.count ?? 0,
            onOpen: { open(row) },
            onPublish: { run { _ = try await library.publish(
                relativePath: row.path, file: file(row), title: nil, note: nil, sessionId: nil) } },
            onReveal: { FileSystemOpen.reveal(url: file(row)) },
            onDelete: { delete(row) }
        )
    }

    private func file(_ row: ArtifactRailRow) -> URL {
        owner.folder.appendingPathComponent(row.path)
    }

    private func open(_ row: ArtifactRailRow) {
        let isUnpublished = if case .unpublished = row.status { true } else { false }
        state.tabs.openOrFocusArtifact(
            owner: owner.owner,
            state: ArtifactTabState(
                ownerKey: owner.ownerKey, path: row.path, title: row.title, version: nil,
                showsWorkingCopy: isUnpublished))
    }

    /// Removes a published artifact's Versions, then moves its file to the
    /// Trash so a mistaken delete can be undone from Finder.
    private func delete(_ row: ArtifactRailRow) {
        let url = file(row)
        run {
            if case .published = row.status {
                try await library.delete(path: row.path)
            }
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                await library.refreshFolder()
            }
        }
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
}

private struct ArtifactRailRowView: View {
    let row: ArtifactRailRow
    let versionCount: Int
    let onOpen: () -> Void
    let onPublish: () -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false
    @State private var menuHovered = false
    @State private var isConfirmingDelete = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(alignment: .top, spacing: scale.space[2]) {
            Image(systemName: row.kind.iconName)
                .font(scale.meta.font(weight: .semibold))
                .foregroundStyle(theme.color("accent"))
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: scale.space[0]) {
                Text(row.title)
                    .font(scale.emphasisFont)
                    .foregroundColor(theme.color("fg"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail
                    .font(scale.metaFont)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if case .unpublished = row.status {
                Button("Publish", action: onPublish)
                    .controlSize(.small)
                    .help("Publish \(row.title) as a new Version")
            }
            actionMenu
        }
        .padding(scale.space[3])
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .rightPaneCardChrome(accent: theme.color(isUnpublished ? "fg-faint" : "accent"), isHovering: hovering)
        .padding(.horizontal, scale.space[2])
        .padding(.vertical, scale.space[1])
        .onHover { hovering = $0 }
        .help(row.path)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("artifact-row-\(row.path)")
        .confirmationDialog(confirmationTitle, isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button(isUnpublished ? "Move to Trash" : "Delete Artifact", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            if !isUnpublished {
                Text(versionCount == 1
                    ? "Its 1 version is removed from Alas and the file goes to the Trash."
                    : "Its \(versionCount) versions are removed from Alas and the file goes to the Trash.")
            }
        }
    }

    private var isUnpublished: Bool {
        if case .unpublished = row.status { true } else { false }
    }

    private var fileMissing: Bool {
        if case .published(_, _, _, let missing) = row.status { missing } else { false }
    }

    private var confirmationTitle: String {
        isUnpublished ? "Move \(row.title) to the Trash?" : "Delete \(row.title)?"
    }

    @ViewBuilder private var detail: some View {
        let muted = theme.color("fg-muted")
        switch row.status {
        case let .published(latest, publishedAt, edited, missing):
            HStack(spacing: 0) {
                Text("\(row.kind.displayName) · v\(latest) · ").foregroundColor(muted)
                Text(publishedAt, style: .relative).foregroundColor(muted)
                if edited {
                    Text(" · Edited").foregroundColor(theme.color("warn"))
                } else if missing {
                    Text(" · File deleted").foregroundColor(theme.color("fg-faint"))
                }
            }
        case let .unpublished(byteSize, modifiedAt):
            HStack(spacing: 0) {
                Text(ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file) + " · ")
                Text(modifiedAt, style: .relative)
            }
            .foregroundColor(muted)
        }
    }

    private var actionMenu: some View {
        Menu {
            if !fileMissing {
                Button("Reveal in Finder", action: onReveal)
                Divider()
            }
            Button("Delete…", role: .destructive) { isConfirmingDelete = true }
        } label: {
            Icon(name: "ellipsis", size: 12, color: theme.color("fg-muted"))
                .toolbarControlSurface(isLit: menuHovered)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { menuHovered = $0 }
        .help("More actions for \(row.title)")
        .accessibilityLabel("More actions for \(row.title)")
    }
}
