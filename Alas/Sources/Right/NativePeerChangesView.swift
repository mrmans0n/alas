import AppKit
import SwiftUI

/// Working-tree changes and expandable commits for a peer session, read-only
/// unless the host serves git actions. File rows open their working-tree or
/// commit diff in the center.
struct NativePeerChangesView: View {
    /// What the working tree's rows and header do on a host that serves git.
    struct Git {
        let onStage: ([ChangedFile]) -> Void
        let onUnstage: ([ChangedFile]) -> Void
        let onDiscard: (PendingDiscard) -> Void
        let onCommit: () -> Void
        /// Nil hides the Stashes section and "Stash Changes…".
        let stashes: [GitStash]?
        /// Each open stash's files, by ref.
        let stashFiles: [String: NativePeerWorkspace.Load<[GitStashFile]>]
        let onStashChanges: () -> Void
        let onToggleStash: (GitStash) -> Void
        let onApplyStash: (GitStash) -> Void
        let onPopStash: (GitStash) -> Void
        let onDropStash: (GitStash) -> Void
        /// False hides the operation card, the conflicts section and the commit actions.
        let servesOperations: Bool
        /// Whether a conflicted file opens for editing rather than as its diff.
        let editsFiles: Bool
        /// Opens a conflicted file in the merge editor; nil opens it as above.
        var onMerge: ((ChangedFile) -> Void)? = nil
        let onContinue: (MergeOperation) -> Void
        let onSkip: (MergeOperation) -> Void
        let onAbort: (MergeOperation) -> Void
        let onUseOurs: (ChangedFile) -> Void
        let onUseTheirs: (ChangedFile) -> Void
        let onKeepDeleted: (ChangedFile) -> Void
        let onMarkResolved: (ChangedFile) -> Void
        /// The local list's Resolve all with agent, run by the host's AI tool; nil hides it.
        var onResolveAll: (() -> Void)? = nil
        var onCancelResolveAll: () -> Void = {}
        var resolveAllInFlight = false
        /// Each nil leaves its item out of a commit row's menu.
        let onCherryPick: ((RemoteCommit) -> Void)?
        let onRevert: ((RemoteCommit) -> Void)?
        let onEditCommit: ((RemoteCommit) -> Void)?
        /// Copies the commit's full message, read from the host; nil leaves
        /// Copy Commit Message out of the menu.
        var onCopyMessage: ((RemoteCommit) -> Void)? = nil
        /// The commit's GG-ID, from the host's gg stack; nil leaves Copy GG-ID out.
        var ggID: ((RemoteCommit) -> String?)? = nil
        /// The commit on its code host; nil leaves Open Commit on Remote out.
        var remoteURL: ((_ commit: RemoteCommit, _ historical: Bool) -> URL?)? = nil
        /// Opens the host's review of the commit; nil leaves Review Commit… out of the menu.
        var onReviewCommit: ((RemoteCommit) -> Void)? = nil
    }

    let changes: NativePeerWorkspace.Load<NativePeerWorkspace.Changes>
    /// The peer worktree's root, only used to build the "Copy Full Path" text.
    let worktreePath: URL
    let commitFiles: [String: NativePeerWorkspace.Load<NativePeerWorkspace.CommitFiles>]
    let onLoadCommitFiles: (String) -> Void
    let onOpen: (NativePeerWorkspace.Document) -> Void
    /// Opens a commit as a center tab; nil leaves Open Commit out of a commit row.
    var onOpenCommit: ((RemoteCommit) -> Void)? = nil
    /// Nil leaves File History out of, or disabled in, a file row's menu.
    var onFileHistory: ((ChangedFile) -> Void)? = nil
    /// Copies a working-tree file's diff from the host; nil hides Copy Diff.
    var onCopyDiff: ((ChangedFile) -> Void)? = nil
    var git: Git? = nil
    /// The Prepare card; while there is one it offers the commit.
    var preparation: AnyView? = nil
    /// Each scrolls with the changes, in the local tab's order.
    var checkpoints: AnyView? = nil
    var reviews: AnyView? = nil
    /// The Commits header's trailing chips and menu, as the local header's.
    /// The section shows for them even with no commits to list.
    var commitsAccessory: AnyView? = nil
    /// The commits "Load older" paged in below the branch's own; see `NativePeerOlderCommits`.
    var olderCommits: NativePeerOlderCommits? = nil
    /// The worktree's gg stack: it names the Commits section, and its entries'
    /// requests and CI show on their commits, as locally.
    var ggStack: GGStack? = nil
    /// Where a stack entry's request chip opens it; nil leaves the chip inert.
    var codeHostRemote: CodeHostRemote? = nil

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    /// Stashes starts collapsed, as `RightPaneState.stashesExpanded` does locally.
    @State private var collapsedSections: Set<String> = ["Stashes"]
    @State private var collapsedWorkingTreePaths: Set<String> = []
    @State private var expandedCommits: Set<String> = []
    @State private var collapsedCommitPaths: [String: Set<String>] = [:]

