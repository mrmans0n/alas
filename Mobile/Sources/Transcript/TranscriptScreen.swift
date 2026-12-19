import AlasRemoteKit
import SwiftUI

/// One session's live transcript.
struct TranscriptScreen: View {
    @Environment(SessionRegistry.self) private var registry
    let hostID: UUID
    let sessionId: String
    @State private var held: (session: TranscriptSession, token: ListenerToken)?
    @State private var workspace: SessionWorkspace?
    @State private var workspaceToken: ListenerToken?
    /// What chip cards read and do for this screen.
    @State private var chipActions: ChipActions?
    /// Owns this screen's pushed diff or file: the same session may be open in another tab too.
    @State private var screenID = UUID()
    @State private var visible = false
    /// Changes or Files, pushed over the transcript.
    @State private var pane: Pane?
    /// Owns the diff or file pushed from a pane, so the transcript's own destinations stay out of it.
    @State private var paneID = UUID()
    @State private var showSettings = false
    @State private var summarizing = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var renamingBranch = false
    @State private var newBranch = ""
    /// The branch the Rename Branch dialog opened on.
    @State private var renamedBranch = ""
    @State private var confirmingArchive = false
    @State private var actionError: String?
    /// What a slow worktree or session action is doing, shown until the host answers.
    @State private var progress: String?
    /// The worktree a Delete awaits confirmation for, as it was when the user asked.
    @State private var deleting: SessionWorkspace.RemovalTarget?
    /// A worktree removal the host refused in a way the user may overrule.
    @State private var overruling: Overruling?
    @Environment(\.dismiss) private var dismiss
    /// The worktree whose terminals are pushed from this screen.
    @State private var terminalsWorktree: String?
    @State private var preview: RunPreviewSession?
    @State private var runTerminal: PeerConsoleSummary?
    /// Only the latest Run or Restart from this screen may push a terminal.
    @State private var runNavigation: UUID?
    /// The subagent whose transcript is pushed from this screen; it reads through this screen's session.
    @State private var openedSubagent: RemoteWireMessage.Subagent?
    /// The delegated child, or the delegating parent, pushed from this screen.
    @State private var delegated: String?

    var body: some View {
        Group {
            if let session = held?.session, let workspace {
                content(session, workspace)
            } else {
                Color(.systemBackground)
            }
        }
        // On the view that stays mounted: a destination owned by the conditional content would go
        // with it.
        .navigationDestination(item: $terminalsWorktree) { worktreeId in
            TerminalsList(hub: registry.hub, hostID: hostID, worktreeId: worktreeId)
        }
        .navigationDestination(isPresented: Binding(
            get: { runTerminal != nil }, set: { if !$0 { runTerminal = nil } })) {
            if let runTerminal {
                TerminalScreen(hub: registry.hub, hostID: hostID, console: runTerminal)
            }
        }
        .navigationDestination(isPresented: Binding(
            get: { openedSubagent != nil }, set: { if !$0 { openedSubagent = nil } })) {
            if let openedSubagent, let session = held?.session {
                SubagentScreen(session: session, subagent: openedSubagent)
                    .environment(\.openURL, OpenURLAction { url in
                        openPreview(url, in: session) ?? .systemAction
                    })
            }
        }
        .navigationDestination(item: $delegated) { id in
            TranscriptScreen(hostID: hostID, sessionId: id)
        }
        .navigationDestination(item: $pane) { pane in
            if let session = held?.session, let workspace { paneScreen(pane, session, workspace) }
        }
        .sheet(item: $preview) { RunPreviewView(session: $0) }
        .onAppear {
            visible = true
            acquire()
        }
        .onDisappear {
            visible = false
            runNavigation = nil
            // A view pushed from this screen (a diff, a file) covers it and fires this too; keep
            // the session and workspace alive until the screen itself leaves the stack.
            // Checked a turn later so a pushed view popped along with this screen has cleared
            // its state first (ReviewScreen's own onDisappear), and so a screen that came straight
            // back keeps what it holds.
            Task { @MainActor in
                if visible || terminalsWorktree != nil || runTerminal != nil || openedSubagent != nil || delegated != nil
                    || preview != nil || pane != nil || workspace?.hasPushedChild(screenID) == true { return }
                held = nil
                workspaceToken = nil
            }
        }
    }

