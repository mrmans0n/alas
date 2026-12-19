import AppKit
import SwiftUI

/// The selected peer worktree's tabs, drawn in the local tab bar's strip:
/// a peer marker, one item per host tab in the host's order, then the
/// documents this Mac opened over the worktree.
struct NativePeerTabBar: View {
    @Bindable var client: NativePeerSessions
    let selection: NativePeerWorktreeSelection
    let agentLookup: (String) -> AgentDefinition?
    let sidebarHidden: Bool
    let onRevealSidebar: () -> Void
    let onCloseSession: (String) -> Void
    /// Closes a console tab, which ends the console on the peer.
    let onCloseConsole: (_ consoleId: String, _ peerName: String) -> Void
    let onRenameSession: (RemoteSessionSummary) -> Void
    let onCopySessionMarkdown: (RemoteSessionSummary) -> Void
    let onSaveSessionMarkdown: (RemoteSessionSummary) -> Void
    let onArchiveSession: (RemoteSessionSummary) -> Void
    /// A context menu's batch close, which asks once for the host tabs in it.
    let onCloseTabs: ([NativePeerCenterTab]) -> Void
    /// Brings the peer's Run tab forward, as the activity pill's run list does locally.
    let onShowRuns: () -> Void
    @Environment(\.designScale) private var scale
    /// The host's run scripts, read when a worktree is selected and as its
    /// runs change, with the selection that asked: the ▶ menu lists them only
    /// for that selection, so it never offers one worktree's scripts on another.
    @State private var scriptListing: ScriptListing?

    private struct ScriptListing {
        let selection: NativePeerWorktreeSelection
        let scripts: [HostRunScript]?
    }

    /// The listing for the shown selection; nil while it is being read.
    private var listing: ScriptListing? { scriptListing?.selection == selection ? scriptListing : nil }
    private var runScripts: [HostRunScript]? { listing?.scripts }

    private var peer: NativePeerGroup? {
        client.snapshot.groups.first { $0.serverId == selection.serverId }
    }

    /// A tab drag's worktree: one dragged from another worktree's strip moves nothing here.
    private var dragScope: String { "\(selection.serverId)\u{1F}\(selection.worktreeId)" }

    /// The host's tabs, in the order they were dragged to on this Mac.
    private var rows: [NativePeerTabRow] {
        let rows = peer?.repos(ordering: .manual).lazy.flatMap(\.worktrees)
            .first { $0.id == selection.worktreeId }?.tabRows ?? []
        let order = client.orderedHostTabs(rows.map(\.id), in: selection)
        return order.compactMap { tab in rows.first { $0.id == tab } }
    }