    var body: some View {
        switch changes {
        case .idle, .loading:
            RightPaneLoadingSkeletonView(activeTab: .changes)
        case .failed(let message):
            NativePeerRailMessage(text: message)
        case .loaded(let changes):
            let unchanged = changes.staged.isEmpty && changes.unstaged.isEmpty && changes.commits.isEmpty
            let servesOperations = git?.servesOperations == true
            let operation = servesOperations ? changes.operation : nil
            let conflicts = servesOperations ? Self.conflicts(in: changes) : []
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    preparation
                    if unchanged {
                        NativePeerRailMessage(text: "No changes.")
                    }
                    if let git, let operation {
                        OperationCard(
                            operation: operation,
                            hasUnresolvedConflicts: !conflicts.isEmpty,
                            onContinue: { git.onContinue(operation) },
                            onSkip: { git.onSkip(operation) },
                            onAbort: { git.onAbort(operation) }
                        )
                    }
                    // A stash pop's conflicts come with no operation in progress.
                    if let git, !conflicts.isEmpty || git.resolveAllInFlight {
                        ConflictsSection(
                            conflicts: conflicts,
                            bulkInFlight: git.resolveAllInFlight,
                            // The host's AI tool, which it reports missing when it runs.
                            hasAgent: git.onResolveAll != nil,
                            showsBulkResolve: git.onResolveAll != nil,
                            onSelect: { file in
                                if let onMerge = git.onMerge { return onMerge(file) }
                                onOpen(git.editsFiles ? .file(path: file.path) : .diff(path: file.path, stage: .unstaged))
                            },
                            onUseOurs: git.onUseOurs,
                            onUseTheirs: git.onUseTheirs,
                            onKeepDeleted: git.onKeepDeleted,
                            onMarkResolved: git.onMarkResolved,
                            onResolveAllWithAgent: { git.onResolveAll?() },
                            onCancelBulkResolve: git.onCancelResolveAll
                        )
                    }
                    treeSection(
                        "Working tree",
                        // As locally, conflicted files show in Conflicts only.
                        files: (changes.staged + changes.unstaged).filter { conflicts.isEmpty || $0.conflict == nil },
                        collapsedPaths: $collapsedWorkingTreePaths,
                        document: { .diff(path: $0.path, stage: $0.stage) },
                        onSelectStage: { file, stage in
                            onOpen(.diff(path: file.path, stage: stage))
                        },
                        git: git,
                        copyDiff: onCopyDiff,
                        truncated: changes.truncated
                    )
                    checkpoints
                    if let git {
                        stashSection(git)
                    }
                    commitSection(changes.commits, truncated: changes.commitsTruncated)
                    reviews
                    if changes.truncated {
                        NativePeerRailMessage(text: "The peer shortened these lists.")
                    }
                }
                .padding(.vertical, scale.space[1])
            }
        }
    }

    @ViewBuilder
    private func treeSection(
        _ title: String,
        files: [ChangedFile],
        collapsedPaths: Binding<Set<String>>,
        document: @escaping (ChangedFile) -> NativePeerWorkspace.Document,
        onSelectStage: ((ChangedFile, ChangeStage) -> Void)? = nil,
        showsStageState: Bool = true,
        showsHeader: Bool = true,
        git: Git? = nil,
        copyDiff: ((ChangedFile) -> Void)? = nil,
        truncated: Bool = false
    ) -> some View {
        if !files.isEmpty {
            let expanded = !collapsedSections.contains(title)
            let groups = WorkingTreeChangeGroup.group(files: files)
            let groupsByPath = Dictionary(uniqueKeysWithValues: groups.map { ($0.path, $0) })
            if showsHeader {
                let header = SectionHeader(
                    role: .workingTree,
                    title: title,
                    count: groups.count,
                    expanded: expanded,
                    onToggle: { toggle(title) },
                    stats: (
                        add: groups.reduce(0) { $0 + $1.add },
                        del: groups.reduce(0) { $0 + $1.del }
                    )
                ) {
                    if let git, preparation == nil, files.contains(where: { $0.stage == .staged }) {
                        Button("Commit…", action: git.onCommit)
                            .buttonStyle(.plain)
                            .font(scale.caption.font(weight: .regular))
                            .foregroundColor(theme.color("accent"))
                    }
                }
                if let git {
                    header.contextMenu {
                        let staged = files.filter { $0.stage == .staged }
                        let unstaged = files.filter { $0.stage == .unstaged }
                        // A shortened list would act on part of the changes only.
                        if truncated {
                            Button(
                                "The host lists only the first \(RemoteWorktreeFileAccess.maxChangedFiles) changes; "
                                    + "stage them individually or on the host."
                            ) {}
                            .disabled(true)
                            Divider()
                        }
                        if !unstaged.isEmpty {
                            Button("Stage All Changes") { git.onStage(unstaged) }.disabled(truncated)
                        }
                        if !staged.isEmpty {
                            Button("Unstage All Changes") { git.onUnstage(staged) }.disabled(truncated)
                        }
                        if git.stashes != nil {
                            Button("Stash Changes…", action: git.onStashChanges)
                        }
                        Divider()
                        Button("Discard all working tree changes…", role: .destructive) {
                            git.onDiscard(PendingDiscard(target: .all(fileCount: files.count), paths: files.map(\.path)))
                        }
                        .disabled(truncated)
                    }
                } else {
                    header
                }
            }
            if expanded || !showsHeader {
                ForEach(WorkingTreeFlatRow.make(
                    groups: groups,
                    collapsedPaths: collapsedPaths.wrappedValue
                )) { row in
                    WorkingTreeFlatRowView(
                        row: row,
                        groups: groups,
                        groupsByPath: groupsByPath,
                        collapsedPaths: collapsedPaths,
                        actions: WorkingTreeRowActions(
                            onSelect: { onOpen(document($0)) },
                            fileContextTarget: { _ in
                                FileContextMenuTarget(kind: .file, localURL: nil)
                            },
                            readOnly: git == nil,
                            showsStageState: showsStageState,
                            onStageAll: git?.onStage,
                            onUnstageAll: git?.onUnstage,
                            onDiscardFolder: git.map { git in { (folder: String) in
                                // As `RightPaneState.requestDiscardFolder`, unexpanded: the host expands renames.
                                let prefix = folder.hasSuffix("/") ? folder : folder + "/"
                                let under = files.filter { $0.path.hasPrefix(prefix) }
                                guard !under.isEmpty else { return }
                                git.onDiscard(PendingDiscard(
                                    target: .folder(path: folder, fileCount: under.count), paths: under.map(\.path)
                                ))
                            } },
                            onOpenFile: { onOpen(.file(path: $0.path)) },
                            onCopyRelative: { Clipboard.copy($0.path) },
                            onCopyFull: {
                                Clipboard.copyPath(worktreePath.appendingPathComponent($0.path).path)
                            },
                            onSelectStage: onSelectStage,
                            onCopyDiff: copyDiff,
                            onFileHistory: onFileHistory,
                            onDiscardFile: git.map { git in { (file: ChangedFile) in
                                git.onDiscard(PendingDiscard(target: .file(path: file.path), paths: [file.path]))
                            } }
                        )
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func commitSection(_ commits: [RemoteCommit], truncated: Bool) -> some View {
        let paged = olderCommits?.commits ?? []
        // Paged commits still ahead, past a list cut short, stay with the branch's own.
        let pagedAhead = paged.prefix(olderCommits?.aheadCount ?? 0)
        let older = paged.dropFirst(pagedAhead.count)
        if !commits.isEmpty || !older.isEmpty || commitsAccessory != nil || olderCommits != nil {
            let key = "Commits"
            let expanded = !collapsedSections.contains(key)
            Divider().opacity(0.4)
            SectionHeader(
                role: ggStack == nil ? .commits : .stack,
                title: CommitsSectionView.sectionTitle(ggStack: ggStack),
                count: commits.count + paged.count == 0 ? nil : commits.count + paged.count,
                expanded: expanded,
                onToggle: { toggle(key) }
            ) { commitsAccessory }
            if expanded {
                let ahead = commits + pagedAhead
                ForEach(ahead, id: \.revision) { commit in
                    commitRow(commit, historical: false, isLast: commit.revision == ahead.last?.revision && older.isEmpty)
                }
                // "Load older" reaches the rest when the host pages them.
                if truncated, olderCommits == nil {
                    NativePeerRailMessage(text: "Showing the latest \(commits.count) commits.")
                }
                // As locally: the comparison branch marks where the branch's own commits end.
                if !older.isEmpty, let ref = comparisonRef {
                    CommitHistoryDividerRow(label: ref)
                }
                ForEach(Array(older), id: \.revision) { commit in
                    commitRow(commit, historical: comparisonRef != nil, isLast: commit.revision == older.last?.revision)
                }
                if let olderCommits {
                    CommitHistoryFooterRow(
                        isLoading: olderCommits.isLoading,
                        canLoadMore: olderCommits.canLoadMore,
                        hasOlderCommits: !older.isEmpty,
                        onLoadOlder: olderCommits.load
                    )
                }
            }
        }
    }

    private var comparisonRef: String? {
        if case .loaded(let changes) = changes { changes.comparisonRef } else { nil }
    }

    /// A commit, its files listed below it while expanded. A `historical` one, from before the
    /// comparison branch, has the local historical row's rail and is not offered for editing.
    @ViewBuilder
    private func commitRow(_ commit: RemoteCommit, historical: Bool, isLast: Bool) -> some View {
        let sha = commit.revision
        let isExpanded = expandedCommits.contains(sha)
        // As locally, only the branch's own commits carry their stack entry.
        let entry = historical ? nil : commit.sha.flatMap { ggStack?.entry(matchingCommitSHA: $0) }
        NativePeerCommitRow(
            commit: commit,
            isLast: isLast && !isExpanded,
            historical: historical,
            isExpanded: isExpanded,
            stackEntry: entry,
            currentPositionIndicator: entry.flatMap { ggStack?.currentPositionIndicator(for: $0) },
            codeHostKind: codeHostRemote?.kind,
            onOpenRequest: entry?.prNumber.flatMap { number in
                codeHostRemote.map { remote in { NSWorkspace.shared.open(remote.reviewRequestURL(number: number)) } }
            },
            onToggle: {
                if expandedCommits.remove(sha) == nil {
                    expandedCommits.insert(sha)
                    onLoadCommitFiles(sha)
                }
            },
            menu: { commitMenu(commit, historical: historical) }
        )
        if isExpanded {
            commitFilesSection(sha: sha)
        }
    }

    /// The row's tooltip: subject, author, and the files it changed when the host says.
    static func commitHelp(_ commit: RemoteCommit) -> String {
        var lines = [commit.subject, commit.author]
        if let files = commit.filesChanged { lines.append("\(files) file\(files == 1 ? "" : "s")") }
        return lines.joined(separator: "\n")
    }

    /// As `CommitRow`'s menu; empty, so no menu shows, without a full SHA.
    @ViewBuilder
    private func commitMenu(_ commit: RemoteCommit, historical: Bool) -> some View {
        if let sha = commit.sha {
            if let onOpenCommit {
                Button("Open Commit") { onOpenCommit(commit) }
                Divider()
            }
            if let git {
                let canEdit = !historical && git.onEditCommit != nil
                if canEdit, let onEditCommit = git.onEditCommit {
                    Button("Edit Commit…") { onEditCommit(commit) }
                }
                // As locally, older commits are reviewed too.
                if let onReviewCommit = git.onReviewCommit {
                    Button("Review Commit…") { onReviewCommit(commit) }
                }
                if canEdit || git.onReviewCommit != nil { Divider() }
            }
            Button("Copy Commit SHA") { Clipboard.copy(sha) }
            if let onCopyMessage = git?.onCopyMessage {
                Button("Copy Commit Message") { onCopyMessage(commit) }
            }
            // As `CommitRow`'s copy items and remote link.
            if let ggID = git?.ggID?(commit) {
                Button("Copy GG-ID") { Clipboard.copy(ggID) }
            }
            if let url = git?.remoteURL?(commit, historical) {
                Button("Open Commit on Remote") { NSWorkspace.shared.open(url) }
            }
            if let git {
                if let onCherryPick = git.onCherryPick {
                    Divider()
                    Button("Cherry-pick…") { onCherryPick(commit) }
                }
                if let onRevert = git.onRevert {
                    Divider()
                    Button("Revert Commit…", role: .destructive) { onRevert(commit) }
                }
            }
        }
    }

    /// The conflicted files, staged or not, one per path.
    private static func conflicts(in changes: NativePeerWorkspace.Changes) -> [ChangedFile] {
        var seen = Set<String>()
        return (changes.staged + changes.unstaged).filter { $0.conflict != nil && seen.insert($0.path).inserted }
    }

    /// As the local Stashes section: an open stash lists its files, each opening its diff.
    @ViewBuilder
    private func stashSection(_ git: Git) -> some View {
        if let stashes = git.stashes, !stashes.isEmpty {
            let title = "Stashes"
            let expanded = !collapsedSections.contains(title)
            SectionHeader(
                role: .stashes,
                title: title,
                count: stashes.count,
                expanded: expanded,
                onToggle: { toggle(title) }
            ) { EmptyView() }
            if expanded {
                ForEach(stashes) { stash in
                    let files = git.stashFiles[stash.ref]
                    StashSummaryRow(
                        stash: stash,
                        open: files != nil,
                        loading: files == .some(.loading),
                        onToggle: { git.onToggleStash(stash) },
                        onApply: { git.onApplyStash(stash) },
                        onPop: { git.onPopStash(stash) },
                        onDrop: { git.onDropStash(stash) }
                    )
                    switch files {
                    case nil:
                        EmptyView()
                    case .idle?, .loading?:
                        StashEmptyRow(loading: true)
                    case .failed(let message)?:
                        NativePeerRailMessage(text: message)
                    case .loaded(let loaded)?:
                        if loaded.isEmpty {
                            StashEmptyRow(loading: false)
                        } else {
                            ForEach(loaded) { file in
                                StashFileRow(
                                    file: file,
                                    onSelect: { onOpen(.stashDiff(file: file, stash: HostStashRef(stash))) },
                                    dragPayload: { nil }
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func commitFilesSection(sha: String) -> some View {
        switch commitFiles[sha] ?? .idle {
        case .idle:
            NativePeerRailMessage(text: "Loading commit files…")
                .onAppear { onLoadCommitFiles(sha) }
        case .loading:
            NativePeerRailMessage(text: "Loading commit files…")
        case .failed(let message):
            VStack(alignment: .leading, spacing: 0) {
                NativePeerRailMessage(text: message)
                Button("Retry") { onLoadCommitFiles(sha) }
                    .buttonStyle(.plain)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("accent"))
                    .padding(.horizontal, scale.space[3])
                    .padding(.bottom, scale.space[2])
            }
        case .loaded(let result):
            if result.files.isEmpty {
                NativePeerRailMessage(text: "No files changed in this commit.")
            } else {
                treeSection(
                    sha,
                    files: result.files,
                    collapsedPaths: Binding(
                        get: { collapsedCommitPaths[sha] ?? [] },
                        set: { collapsedCommitPaths[sha] = $0 }
                    ),
                    document: { .commitDiff(path: $0.path, sha: sha) },
                    showsStageState: false,
                    showsHeader: false
                )
            }
            if result.truncated {
                NativePeerRailMessage(text: "The peer shortened this commit's file list.")
            }
        }
    }

    private func toggle(_ title: String) {
        if collapsedSections.remove(title) == nil { collapsedSections.insert(title) }
    }
}

/// A one-line status or failure note inside the peer rail.
struct NativePeerRailMessage: View {
    let text: String
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        Text(text)
            .font(scale.metaFont)
            .foregroundColor(theme.color("fg-dim"))
            .padding(scale.space[3])
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A peer's commit row: the local row's look, but a click lists its files below it.
private struct NativePeerCommitRow<MenuItems: View>: View {
    let commit: RemoteCommit
    let isLast: Bool
    let historical: Bool
    let isExpanded: Bool
    let stackEntry: GGStackEntry?
    let currentPositionIndicator: GGCurrentPositionIndicator?
    let codeHostKind: CodeHostKind?
    let onOpenRequest: (() -> Void)?
    let onToggle: () -> Void
    @ViewBuilder let menu: () -> MenuItems

    @StateObject private var copyFeedback = CopyFeedbackState()

    var body: some View {
        Button(action: onToggle) {
            CommitRowLabel(
                commit: CommitRowSummary(commit),
                isLast: isLast,
                isHistorical: historical,
                stackEntry: stackEntry,
                currentPositionIndicator: currentPositionIndicator,
                codeHostKind: codeHostKind,
                onGGOpenPR: onOpenRequest,
                isExpanded: isExpanded,
                onCopySHA: {
                    Clipboard.copy(commit.revision)
                    copyFeedback.show("Copied SHA")
                }
            )
        }
        .buttonStyle(.plain)
        .help(NativePeerChangesView.commitHelp(commit))
        .accessibilityLabel("\(commit.shortSha) \(commit.subject)")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .copyFeedbackOverlay(message: copyFeedback.message)
        .contextMenu { menu() }
    }
}

/// Commits a host worktree's staged changes. A suggested message fills only
/// the fields still blank.
struct NativePeerCommitSheet: View {
    let subtitle: String
    /// Without staged changes only an amend, of the message alone, can run.
    let hasStaged: Bool
    /// Nil when this Mac cannot suggest a message.
    let suggest: (@MainActor () async -> CommitMessageSuggestion?)?
    /// The error message to show, nil once committed.
    let commit: @MainActor (_ subject: String, _ body: String, _ amend: Bool) async -> String?
    /// The local editor's Commit & push, run on the host; nil hides it.
    var publish: Publish? = nil
    let onDismiss: () -> Void

    struct Publish {
        /// Its label, and why it is off, as the local editor reads them from the branch's review state.
        let availability: CommitPublishAvailability
        /// The error message to show, nil once published.
        let run: @MainActor (_ subject: String, _ body: String, _ amend: Bool, _ isDraft: Bool) async -> String?
    }

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var subject = ""
    @State private var messageBody = ""
    @State private var amend = false
    @State private var isSuggesting = false
    @State private var isCommitting = false
    @State private var isDraftRequest = false
    @State private var errorMessage: String?

    var body: some View {
        DialogContainer(
            title: "Commit",
            subtitle: subtitle,
            headerAccessory: { EmptyView() },
            content: {
                DialogField(label: "Subject") {
                    AlasField(text: $subject, focusOnAppear: true, onSubmit: commitChanges)
                        .aiBeam(isActive: isSuggesting)
                }
                DialogField(label: "Body") {
                    TextEditor(text: $messageBody)
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg"))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 80, maxHeight: 160)
                        .padding(scale.space[2])
                        .background(theme.color("bg-0"))
                        .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.5))
                        .aiBeam(isActive: isSuggesting)
                }
                Toggle("Amend the last commit", isOn: $amend)
                    .font(scale.metaFont)
                    .toggleStyle(.checkbox)
                if let publish {
                    publishRow(publish)
                }
                if let errorMessage {
                    Text(errorMessage).font(scale.metaFont).foregroundColor(.red)
                } else if !hasStaged && !amend {
                    Text("Stage changes before committing.").font(scale.metaFont).foregroundColor(theme.color("fg-dim"))
                }
            },
            cancelTitle: "Cancel",
            confirmTitle: amend ? "Amend" : "Commit",
            confirmStyle: .primary,
            onCancel: onDismiss,
            onConfirm: commitChanges,
            confirmEnabled: canCommit
        )
        .task {
            guard let suggest else { return }
            isSuggesting = true
            let suggestion = await suggest()
            isSuggesting = false
            guard let suggestion, !Task.isCancelled else { return }
            if subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { subject = suggestion.subject }
            if messageBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { messageBody = suggestion.body ?? "" }
        }
    }

    private var canCommit: Bool {
        !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isCommitting && (hasStaged || amend)
    }

    /// Commit & push beside its draft switch, as the local editor's publish button.
    private func publishRow(_ publish: Publish) -> some View {
        let availability = publish.availability
        return HStack(spacing: scale.space[2]) {
            if availability.showsDraftToggle {
                Toggle("Draft \(availability.reviewRequestLabel)", isOn: $isDraftRequest)
                    .font(scale.metaFont)
                    .toggleStyle(.checkbox)
                    .help("Create the \(availability.reviewRequestLabel) as a draft.")
            }
            Spacer()
            Button(isCommitting ? "Publishing…" : availability.label) { publishChanges(publish) }
                .disabled(!canCommit || !availability.isEnabled)
                .help(availability.disabledReason ?? availability.detail)
        }
    }

    private func publishChanges(_ publish: Publish) {
        guard canCommit, publish.availability.isEnabled else { return }
        isCommitting = true
        errorMessage = nil
        Task { @MainActor in
            errorMessage = await publish.run(subject, messageBody, amend, isDraftRequest)
            isCommitting = false
            if errorMessage == nil { onDismiss() }
        }
    }

    private func commitChanges() {
        guard canCommit else { return }
        isCommitting = true
        errorMessage = nil
        Task { @MainActor in
            errorMessage = await commit(subject, messageBody, amend)
            isCommitting = false
            if errorMessage == nil { onDismiss() }
        }
    }
}

/// The Create PR editor for a host worktree: its title, description and
/// draft switch over the branch's commits and diff, which the host reads and
/// then opens the request with.
struct NativePeerReviewRequestSheet: View {
    let kind: CodeHostKind
    let subtitle: String
    let load: @MainActor () async -> Result<HostReviewRequestDraft, NativePeerReviewGitClientError>
    /// Why the request cannot be created with this title and description, as the local editor says it.
    let blocker: (_ title: String, _ body: String) -> String?
    /// The error message to show, nil once created.
    let create: @MainActor (_ title: String, _ body: String, _ isDraft: Bool, _ draft: HostReviewRequestDraft) async -> String?
    /// Writes a title and description on the host, as the local editor's Generate; nil hides it.
    var generate: (@MainActor () async -> Result<(title: String, body: String), NativePeerReviewGitClientError>)? = nil
    /// Opens the branch's diff in a review, as the local editor's Review Branch Diff; the error
    /// message, nil once it shows. Nil hides it.
    var reviewDiff: (@MainActor (_ draft: HostReviewRequestDraft) async -> String?)? = nil
    /// Reads the drafted branch's diff from the host, as the local editor shows it below its
    /// fields: the session and whether the host cut it off. Nil hides it.
    var loadDiff: (@MainActor (_ draft: HostReviewRequestDraft) async -> Result<(session: DiffReviewLoadedSession, truncated: Bool), NativePeerReviewGitClientError>)? = nil
    var codeFontFamily = ""
    var codeFontSize: CGFloat = 13
    /// The diff layout this Mac's diffs share, as the local editor's.
    var layoutMode: Binding<DiffLayoutMode> = .constant(.stacked)
    let onDismiss: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var draft: HostReviewRequestDraft?
    @State private var title = ""
    @State private var bodyText = ""
    @State private var isDraft = false
    @State private var isCreating = false
    @State private var isGenerating = false
    @State private var isOpeningDiff = false
    @State private var errorMessage: String?
    @State private var diff: BranchDiff?
    @State private var selectedFileID: DiffReviewFileID?
    @State private var railCollapsed = false
    @State private var reviewSummaryCollapsed = false
    @State private var wrapLines = false
    @State private var showWhitespace = false

    private enum BranchDiff {
        case loading
        case loaded(DiffReviewLoadedSession, truncated: Bool)
        case failed(String)
    }

    /// How many commit subjects the editor lists before summing up the rest.
    static let listedCommits = 8
    /// The editor's width once it shows the branch's diff, which needs room for its file rail.
    static let diffWidth: CGFloat = 900

    /// Whether the editor shows `draft`'s diff: only a host that sends where the branch forks.
    private var showsDiff: Bool {
        loadDiff != nil && draft?.mergeBaseSHA != nil && draft?.headSHA != nil
    }

    var body: some View {
        DialogContainer(
            title: kind.createReviewRequestTitle,
            subtitle: subtitle,
            width: showsDiff ? Self.diffWidth : DialogContainerLayout.defaultWidth,
            headerAccessory: {
                if generate != nil {
                    Button(isGenerating ? "Generating…" : "Generate", action: generateMessage)
                        .disabled(isGenerating || isCreating || draft == nil)
                        .help("Write the title and description with the AI tool picked on the host")
                }
            },
            content: {
                DialogField(label: "Title") {
                    AlasField(text: $title, focusOnAppear: true, onSubmit: createRequest)
                        .aiBeam(isActive: isGenerating)
                }
                DialogField(label: "Description") {
                    TextEditor(text: $bodyText)
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg"))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 120, maxHeight: 240)
                        .padding(scale.space[2])
                        .background(theme.color("bg-0"))
                        .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.5))
                        .aiBeam(isActive: isGenerating)
                }
                Toggle("Create as draft", isOn: $isDraft)
                    .font(scale.metaFont)
                    .toggleStyle(.checkbox)
                if let draft {
                    commits(draft)
                    if showsDiff {
                        branchDiff(draft)
                    }
                }
                if let message = errorMessage ?? (draft == nil ? nil : blocker(title, bodyText)) {
                    Text(message).font(scale.metaFont).foregroundColor(errorMessage == nil ? theme.color("fg-dim") : .red)
                } else if draft?.hasUncommittedChanges == true {
                    Text("Uncommitted changes are present but excluded from this \(kind.reviewRequestLabel).")
                        .font(scale.metaFont).foregroundColor(theme.color("fg-dim"))
                }
            },
            cancelTitle: "Cancel",
            confirmTitle: isCreating ? "Creating…" : kind.createReviewRequestTitle,
            confirmStyle: .primary,
            onCancel: onDismiss,
            onConfirm: createRequest,
            confirmEnabled: canCreate
        )
        .task {
            switch await load() {
            case .success(let loaded):
                draft = loaded
                // As the local editor: a single commit starts the title and description.
                if loaded.commitSubjects.count == 1, title.isEmpty, bodyText.isEmpty, let subject = loaded.commitSubjects.first {
                    title = subject
                    bodyText = loaded.singleCommitBody ?? ""
                }
                if showsDiff, let loadDiff {
                    diff = .loading
                    switch await loadDiff(loaded) {
                    case .success(let read): diff = .loaded(read.session, truncated: read.truncated)
                    case .failure(let error): diff = .failed(error.message)
                    }
                }
            case .failure(let error):
                errorMessage = error.message
            }
        }
    }

    /// The branch's changes against `draft`'s base, as the local editor's Branch diff.
    @ViewBuilder
    private func branchDiff(_ draft: HostReviewRequestDraft) -> some View {
        VStack(alignment: .leading, spacing: scale.space[2]) {
            HStack(spacing: scale.space[3]) {
                Text("Branch diff")
                    .font(scale.meta.font(weight: .semibold))
                    .foregroundColor(theme.color("fg"))
                Text("\(draft.baseBranch) -> HEAD")
                    .font(scale.meta.font(design: .monospaced))
                    .foregroundColor(theme.color("fg-dim"))
                if case .loaded(let session, _) = diff {
                    Text("\(session.files.count) file\(session.files.count == 1 ? "" : "s")")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-dim"))
                    Text("+\(session.summary.totalAdditions)")
                        .font(scale.meta.font(weight: .medium, design: .monospaced))
                        .foregroundColor(theme.color("add"))
                    Text("-\(session.summary.totalDeletions)")
                        .font(scale.meta.font(weight: .medium, design: .monospaced))
                        .foregroundColor(theme.color("del"))
                }
                Spacer()
            }
            Group {
                switch diff {
                case .loading, nil:
                    Spinner()
                        .frame(width: 16, height: 16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let message):
                    diffMessage(message, color: "del")
                case .loaded(let session, _) where session.files.isEmpty:
                    diffMessage("There are no committed changes between \(draft.baseBranch) and HEAD.")
                case .loaded(let session, let truncated):
                    VStack(spacing: 0) {
                        if truncated {
                            Text("The host cut off part of this diff; some files or lines are not shown.")
                                .font(scale.metaFont)
                                .foregroundColor(theme.color("fg-dim"))
                                .padding(scale.space[2])
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        DiffReviewSurface(
                            session: session,
                            selectedFileID: $selectedFileID,
                            railCollapsed: $railCollapsed,
                            reviewSummaryCollapsed: $reviewSummaryCollapsed,
                            layoutMode: layoutMode,
                            wrapLines: $wrapLines,
                            showWhitespace: $showWhitespace,
                            codeFontFamily: codeFontFamily,
                            codeFontSize: codeFontSize,
                            showsSourceBadges: false,
                            showsRailDisplayControls: true,
                            // Nothing here keeps a comment: the host saves them in a review.
                            allowsDraftCommentCreation: false,
                            allowsNonLineDraftCommentCreation: false
                        )
                    }
                }
            }
            .frame(height: 360)
            .background(theme.color("bg-0"))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
            .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("line"), lineWidth: 0.5))
        }
    }

    private func diffMessage(_ text: String, color: String = "fg-dim") -> some View {
        Text(text)
            .font(scale.metaFont)
            .foregroundColor(theme.color(color))
            .multilineTextAlignment(.center)
            .padding(scale.space[3])
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func commits(_ draft: HostReviewRequestDraft) -> some View {
        DialogField(label: "\(draft.commitSubjects.count) commit\(draft.commitSubjects.count == 1 ? "" : "s") into \(draft.baseBranch)") {
            VStack(alignment: .leading, spacing: scale.space[1]) {
                ForEach(Array(draft.commitSubjects.prefix(Self.listedCommits).enumerated()), id: \.offset) { _, subject in
                    Text(subject).font(scale.metaFont).foregroundColor(theme.color("fg")).lineLimit(1).truncationMode(.tail)
                }
                if draft.commitSubjects.count > Self.listedCommits {
                    Text("and \(draft.commitSubjects.count - Self.listedCommits) more")
                        .font(scale.metaFont).foregroundColor(theme.color("fg-dim"))
                }
                if reviewDiff != nil {
                    Button(isOpeningDiff ? "Opening…" : "Review Branch Diff") { openDiff(draft) }
                        .disabled(isOpeningDiff || isCreating || draft.headSHA == nil)
                        .help("Open the branch's changes against \(draft.baseBranch) in a review")
                }
            }
        }
    }

    /// Opens the branch's review and closes the editor, as the local Review Branch Diff opens a tab.
    private func openDiff(_ draft: HostReviewRequestDraft) {
        guard let reviewDiff, !isOpeningDiff else { return }
        isOpeningDiff = true
        errorMessage = nil
        Task { @MainActor in
            errorMessage = await reviewDiff(draft)
            isOpeningDiff = false
            if errorMessage == nil { onDismiss() }
        }
    }

    private var canCreate: Bool {
        guard let draft, draft.headSHA != nil, !isCreating, !isGenerating else { return false }
        return blocker(title, bodyText) == nil
    }

    /// Replaces the title and description with the host's, as the local Generate does.
    private func generateMessage() {
        guard let generate, !isGenerating else { return }
        isGenerating = true
        errorMessage = nil
        Task { @MainActor in
            defer { isGenerating = false }
            switch await generate() {
            case .success(let message):
                title = message.title
                bodyText = message.body
            case .failure(let error):
                errorMessage = error.message
            }
        }
    }

    private func createRequest() {
        guard canCreate, let draft else { return }
        isCreating = true
        errorMessage = nil
        Task { @MainActor in
            errorMessage = await create(title, bodyText, isDraft, draft)
            isCreating = false
            if errorMessage == nil { onDismiss() }
        }
    }
}