    private enum Pane: Hashable {
        case changes, files
    }

    private func openPreview(_ url: URL, in session: TranscriptSession) -> OpenURLAction.Result? {
        guard RemoteRunPreview.isLoopbackWebURL(url) else { return nil }
        // A workspace checkout's session has no worktree of its own; its runs are the focused member's.
        guard let summary = session.summary, summary.serverId == nil,
              let worktreeID = summary.worktreeId ?? workspace?.repositoryTarget?.worktreeId else {
            actionError = session.summary?.serverId == nil && session.summary?.worktreeId == nil
                ? "Run previews aren't available for workspace sessions yet."
                : "Open this worktree directly on its paired host to preview its runs."
            return .handled
        }
        preview = RunPreviewSession(hub: registry.hub, hostID: hostID, worktreeID: worktreeID, endpoint: url)
        return .handled
    }

    /// A plain folder has no git changes to show.
    private func hasChanges(_ session: TranscriptSession) -> Bool {
        session.summary?.worktree?.isFolder != true
    }

    private func acquire() {
        guard held == nil else { return }
        let (session, token) = registry.acquire(hostID: hostID, sessionId: sessionId)
        held = (session, token)
        let workspace = registry.workspace(hostID: hostID, sessionId: sessionId)
        workspaceToken = workspace.activate()
        self.workspace = workspace
        chipActions = ChipActions(session: session, workspace: workspace, owner: screenID)
    }

