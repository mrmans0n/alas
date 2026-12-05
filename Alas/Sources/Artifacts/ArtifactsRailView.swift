import AlasCore
import SwiftUI

/// The right rail's Artifacts tab: an owner's published artifacts, the files
/// in its Artifacts Folder that are not published yet, and the Kept
/// artifacts of its Project or Workspace.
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
                description: Text("Alas cannot reach this worktree's artifacts folder."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The rail header's Refresh, for an owner on a Machine only: nothing
/// watches its folder, so the rail catches up when shown, after a publish,
/// and on this button.
struct ArtifactsRailActions: View {
    let state: AppState
    let worktree: Worktree

    var body: some View {
        if let owner = state.artifactFolderOwner(for: worktree), owner.isOnMachine {
            ToolbarBtn(icon: "arrow.clockwise", tooltip: "Refresh") {
                Task { await state.host.artifacts.library(forOwnerKey: owner.ownerKey).refreshFolder() }
            }
        }
    }
}

private struct ArtifactsRailList: View {
    let state: AppState
    let owner: ArtifactFolderOwner
    let library: ArtifactLibrary
    @State private var kept: [ArtifactKeptItem] = []
    @State private var failure: String?
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    /// What the Kept list depends on: the scope, the owner's own Keep changes
    /// and every Keep, Unkeep or owner removal elsewhere.
    private struct KeptListKey: Equatable {
        let scope: ArtifactScope?
        let artifacts: [Artifact]
        let revision: Int
    }

    var body: some View {
        let model = ArtifactRailModel.make(
            artifacts: library.artifacts, folder: library.folder, workingCopies: library.workingCopyStates,
            kept: kept)
        let keptKey = KeptListKey(
            scope: state.host.artifacts.scope(of: owner.owner), artifacts: library.artifacts,
            revision: state.core.artifactKeptRevision)
        Group {
            if !library.isLoaded {
                RightPaneLoadingSkeletonView(activeTab: .artifacts)
            } else if model.isEmpty {
                ContentUnavailableView(
                    "No artifacts yet", systemImage: "doc.richtext",
                    description: Text("Files an agent writes to .alas/artifacts show up here."))
                    // Fills the pane, or the rail's header is centered with it.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !model.published.isEmpty {
                            RunScopeHeader(title: "Published", count: model.published.count)
                            // Ids carry the section: a row moving from Unpublished to Published must
                            // get a new view, or the lazy stack keeps drawing the old one.
                            ForEach(model.published) { row(for: $0).id("published:\($0.path)") }
                        }
                        if !model.unpublished.isEmpty {
                            RunScopeHeader(title: "Unpublished", count: model.unpublished.count)
                            ForEach(model.unpublished) { row(for: $0).id("unpublished:\($0.path)") }
                        }
                        if model.isTruncated {
                            Text("Showing the \(ArtifactFolderScan.limit) most recently changed files.")
                                .font(scale.metaFont)
                                .foregroundStyle(theme.color("fg-faint"))
                                .padding(.horizontal, scale.space[3])
                                .padding(.vertical, scale.space[2])
                        }
                        if !model.kept.isEmpty {
                            RunScopeHeader(title: "Kept", count: model.kept.count)
                            ForEach(model.kept) { item in
                                ArtifactKeptRowView(
                                    item: item,
                                    onOpen: { open(item) },
                                    onRemove: { removeFromKept(item) }
                                )
                                .id("kept:\(item.id)")
                            }
                        }
                    }
                }
            }
        }
        .task { if !library.isLoaded { await library.reload() } }
        // A scope-wide read of every owner's index: only when something it depends on changes.
        .task(id: keptKey) {
            guard let scope = keptKey.scope else {
                kept = []
                return
            }
            let items = await state.host.artifacts.keptArtifacts(in: scope, excludingOwnerKey: owner.ownerKey)
            if !Task.isCancelled { kept = items }
        }
        .onAppear { state.retainArtifactFolder(owner) }
        .onDisappear { state.releaseArtifactFolder(owner) }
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
            onPublish: { run {
                // Resolved now, not when the folder was last scanned: a symlink swapped in since
                // must not let the rail publish a file outside the folder. Exact, so a row for
                // " a.md" never acts on "a.md". On a Machine the file is read there over SSH.
                _ = try await state.host.artifacts.publishListed(path: row.path, owner: owner.owner)
            } },
            onToggleKeep: { run {
                try await state.host.artifacts.setKept(ownerKey: owner.ownerKey, path: row.path, kept: !row.isKept)
            } },
            onReveal: { if let resolved = try? ArtifactPathPolicy.resolveExact(row.path, folder: owner.folder).get() {
                FileSystemOpen.reveal(url: resolved.file)
            } },
            onDelete: { delete(row) },
            permanentDeleteLocation: owner.isOnMachine ? "the Machine" : nil
        )
    }

    private func open(_ row: ArtifactRailRow) {
        let isUnpublished = if case .unpublished = row.status { true } else { false }
        state.tabs.openOrFocusArtifact(
            owner: owner.owner,
            state: ArtifactTabState(
                ownerKey: owner.ownerKey, path: row.path, title: row.title, version: nil,
                showsWorkingCopy: isUnpublished))
    }

    /// Opens in this owner's tabs: a live owner's artifact from its own store,
    /// a gone owner's from its kept store.
    private func open(_ item: ArtifactKeptItem) {
        let keptScope: String? = switch item.source {
        case .owner: nil
        case .removed(let scope, _): scope
        }
        state.tabs.openOrFocusArtifact(
            owner: owner.owner,
            state: ArtifactTabState(
                ownerKey: item.ownerKey, path: item.artifact.path, title: item.artifact.title, version: nil,
                keptScope: keptScope))
    }

    /// A live owner's artifact only loses its Keep; a gone owner's is deleted.
    private func removeFromKept(_ item: ArtifactKeptItem) {
        run {
            switch item.source {
            case .owner(let key, _):
                try await state.host.artifacts.setKept(ownerKey: key, path: item.artifact.path, kept: false)
            case .removed(let scope, let origin):
                try await state.host.artifacts.deleteKept(
                    scope: scope, ownerKey: origin.ownerKey, path: item.artifact.path)
            }
        }
    }

    /// Removes the file, then a published artifact's Versions. The file goes
    /// first: a Trash or path check that fails must leave the Versions alone.
    /// A local file goes to the Trash, so a mistaken delete can be undone from
    /// Finder; it is resolved exactly through the path policy, so only the
    /// listed plain file inside the folder is ever trashed. A Machine has no
    /// Trash over SSH: its file is deleted by a contained remove that refuses
    /// anything but a regular file inside the folder.
    private func delete(_ row: ArtifactRailRow) {
        run {
            let published = if case .published = row.status { true } else { false }
            if let remote = owner.remoteFolder {
                do {
                    try await remote.remove(row.path)
                } catch RemoteArtifactFolder.RemovalError.missing where published {
                    // its file was already gone
                }
            } else {
                switch ArtifactPathPolicy.resolveExact(row.path, folder: owner.folder) {
                case .success(let resolved):
                    try FileManager.default.trashItem(at: resolved.file, resultingItemURL: nil)
                case .failure(.notFound) where published:
                    break  // its file was already gone
                case .failure(let error):
                    throw error
                }
            }
            if published {
                // Reloading the changed index refreshes the folder too.
                try await library.delete(path: row.path)
            } else {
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
    /// Nil when unknown: the delete prompt then names no count.
    let versionCount: Int?
    let onOpen: () -> Void
    /// Each nil leaves its control out: a peer's rail offers only some.
    let onPublish: (() -> Void)?
    var onToggleKeep: (() -> Void)? = nil
    var onReveal: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onShowVersions: (() -> Void)? = nil
    /// Where Delete removes the file for good, with no Trash: "the Machine"
    /// over SSH, or a peer's host, which may have none. Nil on this Mac, whose
    /// Trash takes it.
    let permanentDeleteLocation: String?
    @State private var isConfirmingDelete = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(alignment: .top, spacing: scale.space[2]) {
            ArtifactKindIcon(kind: row.kind)
            VStack(alignment: .leading, spacing: scale.space[0]) {
                HStack(spacing: scale.space[1]) {
                    Text(row.title)
                        .font(scale.emphasisFont)
                        .foregroundColor(theme.color("fg"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if row.isKept {
                        Icon(name: "pin.fill", size: 10, color: theme.color("accent"))
                            .help("Kept")
                            .accessibilityLabel("Kept")
                    }
                }
                detail
                    .font(scale.metaFont)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if case .unpublished = row.status, let onPublish {
                Button("Publish", action: onPublish)
                    .controlSize(.small)
                    .help("Publish \(row.title) as a new Version")
            }
            if onToggleKeep != nil || onReveal != nil || onDelete != nil || (onShowVersions != nil && !isUnpublished) {
                actionMenu
            }
        }
        .artifactRailRowChrome(accent: isUnpublished ? "fg-faint" : "accent", help: row.path, onOpen: onOpen)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("artifact-row-\(row.path)")
        .confirmationDialog(confirmationTitle, isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button(deleteButtonTitle, role: .destructive) { onDelete?() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let deleteMessage {
                Text(deleteMessage)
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
        isUnpublished && permanentDeleteLocation == nil ? "Move \(row.title) to the Trash?" : "Delete \(row.title)?"
    }

    private var deleteButtonTitle: String {
        guard isUnpublished else { return "Delete Artifact" }
        return permanentDeleteLocation != nil ? "Delete File" : "Move to Trash"
    }

    /// What happens to the file: the Trash on this Mac, gone for good elsewhere.
    private var deleteMessage: String? {
        let versions = switch versionCount {
        case 1?: "Its 1 version is"
        case let count?: "Its \(count) versions are"
        case nil: "Its versions are"
        }
        switch (isUnpublished, permanentDeleteLocation) {
        case (true, nil): return nil
        case (true, let place?): return "The file is deleted on \(place). It does not go to the Trash."
        case (false, nil): return "\(versions) removed from Alas and the file goes to the Trash."
        case (false, let place?):
            return "\(versions) removed from Alas and the file is deleted on \(place). It does not go to the Trash."
        }
    }

    /// One `Text`, so a narrow rail wraps it instead of cutting the version short.
    private var detail: Text {
        let muted = theme.color("fg-muted")
        switch row.status {
        case let .published(latest, publishedAt, edited, missing):
            var text = Text("\(row.kind.displayName) · v\(latest) · ").foregroundColor(muted)
                + Text(publishedAt, style: .relative).foregroundColor(muted)
            if edited {
                text = text + Text(" · Edited").foregroundColor(theme.color("warn"))
            } else if missing {
                text = text + Text(" · File deleted").foregroundColor(theme.color("fg-faint"))
            }
            return text
        case let .unpublished(byteSize, modifiedAt):
            return (Text(ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file) + " · ")
                + Text(modifiedAt, style: .relative))
                .foregroundColor(muted)
        }
    }

    private var actionMenu: some View {
        ArtifactRailRowMenu(title: row.title) {
            if !isUnpublished, let onShowVersions {
                Button("Versions…", action: onShowVersions)
            }
            if !isUnpublished, let onToggleKeep {
                Button(row.isKept ? "Remove from Kept" : "Keep", action: onToggleKeep)
            }
            if !fileMissing && permanentDeleteLocation == nil, let onReveal {
                Button("Reveal in Finder", action: onReveal)
            }
            if onDelete != nil {
                Divider()
                Button("Delete…", role: .destructive) { isConfirmingDelete = true }
            }
        }
    }
}

/// A Kept artifact of another owner of the scope, live or gone.
private struct ArtifactKeptRowView: View {
    let item: ArtifactKeptItem
    let onOpen: () -> Void
    /// Nil leaves Remove from Kept out: a peer's host may not serve it.
    let onRemove: (() -> Void)?
    @State private var isConfirmingRemoval = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(alignment: .top, spacing: scale.space[2]) {
            ArtifactKindIcon(kind: item.artifact.kind)
            VStack(alignment: .leading, spacing: scale.space[0]) {
                Text(item.artifact.title)
                    .font(scale.emphasisFont)
                    .foregroundColor(theme.color("fg"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                // One `Text`, so a narrow rail wraps it instead of cutting the origin short.
                Text("\(item.artifact.kind.displayName) · v\(item.artifact.latest.number) · \(origin)")
                    .foregroundColor(theme.color("fg-muted"))
                    .font(scale.metaFont)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if let onRemove {
                ArtifactRailRowMenu(title: item.artifact.title) {
                    Button("Remove from Kept", role: isRemoved ? .destructive : nil) {
                        if isRemoved {
                            isConfirmingRemoval = true
                        } else {
                            onRemove()
                        }
                    }
                }
            }
        }
        .artifactRailRowChrome(accent: "accent", help: item.artifact.path, onOpen: onOpen)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("artifact-kept-row-\(item.ownerKey):\(item.artifact.path)")
        .confirmationDialog(
            "Remove \(item.artifact.title) from Kept?", isPresented: $isConfirmingRemoval, titleVisibility: .visible
        ) {
            Button("Remove from Kept", role: .destructive) { onRemove?() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its versions are deleted.")
        }
    }

    /// Removing a gone owner's artifact from Kept deletes it.
    private var isRemoved: Bool {
        if case .removed = item.source { true } else { false }
    }

    private var origin: String {
        switch item.source {
        case .owner(_, let displayName): displayName
        case .removed(_, let origin): "\(origin.displayName) · deleted"
        }
    }
}

private struct ArtifactKindIcon: View {
    let kind: ArtifactKind
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        Image(systemName: kind.iconName)
            .font(scale.meta.font(weight: .semibold))
            .foregroundStyle(theme.color("accent"))
            .frame(width: 18, height: 18)
    }
}

/// A row's "More actions" menu.
private struct ArtifactRailRowMenu<Items: View>: View {
    let title: String
    @ViewBuilder let items: () -> Items
    @State private var hovered = false
    @Environment(\.theme) private var theme

    var body: some View {
        Menu {
            items()
        } label: {
            Icon(name: "ellipsis", size: 12, color: theme.color("fg-muted"))
                .toolbarControlSurface(isLit: hovered)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .help("More actions for \(title)")
        .accessibilityLabel("More actions for \(title)")
    }
}

/// The card every rail row sits in; the whole card opens the artifact.
private struct ArtifactRailRowChrome: ViewModifier {
    let accent: String
    let help: String
    let onOpen: () -> Void
    @State private var hovering = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    func body(content: Content) -> some View {
        content
            .padding(scale.space[3])
            .contentShape(Rectangle())
            .onTapGesture(perform: onOpen)
            .rightPaneCardChrome(accent: theme.color(accent), isHovering: hovering)
            .padding(.horizontal, scale.space[2])
            .padding(.vertical, scale.space[1])
            .onHover { hovering = $0 }
            .help(help)
    }
}

private extension View {
    func artifactRailRowChrome(accent: String, help: String, onOpen: @escaping () -> Void) -> some View {
        modifier(ArtifactRailRowChrome(accent: accent, help: help, onOpen: onOpen))
    }
}

/// A peer worktree's Artifacts tab: its published artifacts and the files in
/// its folder not published yet, as its host lists them. A row opens its file
/// in the center; an unpublished one can be published on the host.
struct NativePeerArtifactsView: View {
    let load: @MainActor () async -> Result<HostArtifactRail, NativePeerReviewGitClientError>
    /// The error message to show, nil once published.
    let publish: @MainActor (_ path: String) async -> String?
    /// Reads a published artifact's Version, its latest when nil; nil when
    /// the host serves no past Versions.
    /// `kept` reads it from another owner's store, as the Kept list names it.
    let readVersion: (@MainActor (_ path: String, _ version: Int?, _ kept: ArtifactKeptItem.Source?) async
        -> Result<HostArtifactVersionRead, NativePeerReviewGitClientError>)?
    /// Removes another owner's artifact from Kept; the error message, nil
    /// once done. Nil leaves it out, and the Kept list too when nothing reads it.
    var removeKept: (@MainActor (_ item: ArtifactKeptItem) async -> String?)? = nil
    /// Keep, Unkeep and Delete on the host; the error message, nil once done. Nil leaves them out.
    var change: (@MainActor (_ path: String, _ change: HostArtifactChange) async -> String?)? = nil
    let onOpen: (_ worktreePath: String) -> Void
    /// Bumped by the pane's poll and Refresh: the host lists the folder again.
    var refreshGeneration = 0
    let typography: ACPChatTypography

    @State private var rail: HostArtifactRail?
    @State private var loadError: String?
    @State private var publishGeneration = 0
    @State private var failure: String?
    @State private var versionsShown: VersionsTarget?

    /// The artifact a Versions sheet shows: one of the worktree's, or a Kept one of another owner.
    private struct VersionsTarget: Identifiable {
        let id: String
        let title: String
        let path: String
        let kept: ArtifactKeptItem.Source?

        init(_ row: ArtifactRailRow) {
            (id, title, path, kept) = ("own\u{0}\(row.path)", row.title, row.path, nil)
        }

        init(_ item: ArtifactKeptItem) {
            (id, title, path, kept) = (item.id, item.artifact.title, item.artifact.path, item.source)
        }
    }

    /// The Kept list, when the host sends it and it can be opened or removed from.
    private func kept(_ rail: HostArtifactRail) -> [ArtifactKeptItem] {
        readVersion == nil && removeKept == nil ? [] : rail.kept ?? []
    }
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        Group {
            if let rail {
                if rail.published.isEmpty && rail.unpublished.isEmpty && kept(rail).isEmpty {
                    ContentUnavailableView(
                        "No artifacts yet", systemImage: "doc.richtext",
                        description: Text("Files an agent writes to .alas/artifacts show up here."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    list(rail)
                }
            } else if let loadError {
                NativePeerRailMessage(text: loadError)
            } else {
                RightPaneLoadingSkeletonView(activeTab: .artifacts)
            }
        }
        .task(id: [refreshGeneration, publishGeneration]) {
            switch await load() {
            case .success(let loaded):
                rail = loaded
                loadError = nil
            case .failure(let error):
                // A failed refresh keeps the lists read before.
                if rail == nil { loadError = error.message }
            }
        }
        .alert(
            "Artifact action failed",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
        .sheet(item: $versionsShown) { target in
            if let readVersion {
                NativePeerArtifactVersionsSheet(
                    title: target.title, path: target.path, read: { await readVersion(target.path, $0, target.kept) },
                    typography: typography, done: { versionsShown = nil })
            }
        }
    }

    private func list(_ rail: HostArtifactRail) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !rail.published.isEmpty {
                    RunScopeHeader(title: "Published", count: rail.published.count)
                    ForEach(rail.published) { row(for: $0, in: rail).id("published:\($0.path)") }
                }
                if !rail.unpublished.isEmpty {
                    RunScopeHeader(title: "Unpublished", count: rail.unpublished.count)
                    ForEach(rail.unpublished) { row(for: $0, in: rail).id("unpublished:\($0.path)") }
                }
                if rail.isTruncated {
                    Text("Showing the \(ArtifactFolderScan.limit) most recently changed files.")
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("fg-faint"))
                        .padding(.horizontal, scale.space[3])
                        .padding(.vertical, scale.space[2])
                }
                let kept = kept(rail)
                if !kept.isEmpty {
                    RunScopeHeader(title: "Kept", count: kept.count)
                    ForEach(kept) { item in
                        ArtifactKeptRowView(
                            item: item,
                            onOpen: { if readVersion != nil { versionsShown = VersionsTarget(item) } },
                            onRemove: removeKept.map { removeKept in { run { await removeKept(item) } } }
                        )
                        .id("kept:\(item.id)")
                    }
                }
            }
        }
    }

    private func row(for row: ArtifactRailRow, in rail: HostArtifactRail) -> some View {
        // The delete prompt counts the Versions the host keeps, which pruning and renumbering
        // set apart from the latest number.
        return ArtifactRailRowView(
            row: row,
            versionCount: rail.versionCounts?[row.path],
            onOpen: {
                // A published artifact whose file is gone opens its Versions, when the host serves them.
                if case .published(_, _, _, true) = row.status {
                    if readVersion != nil { versionsShown = VersionsTarget(row) }
                    return
                }
                onOpen("\(rail.folder)/\(row.path)")
            },
            onPublish: {
                Task { @MainActor in
                    if let message = await publish(row.path) { failure = message }
                    publishGeneration += 1
                }
            },
            onToggleKeep: change.map { change in {
                run { await change(row.path, row.isKept ? .unkeep : .keep) }
            } },
            onDelete: change.map { change in {
                run { await change(row.path, .delete) }
            } },
            onShowVersions: readVersion.map { _ in { versionsShown = VersionsTarget(row) } },
            // A Linux host has no Trash: no promise one takes the file.
            permanentDeleteLocation: "the host"
        )
    }

    /// Runs a row's change on the host, then lists the folder again.
    private func run(_ action: @escaping @MainActor () async -> String?) {
        Task { @MainActor in
            if let message = await action() { failure = message }
            publishGeneration += 1
        }
    }
}

/// A host's published artifact, one Version at a time, as the local
/// artifact tab's Version picker shows it.
private struct NativePeerArtifactVersionsSheet: View {
    let title: String
    let path: String
    let read: @MainActor (_ version: Int?) async -> Result<HostArtifactVersionRead, NativePeerReviewGitClientError>
    let typography: ACPChatTypography
    let done: () -> Void
    /// Nil until the first read: the latest.
    @State private var picked: Int?
    @State private var shown: HostArtifactVersionRead?
    @State private var loadError: String?
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: scale.space[3]) {
                Text(title)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Spacer()
                if let shown {
                    Picker("Version", selection: Binding(get: { picked ?? shown.number }, set: { picked = $0 })) {
                        ForEach(shown.versions.reversed()) { version in
                            Text(Self.label(version, latest: shown.versions.last?.number)).tag(version.number)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .padding(.horizontal, scale.space[3])
            .padding(.vertical, scale.space[2])
            Divider()
            content
        }
        .frame(minWidth: 640, minHeight: 480)
        .toolbar { Button("Done", action: done) }
        .task(id: picked) {
            switch await read(picked) {
            case .success(let read):
                guard !Task.isCancelled else { return }
                shown = read
                loadError = nil
            case .failure(let error):
                guard !Task.isCancelled else { return }
                loadError = error.message
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let loadError {
            ContentUnavailableView("Artifact unavailable", systemImage: "doc.richtext", description: Text(loadError))
        } else if let shown, picked == nil || picked == shown.number {
            if let data = shown.data {
                ArtifactContentRenderer(
                    content: ArtifactContent(kind: shown.kind, data: data), path: path, typography: typography)
            } else {
                ContentUnavailableView(
                    "Version too large", systemImage: "doc.richtext",
                    description: Text(Self.tooLargeMessage(shown)))
            }
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static func tooLargeMessage(_ read: HostArtifactVersionRead) -> String {
        let size = read.versions.first { $0.number == read.number }?.byteSize
        let shown = size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        return "This version is \(shown ?? "too large") and can't be opened from another machine. Pick another version."
    }

    private static func label(_ version: ArtifactVersion, latest: Int?) -> String {
        let date = version.publishedAt.formatted(date: .abbreviated, time: .shortened)
        return version.number == latest ? "v\(version.number) (Latest) · \(date)" : "v\(version.number) · \(date)"
    }
}