    var body: some View {
        let rows = rows
        let activeTab = client.activeCenterTab
        let canCloseSessions = client.canCloseSessionTabs(on: selection.serverId)
        let canCloseConsoles = client.consoles?.canTerminate(serverId: selection.serverId) == true
        let strip = rows.map { NativePeerCenterTab.host($0.id) } + client.localTabs
        let closable: (NativePeerCenterTab) -> Bool = { tab in
            switch tab {
            case .host(.session): canCloseSessions
            case .host(.console): canCloseConsoles
            case .document, .fileHistory, .review, .commit: true
            }
        }
        TabStrip(
            activeId: activeTab,
            isEmpty: rows.isEmpty && client.localTabs.isEmpty,
            sidebarHidden: sidebarHidden,
            onRevealSidebar: onRevealSidebar
        ) {
            if let peer {
                NativePeerTabMarker(peer: peer)
            }
        } tabs: {
            ForEach(rows) { row in
                TabItemView(item: item(for: row), active: activeTab == .host(row.id)) {
                    client.selectCenterTab(.host(row.id))
                } trailing: {
                    switch row {
                    case .session(let session) where canCloseSessions:
                        if client.closingSessionIds.contains(session.id) {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 20, height: 20)
                                .help("Closing on \(peer?.name ?? "peer")…")
                        } else {
                            TabCloseButton(dirtyLookup: { false }) { onCloseSession(session.id) }
                        }
                    case .console(let console) where canCloseConsoles:
                        if let peer {
                            TabCloseButton(dirtyLookup: { false }) {
                                onCloseConsole(console.consoleId, peer.name)
                            }
                        }
                    default:
                        EmptyView()
                    }
                }
                .contextMenu {
                    let tab = NativePeerCenterTab.host(row.id)
                    if closable(tab) {
                        Button("Close") {
                            switch row {
                            case .session(let session): onCloseSession(session.id)
                            case .console(let console): onCloseConsole(console.consoleId, peer?.name ?? "")
                            }
                        }
                    }
                    batchCloseItems(around: tab, in: strip, closable: closable)
                    if case .session(let session) = row {
                        Divider()
                        Button("Rename…") { onRenameSession(session) }
                            .disabled(peer?.state.carriesSessions != true)
                        // Only the selected tab's transcript is here, and
                        // only once every older page has loaded.
                        let exportable = client.canExportTranscript(of: session.id)
                        Button("Copy Session as Markdown") { onCopySessionMarkdown(session) }
                            .disabled(!exportable)
                        Button("Save Session as Markdown…") { onSaveSessionMarkdown(session) }
                            .disabled(!exportable)
                        Divider()
                        Button("Archive Session…") { onArchiveSession(session) }
                            .disabled(client.hosts?.canArchiveSessions(serverId: selection.serverId) != true)
                    }
                }
                .id(NativePeerCenterTab.host(row.id))
                .peerTabReorder(.host(row.id), scope: dragScope, in: strip) { client.moveCenterTab($0, onto: $1) }
            }
            ForEach(client.localTabs, id: \.self) { tab in
                TabItemView(item: localItem(for: tab), active: activeTab == tab) {
                    client.selectCenterTab(tab)
                } trailing: {
                    TabCloseButton(dirtyLookup: { client.hasUnsavedEdits(tab) }) { client.closeLocalTab(tab) }
                }
                .contextMenu {
                    Button("Close") { client.closeLocalTab(tab) }
                    batchCloseItems(around: tab, in: strip, closable: closable)
                    if let path = Self.path(of: tab) {
                        Divider()
                        if let root = client.selectedWorktreeGroup?.host?.snapshot.worktree.path {
                            Button("Copy Path") { Self.copy(root.appendingPathComponent(path).path) }
                        }
                        Button("Copy Relative Path") { Self.copy(path) }
                    }
                    if case .commit(let sha) = tab {
                        Divider()
                        Button("Copy Commit SHA") { Self.copy(sha) }
                    }
                }
                .peerTabReorder(tab, scope: dragScope, in: strip) { client.moveCenterTab($0, onto: $1) }
                .id(tab)
            }
        } trailing: {
            // The local bar's pair: "+" is a terminal, the sparkle an agent.
            if let peer, let worktreeId = terminalWorktreeId {
                ToolbarIconButton(iconName: "plus", tooltip: "New terminal on \(peer.name)") {
                    client.consoles?.openTerminal(serverId: selection.serverId, worktreeId: worktreeId)
                }
                .padding(.leading, scale.space[2])
                .padding(.trailing, scale.space[0])
            }
            if let target = client.newSessionTarget(in: selection) {
                ToolbarIconButton(iconName: "sparkle", tooltip: "New session on \(target.peer.name)") {
                    client.beginNewSession(in: selection)
                }
                .padding(.trailing, runTarget == nil ? scale.space[2] : scale.space[0])
            }
            if let run = runTarget {
                HStack(spacing: scale.space[1]) {
                    runScriptMenu(run)
                    RunActivityPill(
                        input: RunActivityInput(records: runRecords(run), failures: runFailures(run)),
                        actions: runActivityActions(run)
                    )
                }
                .padding(.trailing, scale.space[2])
            }
        }
        .task(id: RunScriptsKey(selection: selection, served: runTarget != nil, runs: runTarget.map(runRecords) ?? [])) {
            guard let run = runTarget else {
                scriptListing = nil
                return
            }
            let asked = selection
            let scripts = await run.hosts.runScripts(in: run.worktree, serverId: asked.serverId)
            // The channel answers even after the task is cancelled, as a new
            // selection does: that late answer is dropped.
            guard !Task.isCancelled else { return }
            scriptListing = ScriptListing(selection: asked, scripts: scripts)
        }
    }

    /// The local menu's batch closes, over every tab in the strip; the host
    /// tabs this peer can't close are left out of each batch.
    @ViewBuilder
    private func batchCloseItems(
        around tab: NativePeerCenterTab, in strip: [NativePeerCenterTab], closable: @escaping (NativePeerCenterTab) -> Bool
    ) -> some View {
        let batch = { (kind: NativePeerCenterTab.BatchClose) in
            NativePeerCenterTab.closing(kind, around: tab, in: strip).filter(closable)
        }
        Button("Close Other Tabs") { onCloseTabs(batch(.others)) }
            .disabled(batch(.others).isEmpty)
        Button("Close All Tabs") { onCloseTabs(batch(.all)) }
            .disabled(batch(.all).isEmpty)
        Button("Close Tabs to the Left") { onCloseTabs(batch(.left)) }
            .disabled(batch(.left).isEmpty)
        Button("Close Tabs to the Right") { onCloseTabs(batch(.right)) }
            .disabled(batch(.right).isEmpty)
    }

    // MARK: - Runs

    private struct RunTarget {
        let hosts: NativePeerHosts
        let worktree: PeerHostWorktree
    }

    private struct RunScriptsKey: Equatable {
        let selection: NativePeerWorktreeSelection
        let served: Bool
        let runs: [RunRecord]
    }

    /// The selected worktree on a host that serves its Run tab.
    private var runTarget: RunTarget? {
        guard let hosts = client.hosts, hosts.servesRuns(serverId: selection.serverId),
              let worktree = client.selectedWorktreeGroup?.host
        else { return nil }
        return RunTarget(hosts: hosts, worktree: worktree)
    }

    private func runRecords(_ run: RunTarget) -> [RunRecord] {
        (run.hosts.runs[selection.serverId] ?? []).filter { $0.worktreeID == run.worktree.snapshot.worktree.id }
    }

    private func runFailures(_ run: RunTarget) -> [RunScriptFailure] {
        PeerRuns.failures(runs: run.hosts.runs[selection.serverId] ?? [],
                          worktreeID: run.worktree.snapshot.worktree.id, dismissed: client.dismissedRunFailureIDs)
    }

    private func runRows(_ run: RunTarget) -> [PeerRuns.Row] {
        PeerRuns.rows(scripts: runScripts, runs: run.hosts.runs[selection.serverId] ?? [],
                      worktreeID: run.worktree.snapshot.worktree.id)
    }

    /// The local ▶ menu over the host's scripts. Scripts are written on the
    /// host, so New and Edit are left to it.
    private func runScriptMenu(_ run: RunTarget) -> some View {
        ToolbarMenuButton(iconName: "play", help: "Run script (⌘R)") {
            let rows = runRows(run)
            ForEach(RunScriptScope.allCases, id: \.self) { scope in
                let scoped = rows.filter { $0.script.scope == scope }
                if !scoped.isEmpty {
                    Section(scope.sectionTitle) {
                        ForEach(scoped, id: \.script.key) { row in
                            let running = row.record?.status.isActive == true
                            Button {
                                perform(.start, on: row, run)
                            } label: {
                                if running {
                                    Label(row.script.name, systemImage: "circle.fill")
                                } else {
                                    Text(row.script.name)
                                }
                            }
                            if running {
                                Button("Restart \(row.script.name)") { perform(.restart, on: row, run) }
                            }
                        }
                    }
                }
            }
            if rows.isEmpty {
                Text(listing == nil ? "Reading scripts…"
                    : runScripts == nil ? "Couldn't read scripts from the host" : "No run scripts")
            }
            Divider()
            Button("Show Runs") { onShowRuns() }
        }
    }

    private func runActivityActions(_ run: RunTarget) -> RunActivityActions {
        let row = { (key: String) in runRows(run).first { $0.script.key == key } }
        return RunActivityActions(
            stop: { key in if let row = row(key) { perform(.stop, on: row, run) } },
            restart: { key in if let row = row(key) { perform(.restart, on: row, run) } },
            showOutput: { _ in onShowRuns() },
            showReport: { _ in onShowRuns() },
            dismissFailure: { id in client.dismissedRunFailureIDs.insert(id) }
        )
    }

    private func perform(_ command: PeerRuns.Command, on row: PeerRuns.Row, _ run: RunTarget) {
        let serverId = selection.serverId
        Task { @MainActor in
            if case .refused(let title, let message) = await run.hosts.perform(command, on: row, in: run.worktree, serverId: serverId) {
                run.hosts.showError(title, message)
            }
        }
    }

    /// The selected worktree's host id, when its host opens terminals.
    private var terminalWorktreeId: String? {
        guard client.consoles?.canOpen(serverId: selection.serverId) == true else { return nil }
        return client.selectedWorktreeGroup?.peerWorktreeId
    }

    /// Titled and drawn as the local tab of the same kind.
    private func localItem(for tab: NativePeerCenterTab) -> TabItem {
        switch tab {
        case .document(let document):
            TabItem(title: document.tabTitle, iconName: document.tabIconName)
        case .fileHistory(let path):
            TabItem(title: "\((path as NSString).lastPathComponent) History", iconName: "clock.arrow.circlepath")
        case .review(let sessionID):
            TabItem(title: client.reviewTabTitle(sessionID), iconName: "text.badge.checkmark")
        case .commit(let sha):
            TabItem(title: client.commitTabTitle(sha), iconName: "commit")
        case .host:
            TabItem(title: "", iconName: "")
        }
    }

    private static func path(of tab: NativePeerCenterTab) -> String? {
        switch tab {
        case .document(let document): document.path
        case .fileHistory(let path): path
        case .host, .review, .commit: nil
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func item(for row: NativePeerTabRow) -> TabItem {
        switch row {
        case .session(let session):
            let agent = session.agentId.isEmpty || session.agentId == "none"
                ? nil
                : agentLookup(session.agentId) ?? AgentBuiltins.entry(id: session.agentId)
            return TabItem(
                title: session.title,
                iconName: "sparkle",
                activityState: session.tabActivityState,
                agent: agent
            )
        case .console(let console):
            return TabItem(title: console.title, iconName: "terminal")
        }
    }
}

extension RemoteSessionSummary {
    /// The icon tint a local tab gives the same state. Idle is nil, as for a
    /// local agent session tab, so the active tab keeps its accent.
    var tabActivityState: ActivityState? {
        switch status {
        case "streaming": .busy
        case "awaitingPermission": .permissionRequest
        case "awaitingInput": .awaitingInput
        default: nil
        }
    }
}

/// The peer a worktree's tabs live on, ahead of its first tab.
private struct NativePeerTabMarker: View {
    let peer: NativePeerGroup
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        let tint = theme.color(peer.state.presenceColorToken)
        let summary = Self.summary(for: peer)
        HStack(spacing: 5) {
            PeerIconView(icon: peer.icon)
                .font(scale.captionFont)
                .foregroundColor(theme.color("fg-muted"))
            WidthCap(maxWidth: 120) {
                Text(peer.name)
                    .font(scale.meta.font(weight: .medium))
                    .foregroundColor(theme.color("fg-dim"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
        }
        .padding(.horizontal, scale.space[2])
        .frame(height: 22)
        .background(Capsule().fill(tint.opacity(0.12)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.25), lineWidth: 1))
        .padding(.horizontal, scale.space[2])
        .frame(height: 34)
        .overlay(alignment: .trailing) {
            Rectangle().fill(theme.color("line")).frame(width: 1, height: 16)
        }
        .help("On \(summary)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Peer \(summary)")
    }

    /// Name, state, then any running or waiting sessions on the peer.
    private static func summary(for peer: NativePeerGroup) -> String {
        let running = peer.sessions.count { $0.isActive && $0.status == "streaming" }
        return [
            peer.name,
            peer.state.label,
            running > 0 ? "\(running) running" : nil,
            peer.attentionCount > 0 ? "\(peer.attentionCount) waiting" : nil,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }
}

/// Sizes its child to its ideal width, but no wider than `maxWidth` or the
/// space offered. Unlike `.frame(maxWidth:)`, it never grows past the
/// child's ideal width when more space is offered.
private struct WidthCap: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(childProposal(proposal, child))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }

    private func childProposal(_ proposal: ProposedViewSize, _ child: LayoutSubview) -> ProposedViewSize {
        let ideal = child.sizeThatFits(.unspecified).width
        let width = min(ideal, maxWidth, proposal.width ?? .infinity)
        return ProposedViewSize(width: width, height: proposal.height)
    }
}

private extension View {
    /// Drags a peer tab by its identity within `scope`, its worktree, as a
    /// local tab drags; a drop onto another tab of the same worktree moves
    /// it there. A tab the host closed mid-drag is no longer in `strip`, so
    /// its drop moves nothing.
    func peerTabReorder(
        _ tab: NativePeerCenterTab, scope: String, in strip: [NativePeerCenterTab],
        move: @escaping (_ moved: NativePeerCenterTab, _ target: NativePeerCenterTab) -> Void
    ) -> some View {
        draggable(NativePeerCenterTab.dragPayload(tab, scope: scope))
            .dropDestination(for: String.self) { items, _ in
                guard let payload = items.first,
                      let moved = strip.first(where: { NativePeerCenterTab.dragPayload($0, scope: scope) == payload }),
                      moved != tab
                else { return false }
                move(moved, tab)
                return true
            }
    }
}

extension NativePeerCenterTab {
    /// What a tab drag carries: the tab's worktree and its identity, never its place.
    static func dragPayload(_ tab: Self, scope: String) -> String {
        "alas-peer-tab\u{1F}\(scope)\u{1F}\(String(describing: tab))"
    }
}
