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
    @Environment(\.designScale) private var scale

    private var peer: NativePeerGroup? {
        client.snapshot.groups.first { $0.serverId == selection.serverId }
    }

    private var rows: [NativePeerTabRow] {
        peer?.repos(ordering: .manual).lazy.flatMap(\.worktrees)
            .first { $0.id == selection.worktreeId }?.tabRows ?? []
    }

    var body: some View {
        let rows = rows
        let activeTab = client.activeCenterTab
        let canCloseSessions = client.canCloseSessionTabs(on: selection.serverId)
        let canCloseConsoles = client.consoles?.canTerminate(serverId: selection.serverId) == true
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
                    if case .session(let session) = row {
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
            }
            ForEach(client.localTabs, id: \.self) { tab in
                TabItemView(item: localItem(for: tab), active: activeTab == tab) {
                    client.selectCenterTab(tab)
                } trailing: {
                    TabCloseButton(dirtyLookup: { false }) { client.closeLocalTab(tab) }
                }
                .contextMenu {
                    if let path = Self.path(of: tab) {
                        Button("Copy Relative Path") { Self.copy(path) }
                        Divider()
                    }
                    Button("Close") { client.closeLocalTab(tab) }
                    Button("Close Others") {
                        for other in client.localTabs where other != tab { client.closeLocalTab(other) }
                    }
                }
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
                .padding(.trailing, scale.space[2])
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
        case .host:
            TabItem(title: "", iconName: "")
        }
    }

    private static func path(of tab: NativePeerCenterTab) -> String? {
        switch tab {
        case .document(let document): document.path
        case .fileHistory(let path): path
        case .host, .review: nil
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