    private func content(_ session: TranscriptSession, _ workspace: SessionWorkspace) -> some View {
        let openChanges: (() -> Void)? = hasChanges(session) ? { pane = .changes } : nil
        let base = workspaceDestinations(
            TranscriptContent(session: session, openSubagent: { openedSubagent = $0 }), session, workspace, owner: screenID)
            .onChange(of: session.streamingState, initial: true) { workspace.noteStreaming(session.streamingState) }
            .sheet(isPresented: Binding(
                get: { session.sideQuestion.map { !$0.kept } ?? false },
                set: { if !$0 { session.dismissSideQuestion() } })) {
                SideQuestionSheet(hostID: hostID, parent: session)
            }
            // A kept side question is a regular session now: open it.
            .onChange(of: session.sideQuestion?.kept) { _, kept in
                guard kept == true, let side = session.sideQuestion?.sideSessionId else { return }
                session.dismissSideQuestion()
                delegated = side
            }
            .safeAreaInset(edge: .bottom) {
                if !session.hasEnded {
                    // One container, so the floating glass layers composite together over the stream.
                    GlassEffectContainer {
                        VStack(spacing: 0) {
                            changesPill(session, workspace)
                            RequestCard(session: session).environment(\.cardFloats, true).padding(.horizontal, 12).padding(.bottom, 4)
                            ComposerBar(session: session, onOpenSettings: { showSettings = true },
                                        onShip: workspace.canShepherd ? { ship(session, workspace) } : nil,
                                        actions: chipActions)
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        changesPill(session, workspace)
                        EndedBar(session: session)
                    }
                }
            }
            // Below the request cards, so links in a plan under review route too.
            .environment(\.openURL, linkRouter(session, workspace, owner: screenID))
            .environment(\.chipActions, chipActions)
            // A Ship or review card's "Review changes" pushes Changes.
            .environment(\.openSessionChanges, openChanges)
            .background(Color(.systemBackground))
            .navigationTitle(session.summary?.title ?? "Session")
            .navigationSubtitle(subtitle(session))
            .navigationBarTitleDisplayMode(.inline)
            .sessionTabBar()
            .toolbarTitleMenu {
                if isOffline {
                    Button("Reconnect", systemImage: "arrow.clockwise") { registry.hub.connectAll() }
                }
                if !session.hasEnded {
                    Button("Rename…", systemImage: "pencil") {
                        newTitle = session.summary?.title ?? ""
                        renaming = true
                    }
                    Button("Session Settings", systemImage: "slider.horizontal.3") { showSettings = true }
                }
                if SessionRecapModel.isAvailable, !session.items.isEmpty {
                    Button("Summarize Session", systemImage: "sparkles") { summarizing = true }
                }
                if !session.hasEnded {
                    if let branch = workspace.renamableBranch {
                        Button("Rename Branch…", systemImage: "arrow.triangle.branch") {
                            newBranch = branch
                            renamedBranch = branch
                            renamingBranch = true
                        }
                    }
                    if session.supportsSessionTabs {
                        Button("Close Session", systemImage: "xmark.circle") { session.closeTab() }
                            .disabled(session.tabAction != nil)
                    }
                }
                if let parentId = session.summary?.parentSessionId,
                   let parent = registry.hub.sessions(of: hostID).first(where: { $0.id == parentId }) {
                    Button("Delegated by \(parent.title)", systemImage: "arrow.turn.left.up") { delegated = parent.id }
                }
                if let worktree = session.summary?.worktree {
                    CopyWorktreeButtons(summary: worktree)
                }
                if workspace.canArchive {
                    Button("Archive Session", systemImage: "archivebox", role: .destructive) { confirmingArchive = true }
                }
                if let target = workspace.removalTarget {
                    Section {
                        Button("Archive Worktree", systemImage: "archivebox") { removeWorktree(workspace, .archive, of: target) }
                        Button("Delete Worktree…", systemImage: "trash", role: .destructive) { deleting = target }
                    }
                }
            }
            .toolbar {
                if hasChanges(session) {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Changes", systemImage: "plusminus") { pane = .changes }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Files", systemImage: "folder") { pane = .files }
                }
                if !session.hasEnded, workspace.canShepherd, workspace.shepherdLoaded {
                    ToolbarItem(placement: .primaryAction) { ShepherdPill(workspace: workspace, isBusy: session.streamingState != "idle") }
                }
                let children = registry.hub.sessions(of: hostID).filter { $0.parentSessionId == sessionId }
                if !children.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Menu("Delegated Sessions", systemImage: "arrow.triangle.branch") {
                            ForEach(children, id: \.id) { child in
                                Button(child.title) { delegated = child.id }
                            }
                        }
                    }
                }
                if workspace.canRun, !workspace.runScripts.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Menu("Run", systemImage: "play") {
                            ForEach(workspace.runScripts, id: \.key) { script in
                                Menu(script.name) {
                                    Button("Run", systemImage: "play") { run(workspace, .start, script) }
                                    Button("Restart", systemImage: "arrow.clockwise") { run(workspace, .restart, script) }
                                    Button("Stop", systemImage: "stop", role: .destructive) { run(workspace, .stop, script) }
                                }
                            }
                        }
                    }
                }
                if let worktreeId = session.summary?.worktreeId,
                   registry.hub.supports(PeerConsoleCapability.phoneV1, on: hostID) {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Terminals", systemImage: "terminal") { terminalsWorktree = worktreeId }
                    }
                }
            }
            .overlay {
                if let busy = progress ?? (session.tabAction == .close ? "Closing session…" : nil) {
                    ProgressView(busy)
                        .padding(20)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .disabled(progress != nil)
            .sheet(isPresented: $showSettings) { SessionSettingsSheet(session: session) }
            .sheet(isPresented: $summarizing) { SessionRecapSheet(session: session) }
            .alert("Couldn't do that", isPresented: Binding { session.tabActionError != nil } set: { if !$0 { session.tabActionError = nil } }) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(session.tabActionError ?? "")
            }
            .alert("Rename Session", isPresented: $renaming) {
                TextField("Title", text: $newTitle)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { session.rename(newTitle) }
            }
        return lifecycleDialogs(base, workspace)
    }

    /// The title menu's lifecycle prompts, apart so the screen's modifier chain type-checks in time.
    private func lifecycleDialogs(_ view: some View, _ workspace: SessionWorkspace) -> some View {
        view
            .alert("Rename Branch", isPresented: $renamingBranch) {
                TextField("Branch", text: $newBranch).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    let branch = newBranch.trimmingCharacters(in: .whitespaces)
                    guard !branch.isEmpty, branch != renamedBranch else { return }
                    Task { actionError = await workspace.renameBranch(from: renamedBranch, to: branch) }
                }
            }
            .confirmationDialog("Archive this session?", isPresented: $confirmingArchive, titleVisibility: .visible) {
                Button("Archive", role: .destructive) {
                    Task {
                        progress = "Archiving session…"
                        defer { progress = nil }
                        if let error = await workspace.archiveSession() { actionError = error } else { dismiss() }
                    }
                }
            } message: {
                Text("The session stops and leaves the session list.")
            }
            .confirmationDialog("Delete this worktree?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
                                titleVisibility: .visible, presenting: deleting) { target in
                Button("Delete", role: .destructive) { removeWorktree(workspace, .delete, of: target) }
            } message: { _ in
                Text("Its folder is removed from the machine. The branch is deleted too once it's merged.")
            }
            .confirmationDialog(overruling?.failure.message ?? "", isPresented: Binding { overruling != nil } set: { if !$0 { overruling = nil } },
                                titleVisibility: .visible, presenting: overruling) { held in
                Button(held.failure.overrule == .force ? "Delete Anyway" : "Discard Changes", role: .destructive) {
                    removeWorktree(workspace, held.removal, of: held.target, force: held.force || held.failure.overrule == .force,
                                   discard: held.discard || held.failure.overrule == .discardUnsavedEdits)
                }
            }
            .alert("Couldn't do that", isPresented: Binding { actionError != nil } set: { if !$0 { actionError = nil } }) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(actionError ?? "")
            }
    }

    private struct Overruling {
        let removal: SessionWorkspace.WorktreeRemoval
        let target: SessionWorkspace.RemovalTarget
        let failure: RemoteGitFailure
        let force: Bool
        let discard: Bool
    }

    /// `/ship` from the composer: the Ship menu's action, refused while the session already shepherds a PR.
    /// The host ships only for the session's driver, so a phone that is watching takes over first, as a
    /// sent prompt does; otherwise `/ship` would fall through and reach the agent as plain text.
    private func ship(_ session: TranscriptSession, _ workspace: SessionWorkspace) -> String? {
        if let shepherd = workspace.shepherd {
            return shepherd.number.map { "This session already shepherds \($0)." } ?? "This session already shepherds a pull request."
        }
        Task {
            if !session.canDrive {
                session.takeOver()
                // On a timeout the host's own refusal says another device drives it.
                _ = await RemoteDriveWait.untilDriving { session.canDrive }
            }
            if let error = await workspace.shepherd(.ship) { actionError = error }
        }
        return nil
    }

    private func run(_ workspace: SessionWorkspace, _ action: RemoteRunAction, _ script: RemoteRunScript) {
        let navigation = UUID()
        runNavigation = navigation
        Task {
            let error = await workspace.run(action, script) { console in
                guard visible, runNavigation == navigation else { return }
                runTerminal = console
            }
            if let error { actionError = error }
        }
    }

    /// Sends the removal; a refusal the user may overrule asks again, any other shows.
    private func removeWorktree(_ workspace: SessionWorkspace, _ removal: SessionWorkspace.WorktreeRemoval,
                                of target: SessionWorkspace.RemovalTarget, force: Bool = false, discard: Bool = false) {
        Task {
            progress = removal == .delete ? "Deleting worktree…" : "Archiving worktree…"
            defer { progress = nil }
            guard let failure = await workspace.removeWorktree(removal, of: target, force: force, discard: discard) else { return dismiss() }
            if failure.overrule != nil {
                overruling = Overruling(removal: removal, target: target, failure: failure, force: force, discard: discard)
            } else {
                actionError = failure.message
            }
        }
    }

    /// The web's Changes badge: the loaded count, else the worktree summary's; nil when clean.
    private func changesBadge(_ session: TranscriptSession, _ workspace: SessionWorkspace) -> String? {
        let loaded: ChangeListReply? = if case .loaded(let reply) = workspace.changes, reply.metricsAvailable { reply } else { nil }
        return RemoteChangesRules.badge(
            loaded: loaded?.changedFiles.count, truncated: loaded?.truncated ?? false,
            fallback: session.summary?.worktree?.changedFileCount ?? 0)
    }

    /// The changed-file count over the composer, so a dirty worktree reads at a glance. Not in the nav
    /// bar: on a phone the title and subtitle take it, and every button there folds into the ⋯ menu.
    @ViewBuilder
    private func changesPill(_ session: TranscriptSession, _ workspace: SessionWorkspace) -> some View {
        if hasChanges(session), let badge = changesBadge(session, workspace) {
            Button { pane = .changes } label: {
                Label(badge == "1" ? "1 file changed" : "\(badge) files changed", systemImage: "plusminus")
                    .font(.footnote.weight(.medium))
                    .monospacedDigit()
            }
            .buttonStyle(.glass)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    /// Changes or Files as a page of its own. It routes what it opens through its own owner, so the
    /// review or file pushes above it rather than from the transcript beneath.
    private func paneScreen(_ pane: Pane, _ session: TranscriptSession, _ workspace: SessionWorkspace) -> some View {
        workspaceDestinations(
            Group {
                switch pane {
                case .changes: ChangesView(workspace: workspace, owner: paneID)
                case .files: FilesView(workspace: workspace, session: session, owner: paneID)
                }
            }, session, workspace, owner: paneID)
            .background(Color(.systemBackground))
            .navigationTitle(pane == .changes ? "Changes" : "Files")
            .navigationBarTitleDisplayMode(.inline)
            .sessionTabBar()
            // So a request that arrives while reading a diff isn't missed.
            .safeAreaInset(edge: .bottom) {
                if !session.hasEnded {
                    RequestCard(session: session).environment(\.cardFloats, true).padding(.horizontal, 12).padding(.bottom, 4)
                }
            }
            .environment(\.openURL, linkRouter(session, workspace, owner: paneID))
            .environment(\.chipActions, chipActions)
    }

    /// The review, commit and file `owner` pushes; each lives on a view that stays mounted beneath it.
    private func workspaceDestinations(_ view: some View, _ session: TranscriptSession, _ workspace: SessionWorkspace,
                                       owner: UUID) -> some View {
        view
            .navigationDestination(isPresented: Binding(
                get: { workspace.pushedBy == owner && workspace.review?.source.isCommit == false },
                set: { if !$0 { workspace.closeReview() } })) {
                if let review = workspace.review { ReviewScreen(workspace: workspace, source: review.source, focus: review.focus) }
            }
            // A commit's own review pushes from its file list.
            .navigationDestination(isPresented: Binding(
                get: { workspace.commit != nil && workspace.pushedBy == owner },
                set: { if !$0 { workspace.closeCommit() } })) {
                CommitFilesView(workspace: workspace)
            }
            .navigationDestination(isPresented: Binding(
                get: { workspace.file != nil && workspace.pushedBy == owner },
                set: { if !$0 { workspace.closeFile() } })) {
                FileViewer(workspace: workspace, session: session, openPreview: { openPreview($0, in: session) })
            }
    }

    /// A file link opens in the file viewer pushed by `owner`; one outside the worktree opens nothing.
    private func linkRouter(_ session: TranscriptSession, _ workspace: SessionWorkspace, owner: UUID) -> OpenURLAction {
        OpenURLAction { url in
            if let result = openPreview(url, in: session) { return result }
            switch RemoteTranscriptLink.route(url, worktreeRoot: session.worktreeRoot) {
            case .file(let path):
                // A checkout's relative links start at its root: open the one in the member that holds it.
                if workspace.checkout != nil {
                    if !workspace.openCheckoutLink(rootRelative: path, by: owner) { actionError = SessionWorkspace.linkOutsideMembers }
                    return .handled
                }
                workspace.openFile(path, by: owner)
                return .handled
            case .system: return .systemAction
            case .discard: return .discarded
            }
        }
    }

    private func subtitle(_ session: TranscriptSession) -> String {
        let status: String? = switch session.streamingState {
        case "streaming": "Working"
        case "awaitingPermission": "Needs permission"
        case "awaitingInput": "Waiting for input"
        default: nil
        }
        let hub = registry.hub
        let paired = hub.hosts.first { $0.id == hostID }?.name
        let machine = session.summary.map { $0.machineName(pairedName: paired, pairedCount: hub.hosts.count) }
            ?? (hub.hosts.count > 1 ? paired : nil)
        return [machine, isOffline ? "Offline" : nil, session.summary?.worktree?.branch, status]
            .compactMap(\.self).joined(separator: " · ")
    }

    private var isOffline: Bool { registry.hub.state(of: hostID) == .offline }
}

/// Its own view so a streamed delta re-evaluates only the scroller, not the screen around it.
private struct TranscriptContent: View {
    @Bindable var session: TranscriptSession
    /// Shows only the rows from this transcript index on, as a side question's answer does.
    var from: Int? = nil
    let openSubagent: (RemoteWireMessage.Subagent) -> Void

    var body: some View {
        let items = session.items(from: from)
        // Older pages below `from` hold nothing to show.
        let canLoadOlder = session.canLoadOlder && from.map { $0 < (session.items.first?.message.index ?? 0) } ?? true
        // Rows scroll on under the glass tab picker and composer.
        ScrollsUnderBars { insets in
            TranscriptCollectionView(
                items: items, expanded: $session.expanded, canLoadOlder: canLoadOlder,
                loadOlder: session.loadOlder, image: session.image(for:), session: session,
                sendCount: session.sendCount, openSubagent: openSubagent, insets: insets)
        }
        .overlay {
            // A side answer's sheet shows its own progress until its first row.
            if items.isEmpty, !session.hasEnded, from == nil {
                if session.hasSnapshot {
                    ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right")
                } else if session.hostState != .online {
                    ContentUnavailableView("Waiting for \(session.hostName) to come online…", systemImage: "wifi.slash",
                                           description: Text(session.hostState.label))
                } else {
                    ProgressView()
                }
            }
        }
    }
}

/// A `/btw` question's answer, from the hidden side session the host forked for it. Close deletes it,
/// as on the Mac; Keep turns it into a regular session.
private struct SideQuestionSheet: View {
    @Environment(SessionRegistry.self) private var registry
    let hostID: UUID
    let parent: TranscriptSession
    @State private var held: (session: TranscriptSession, token: ListenerToken)?

    private var entry: TranscriptSession.SideQuestion? { parent.sideQuestion }

    var body: some View {
        NavigationStack {
            Group {
                if let error = entry?.error {
                    ContentUnavailableView("Couldn't Ask", systemImage: "exclamationmark.bubble", description: Text(error))
                } else if let side = held?.session {
                    // The parent's conversation, copied in for the side agent, stays out of the answer.
                    // Older hosts don't say where it ends, and show it all.
                    TranscriptContent(session: side, from: entry?.answerStart, openSubagent: { _ in })
                        // No tab picker under the bar here, so the first row needs its own gap
                        // below the Close and Keep buttons.
                        .safeAreaPadding(.top, 12)
                        // The side session is hidden from the host's list, so the transcript's own
                        // waiting states don't apply.
                        .overlay { if side.items(from: entry?.answerStart).isEmpty { ProgressView() } }
                        .safeAreaInset(edge: .bottom) {
                            RequestCard(session: side).padding(.horizontal, 12).padding(.bottom, 4)
                        }
                } else {
                    ProgressView("Asking…")
                }
            }
            .navigationTitle(entry?.question ?? "Side Question")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { parent.dismissSideQuestion() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(entry?.isKeeping == true ? "Keeping…" : "Keep") { parent.keepSideQuestion() }
                        .disabled(entry?.sideSessionId == nil || entry?.error != nil || entry?.isKeeping == true)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        // A swipe would delete the answer with it; Close says so.
        .interactiveDismissDisabled()
        .onChange(of: entry?.sideSessionId, initial: true) { _, side in
            held = side.map { registry.acquire(hostID: hostID, sessionId: $0) }
        }
    }
}

/// Under an ended session: says so, with Reopen where the host reopens session tabs.
private struct EndedBar: View {
    let session: TranscriptSession

    var body: some View {
        HStack(spacing: 12) {
            Text("This session has ended.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if session.supportsSessionTabs {
                Button(session.tabAction == .reopen ? "Reopening…" : "Reopen") { session.reopenTab() }
                    .font(.footnote.weight(.semibold))
                    .disabled(session.tabAction != nil)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

/// On the iPhone a conversation gets the whole screen, as in Messages; the composer takes the tab bar's
/// place. Where the session sits beside its list (iPad), the tabs stay. Each page pushed from a session
/// applies it too: a pushed page shows the tab bar again unless it says otherwise.
private struct SessionTabBar: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        content.toolbar(sizeClass == .compact ? .hidden : .automatic, for: .tabBar)
    }
}

extension View {
    func sessionTabBar() -> some View { modifier(SessionTabBar()) }
}
