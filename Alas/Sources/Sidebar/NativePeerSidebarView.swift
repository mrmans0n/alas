import SwiftUI

struct NativePeerSessionRowPresentation {
    let detail: String

    init(row: RemoteSessionSummary) {
        let status = switch row.status {
        case "awaitingPermission": "Needs permission"
        case "awaitingInput": "Needs input"
        case "streaming": "Streaming"
        case "idle": "Idle"
        default: row.status
        }
        detail = [row.agentId, row.worktree?.worktreeName, status]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

/// User-controlled collapse state, retained outside the lazy rows.
@MainActor
@Observable
final class NativePeerSidebarModel {
    var collapsedRepoIDs: Set<String> = []
    /// The peer worktree whose rename sheet is open. Held here, not on a
    /// lazy row, so the sheet survives its row scrolling away.
    var renamingBranch: NativePeerBranchRename?
    /// Told how much content a collapse is about to remove. Set by the visible
    /// list's scroll view.
    @ObservationIgnored var willShrinkContent: ((CGFloat) -> Void)?

    func toggleRepo(_ key: String, worktrees: [NativePeerWorktreeGroup]) {
        guard !collapsedRepoIDs.contains(key) else {
            collapsedRepoIDs.remove(key)
            return
        }
        willShrinkContent?(worktrees.reduce(0) {
            $0 + ($1.updatedAt > 0 || $1.status != nil ? 43 : 41) // design-literal: comfortable row height estimate
        })
        collapsedRepoIDs.insert(key)
    }
}

struct NativePeerBranchRename: Identifiable {
    let worktree: PeerHostWorktree
    let serverId: String
    let peerName: String
    var id: String { "\(serverId)\u{1F}\(worktree.snapshot.worktree.id)" }
}

/// One paired Mac's page in the sidebar pager: its repos at the root, each
/// with its worktrees, in the grammar the local tree uses. The page's header
/// names the Mac, so no row here does.
struct NativePeerSidebarView: View {
    @Bindable var client: NativePeerSessions
    @Bindable var model: NativePeerSidebarModel
    let serverId: String
    /// The sidebar's worktree filter.
    var filter: String = ""
    /// The filter's keyboard highlight.
    var highlightedWorktreeId: String?
    /// Resolves a repo tile for a peer's project name. Peers do not send icon
    /// metadata, so the caller can match a local project of the same name.
    var icon: (String) -> ProjectIcon = { _ in .default() }
    /// Opens this Mac's sheet in Settings › Remote.
    var onEdit: () -> Void = {}
    /// The local sidebar's worktree ordering, applied to every peer's worktrees.
    var worktreeOrdering: AppConfig.WorktreeSortMode = .lastUpdateDesc
    /// Offers "Delete Worktree, Keep Branch…" under the local rule
    /// (`config.worktrees.deleteBranchOnRemove` on this Mac).
    var showKeepBranchOption: Bool = false
    /// Closes a folder's session or console row, through the tab bar's confirming close.
    var onCloseSession: (String) -> Void = { _ in }
    var onCloseConsole: (_ consoleId: String, _ peerName: String) -> Void = { _, _ in }
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    /// The worktree ids the filter leaves, in display order, for its
    /// keyboard navigation.
    static func filteredWorktreeIds(
        _ client: NativePeerSessions, serverId: String, filter: String, ordering: AppConfig.WorktreeSortMode
    ) -> [String] {
        guard let group = client.snapshot.groups.first(where: { $0.serverId == serverId }),
              group.state.carriesSessions else { return [] }
        return NativePeerRepoGroup.filtered(group.repos(ordering: ordering), query: filter).flatMap(\.worktrees).map(\.id)
    }

    /// Every header and row is its own element, so a lazy stack around the
    /// page mounts only the rows on screen.
    var body: some View {
        if let group = client.snapshot.groups.first(where: { $0.serverId == serverId }) {
            if group.state.carriesSessions {
                let filtering = WorktreeSidebarFilter.isActive(filter)
                let repos = NativePeerRepoGroup.filtered(group.repos(ordering: worktreeOrdering), query: filter)
                if repos.isEmpty {
                    NativePeerSpaceMessage(
                        title: filtering ? "No matching worktrees" : "No projects yet",
                        detail: filtering ? nil : "Projects added on \(group.name) show here."
                    )
                }
                ForEach(repos) { repo in
                    repoGroup(repo, peer: group, filtering: filtering)
                }
            } else {
                NativePeerSpaceUnavailable(group: group, onEdit: onEdit)
            }
        }
    }

    @ViewBuilder
    private func repoGroup(_ repo: NativePeerRepoGroup, peer: NativePeerGroup, filtering: Bool) -> some View {
        let key = "\(peer.id)\u{1F}\(repo.id)"
        // A filter shows its matches even inside a collapsed repo.
        let collapsed = !filtering && model.collapsedRepoIDs.contains(key)
        // A folder has no branches to tell apart, so it lists its sessions and consoles, as a local folder does.
        let folder = repo.folder
        NativePeerRepoHeaderRow(
            repo: repo,
            icon: repo.name == NativePeerRepoGroup.unassignedName ? nil : icon(repo.name),
            collapsed: collapsed,
            peerName: peer.name,
            count: folder?.tabRows.count ?? repo.worktrees.count,
            newHelp: folder == nil ? "New worktree in \(repo.name) on \(peer.name)" : "New session in \(repo.name) on \(peer.name)",
            onNewSession: peer.state.carriesSessions && repo.projectId != nil
                ? {
                    if let folder {
                        newFolderSession(NativePeerWorktreeSelection(serverId: peer.serverId, worktreeId: folder.id))
                    } else {
                        // As the local project "+": a new worktree, here with its session.
                        client.beginNewSession(peer: peer, repo: repo, preferredMode: .new)
                    }
                }
                : nil,
            onToggle: { model.toggleRepo(key, worktrees: repo.worktrees) }
        )
        .equatable()
        .contextMenu {
            if let folder { folderMenu(folder, peer: peer) }
            repoMenu(repo, peer: peer)
        }
        if !collapsed, let folder {
            folderRows(folder, peer: peer)
        } else if !collapsed {
            ForEach(Array(repo.worktrees.enumerated()), id: \.element.id) { index, worktree in
                let selection = NativePeerWorktreeSelection(serverId: peer.serverId, worktreeId: worktree.id)
                let isSelected = client.selectedWorktree == selection
                NativePeerWorktreeRow(
                    worktree: worktree,
                    peerName: peer.name,
                    isSelected: isSelected,
                    isHighlighted: worktree.id == highlightedWorktreeId,
                    selectedTab: isSelected ? client.selectedTab : nil,
                    onSelect: { client.selectWorktree(selection) },
                    onSelectTab: { client.selectTab($0, in: selection) },
                    upstream: upstreamActions(worktree, serverId: peer.serverId),
                    shepherd: client.shepherdNote(for: worktree, serverId: peer.serverId)
                )
                .equatable()
                .contextMenu { worktreeMenu(worktree, peer: peer) }
                .id(worktree.id)
                .padding(.top, index == 0 ? 0 : 1)
                .padding(.leading, RepoGroupView.worktreeIndent)
                .padding(.trailing, scale.space[1])
            }
            if !filtering, let hosts = client.hosts, let projectId = repo.projectId {
                let archived = (hosts.archivedWorktrees[peer.serverId] ?? []).filter {
                    // A Machine checkout's archived rows sit with its local project, like its live ones.
                    ($0.project.linkedProjectId ?? $0.project.id) == projectId
                }
                ForEach(archived, id: \.snapshot.worktree.id) { worktree in
                    NativePeerArchivedWorktreeRow(worktree: worktree)
                        .contextMenu { archivedWorktreeMenu(worktree, hosts: hosts, peer: peer) }
                        .padding(.top, 1) // design-literal: 1pt gap between sibling rows, as in the local list
                        .padding(.leading, RepoGroupView.worktreeIndent)
                        .padding(.trailing, scale.space[1])
                }
            }
        }
    }

    /// A folder's sessions and consoles in the host's tab order, each opening its tab; a New session row when it has none.
    @ViewBuilder
    private func folderRows(_ folder: NativePeerWorktreeGroup, peer: NativePeerGroup) -> some View {
        let selection = NativePeerWorktreeSelection(serverId: peer.serverId, worktreeId: folder.id)
        let isSelected = client.selectedWorktree == selection
        let rows = folder.tabRows
        Group {
            if rows.isEmpty {
                FolderNewSessionRowView(isSelected: isSelected) { newFolderSession(selection) }
                    .id(folder.id)
            } else {
                let canCloseSessions = client.canCloseSessionTabs(on: peer.serverId)
                let canCloseConsoles = client.consoles?.canTerminate(serverId: peer.serverId) == true
                ForEach(rows) { row in
                    NativePeerFolderTabRow(
                        row: row,
                        isSelected: isSelected && client.selectedTab == row.id,
                        onSelect: { client.selectTab(row.id, in: selection) },
                        onClose: {
                            switch row {
                            case .session(let session) where canCloseSessions: { onCloseSession(session.id) }
                            case .console(let console) where canCloseConsoles: { onCloseConsole(console.consoleId, peer.name) }
                            default: nil
                            }
                        }()
                    )
                    .padding(.top, 1) // design-literal: 1pt gap between sibling rows, as in the local list
                    // The first row is the folder's scroll target for the filter's highlight; ids stay unique.
                    .id(row.id == rows.first?.id ? folder.id : "\(folder.id)#\(row.id)")
                }
            }
        }
        .padding(.leading, RepoGroupView.worktreeIndent)
        .padding(.trailing, scale.space[1])
    }

    /// Selects the folder, then offers a session in it, as a local folder's New session does:
    /// cancelling leaves the folder selected, its files still reachable.
    private func newFolderSession(_ selection: NativePeerWorktreeSelection) {
        client.selectWorktree(selection)
        client.beginNewSession(in: selection)
    }

    /// The folder has no row of its own, so its actions live in the header's menu, as locally.
    @ViewBuilder
    private func folderMenu(_ folder: NativePeerWorktreeGroup, peer: NativePeerGroup) -> some View {
        let selection = NativePeerWorktreeSelection(serverId: peer.serverId, worktreeId: folder.id)
        Button("New Session…") { newFolderSession(selection) }
            .disabled(client.newSessionTarget(in: selection) == nil)
        if let consoles = client.consoles, consoles.canOpen(serverId: peer.serverId), let worktreeId = folder.peerWorktreeId {
            Button("New Terminal") { consoles.openTerminal(serverId: peer.serverId, worktreeId: worktreeId) }
        }
        if let summary = folder.worktree {
            Button("Copy Path") { Clipboard.copyPath(summary.path) }
        }
        if let error = folder.operationError {
            Button("Copy Error") { Clipboard.copy(error) }
        }
        Divider()
    }

    /// The project's gg mode, as Settings sets a local one's.
    @ViewBuilder
    private func repoMenu(_ repo: NativePeerRepoGroup, peer: NativePeerGroup) -> some View {
        if let hosts = client.hosts, let projectId = repo.projectId,
           let mode = hosts.ggMode(projectId: projectId, serverId: peer.serverId) {
            Picker(WorktreeRowView.ggModeMenuTitle, selection: Binding(
                get: { mode },
                set: { hosts.setGGMode($0, projectId: projectId, serverId: peer.serverId) }
            )) {
                Text("Off").tag(GGProjectMode.off)
                Text("Auto").tag(GGProjectMode.auto)
                Text("On").tag(GGProjectMode.on)
            }
        }
    }

    @ViewBuilder
    private func archivedWorktreeMenu(_ worktree: PeerHostWorktree, hosts: NativePeerHosts, peer: NativePeerGroup) -> some View {
        let checkout = worktree.snapshot.worktree
        Button("Copy Path") { Clipboard.copyPath(checkout.path.path) }
        if !checkout.branch.isEmpty {
            Button("Copy Branch Name") { Clipboard.copy(checkout.branch) }
        }
        if hosts.canUnarchive(serverId: peer.serverId) {
            Divider()
            Button("Unarchive") { hosts.unarchive(worktree, serverId: peer.serverId) }
        }
    }

    /// Reading and pulling a main worktree's upstream, on a host that serves both.
    private func upstreamActions(_ worktree: NativePeerWorktreeGroup, serverId: String) -> NativePeerUpstreamActions? {
        guard worktree.isMain, let hosts = client.hosts, let host = worktree.host,
              hosts.servesUpstream(serverId: serverId)
        else { return nil }
        return NativePeerUpstreamActions(
            read: { await hosts.upstreamStatus(of: host, serverId: serverId) },
            pull: { await hosts.mutate(.pull, in: host, serverId: serverId) }
        )
    }

    /// "New Terminal" for a host that opens shells, then the local row's
    private func ggModeButton(
        _ item: WorktreeRowView.GGModeMenuItem, of worktree: PeerHostWorktree, hosts: NativePeerHosts, serverId: String
    ) -> some View {
        Button {
            guard !item.isSelected else { return }
            hosts.setGGMode(item.mode, of: worktree, serverId: serverId)
        } label: {
            if item.isSelected {
                Label(item.title, systemImage: "checkmark")
            } else {
                Text(item.title)
            }
        }
    }

    /// Archive and Delete items, for a host that serves them.
    @ViewBuilder
    private func worktreeMenu(_ worktree: NativePeerWorktreeGroup, peer: NativePeerGroup) -> some View {
        let controls = worktree.host.flatMap { client.hosts?.controls(for: $0, serverId: peer.serverId) } ?? .hidden
        // First, as on a local row whose creation failed.
        if let host = worktree.host, let hosts = client.hosts, hosts.canRetryCreate(host, serverId: peer.serverId) {
            Button("Retry Create") { hosts.retryCreate(host, serverId: peer.serverId) }
        }
        // First, as on a local row whose create, launch or delete failed.
        if let error = worktree.operationError {
            Button("Copy Error") { Clipboard.copy(error) }
            Divider()
        }
        if let consoles = client.consoles, consoles.canOpen(serverId: peer.serverId) {
            let worktreeId = worktree.peerWorktreeId
            Button("New Terminal") {
                if let worktreeId { consoles.openTerminal(serverId: peer.serverId, worktreeId: worktreeId) }
            }
            .disabled(worktreeId == nil)
            // Everything below needs the summary, which a host record implies.
            if worktree.worktree != nil { Divider() }
        }
        // Paths on the host Mac, copied as their real paths.
        if let summary = worktree.worktree {
            Button("Copy Path") { Clipboard.copyPath(summary.path) }
            // Folder-project rows have no branch.
            if !summary.branch.isEmpty {
                Button("Copy Branch Name") { Clipboard.copy(summary.branch) }
            }
        }
        if let host = worktree.host, let hosts = client.hosts, hosts.canRenameBranch(host, serverId: peer.serverId) {
            Button("Rename Branch…") {
                model.renamingBranch = NativePeerBranchRename(worktree: host, serverId: peer.serverId, peerName: peer.name)
            }
        }
        // As a local row's Stacked Diffs Mode menu.
        if let host = worktree.host, let hosts = client.hosts, let mode = hosts.ggMode(of: host, serverId: peer.serverId) {
            Divider()
            Menu(WorktreeRowView.ggModeMenuTitle) {
                // Static buttons, as the local menu's: a ForEach in a context-menu submenu renders empty.
                let items = WorktreeRowView.ggModeMenuItems(selectedMode: mode)
                ggModeButton(items[0], of: host, hosts: hosts, serverId: peer.serverId)
                ggModeButton(items[1], of: host, hosts: hosts, serverId: peer.serverId)
                ggModeButton(items[2], of: host, hosts: hosts, serverId: peer.serverId)
            }
        }
        if let host = worktree.host, let hosts = client.hosts {
            if controls != .hidden {
                Divider()
                let disabled = controls != .available
                let delete = { (keepBranch: Bool) in
                    hosts.delete(
                        host, keepBranch: keepBranch,
                        deleteBranchIfMerged: AppState.resolveDeleteBranchIfMerged(
                            globalDeleteOnRemove: showKeepBranchOption, keepBranch: keepBranch
                        ),
                        serverId: peer.serverId, peerName: peer.name
                    )
                }
                Button("Archive") { hosts.archive(host, serverId: peer.serverId, peerName: peer.name) }
                    .disabled(disabled)
                Button("Delete Worktree…", role: .destructive) { delete(false) }
                    .disabled(disabled)
                if showKeepBranchOption {
                    Button("Delete Worktree, Keep Branch…", role: .destructive) { delete(true) }
                        .disabled(disabled)
                }
                if case .disabled(let reason) = controls {
                    Text(reason)
                }
            } else if let name = host.workspaceCheckoutName {
                Divider()
                Text("Managed by Workspace checkout \(name)")
            }
        }
    }
}

/// Pinned above a peer's page: which Mac this is, whether it is reachable,
/// and how much of its work waits on you. Reads only `NativePeerPage`, so
/// streamed session updates do not redraw it.
struct NativePeerSpaceHeader: View {
    static let height: CGFloat = 44 // design-literal: tile plus two text lines and padding

    let peer: NativePeerPage
    /// Nil while the peer is offline: its inventory is not known.
    let worktreeCount: Int?
    let onEdit: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: scale.space[2]) {
            PeerIconTile(icon: peer.icon, presenceToken: peer.state.presenceColorToken, side: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(peer.name)
                    .font(scale.titleFont)
                    .foregroundColor(theme.color("fg"))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(subtitle)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if peer.attentionCount > 0 {
                NativePeerAttentionCount(count: peer.attentionCount)
            }
        }
        .padding(.horizontal, scale.space[3])
        .frame(height: Self.height)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.color("line")).frame(height: 1)
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Edit…", action: onEdit)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(peer.name)
        .accessibilityValue(peer.accessibilityValue)
    }

    private var subtitle: String {
        guard peer.state.carriesSessions, let worktreeCount else { return peer.state.label }
        return "\(peer.state.label) · \(worktreeCount) \(worktreeCount == 1 ? "worktree" : "worktrees")"
    }
}

/// A peer page whose Mac is not reachable: its worktrees are unknown until
/// it is, so the page explains why instead of listing nothing.
private struct NativePeerSpaceUnavailable: View {
    let group: NativePeerGroup
    let onEdit: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        VStack(spacing: scale.space[2]) {
            PeerIconView(icon: group.icon, size: 30)
                .foregroundColor(theme.color("fg-faint"))
            Text(group.state.label)
                .font(scale.emphasisFont)
                .foregroundColor(theme.color("fg"))
            Text(group.state.unavailableDetail(peerName: group.name))
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-dim"))
                .multilineTextAlignment(.center)
            Button("Edit \(group.name)…", action: onEdit)
                .controlSize(.small)
                .padding(.top, scale.space[1])
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, scale.space[4])
        .padding(.top, scale.space[5])
    }
}

/// A one- or two-line note where a peer page has no rows to show.
private struct NativePeerSpaceMessage: View {
    let title: String
    let detail: String?
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        VStack(spacing: scale.space[1]) {
            Text(title)
                .font(scale.emphasisFont)
                .foregroundColor(theme.color("fg-dim"))
            if let detail {
                Text(detail)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-faint"))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, scale.space[4])
        .padding(.top, scale.space[5])
    }
}

/// A peer's repo. The same header `RepoGroupView` draws, minus the actions a
/// remote project cannot take here.
private struct NativePeerRepoHeaderRow: View, Equatable {
    /// `onNewSession` follows from the repo's id: this row only draws for an
    /// online peer, and only the "Other sessions" bucket has no action.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.repo.id == rhs.repo.id && lhs.repo.name == rhs.repo.name
            && lhs.repo.worktrees.count == rhs.repo.worktrees.count
            && lhs.repo.attentionCount == rhs.repo.attentionCount
            // The collapsed rollup dot reads it.
            && lhs.repo.runningCount == rhs.repo.runningCount
            && lhs.icon == rhs.icon && lhs.collapsed == rhs.collapsed && lhs.peerName == rhs.peerName
            && lhs.count == rhs.count && lhs.newHelp == rhs.newHelp
    }

    let repo: NativePeerRepoGroup
    let icon: ProjectIcon?
    let collapsed: Bool
    let peerName: String
    /// Its worktrees, or a folder's sessions and consoles.
    let count: Int
    let newHelp: String
    /// Nil hides the "+": the "Other sessions" bucket and offline peers.
    let onNewSession: (() -> Void)?
    let onToggle: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var hovering = false

    var body: some View {
        HStack(spacing: scale.space[2]) {
            HStack(spacing: scale.space[2]) {
                Icon(name: collapsed ? "chev-right" : "chev-down", size: 10, color: theme.color("fg-faint"))
                    .frame(width: 12, height: 14)
                if let icon {
                    ProjectIconView(icon: icon, fallbackName: repo.name, size: .repoHeader)
                } else {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(scale.glyph.font(weight: .medium))
                        .foregroundColor(theme.color("fg-muted"))
                        .frame(width: 19, height: 19) // design-literal: icon tile
                        .background(theme.color("bg-4"), in: RoundedRectangle(cornerRadius: scale.radius.small))
                        .accessibilityHidden(true)
                }
                Text(repo.name)
                    .font(scale.titleFont)
                    .foregroundColor(theme.color("fg"))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(repo.name), \(repo.worktrees.count) worktrees")
            .accessibilityAddTraits(.isButton)
            HStack(spacing: 6) {
                if collapsed {
                    NativePeerRepoRollupDot(repo: repo)
                }
                if let onNewSession {
                    SidebarHeaderCountPlusButton(
                        count: count,
                        rowHovering: hovering,
                        help: newHelp,
                        action: onNewSession
                    )
                } else {
                    Text("\(count)")
                        .font(scale.captionFont)
                        .foregroundColor(theme.color("fg-faint"))
                        .monospacedDigit()
                }
            }
            .padding(.trailing, scale.space[1])
        }
        .padding(.horizontal, scale.space[1])
        .padding(.vertical, scale.space[2])
        .padding(.top, 1) // design-literal: 1pt gap above a repo header, as in the local list
        .contentShape(Rectangle())
        .sidebarHover { hovering = $0 }
    }
}

/// A peer worktree, drawn as `WorktreeRowView` draws a local one: glyph,
/// branch, then agent and console tiles on line 1; status, commits, diff and
/// age on line 2.
/// How a main worktree row reads its branch against its upstream on the
/// host, and pulls it. A read answers nil for no answer, `.some(nil)` for no upstream.
struct NativePeerUpstreamActions {
    let read: @MainActor () async -> WorktreeUpstreamStatus??
    /// The pull's error message; nil once done.
    let pull: @MainActor () async -> String?
}

private struct NativePeerWorktreeRow: View, Equatable {
    /// The closures only name the worktree, which `worktree` already identifies.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.worktree == rhs.worktree && lhs.peerName == rhs.peerName && lhs.isSelected == rhs.isSelected
            && lhs.isHighlighted == rhs.isHighlighted && lhs.selectedTab == rhs.selectedTab
            && (lhs.upstream == nil) == (rhs.upstream == nil) && lhs.shepherd == rhs.shepherd
    }

    /// The host re-reads its remote-tracking ref, never fetching, so this is cheap.
    static let upstreamRefreshInterval: Duration = .seconds(30)

    let worktree: NativePeerWorktreeGroup
    let peerName: String
    let isSelected: Bool
    /// The sidebar filter's keyboard highlight, drawn as a hover is.
    var isHighlighted = false
    /// The worktree's selected tab; nil unless `isSelected`.
    let selectedTab: NativePeerTab?
    let onSelect: () -> Void
    let onSelectTab: (NativePeerTab) -> Void
    /// Nil but for a main worktree on a host that serves its upstream.
    var upstream: NativePeerUpstreamActions? = nil
    /// The host's shepherd for this worktree's request or stack, as a local row's note.
    var shepherd: WorktreeRowPresentation.ShepherdNote? = nil
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var hovering = false
    /// The host's last answer; kept through a read that got none.
    @State private var upstreamStatus: WorktreeUpstreamStatus?
    @State private var pullInFlight = false
    /// The last pull's error, shown on the chip until the next try.
    @State private var pullError: String?

    /// Width of the slot that holds the branch icon; the second line starts
    /// where the name does, as in the local row.
    private static let glyphSlotWidth: CGFloat = 12
    private var textInset: CGFloat { Self.glyphSlotWidth + scale.space[2] }

    var body: some View {
        // An agent or a host operation speaks first; the working tree's own
        // state fills in when they are quiet, as on a local row.
        let loud = worktree.status
        let dirty = worktree.dirtyState
        let status = loud ?? WorktreeRowView.statusPresentation(harnessState: nil, worktreeStatus: dirty)
        let leads = loud != nil || WorktreeRowPresentation.isStatusLoud(harnessState: nil, worktreeStatus: dirty)
        VStack(alignment: .leading, spacing: scale.space[0]) {
            HStack(spacing: scale.space[2]) {
                leadingGlyph(leads ? status : nil)
                    .frame(width: Self.glyphSlotWidth)
                branchName
                    .font(isSelected ? scale.emphasisFont : scale.bodyFont)
                    // The full name, for when part of it is cut.
                    .help(worktree.title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if worktree.isDetached {
                    DetachedTag()
                }
                // A pull action is waiting, so this stays through every state.
                ForEach(WorktreeRowPresentation.upstreamItemsAtRest(upstreamItems), id: \.text) { upstreamView($0) }
                // A pull stopped on a conflict leaves the checkout mid-rebase,
                // without an upstream to count against: the error stays here.
                if upstreamStatus == nil, let pullError { pullFailedNote(pullError) }
                agentBadges
            }
            .frame(minHeight: HarnessSessionBadge.diameter)
            secondLine(status: status, leads: leads, dirty: dirty)
        }
        // ponytail: polled per row, as hosts push no upstream events.
        .task(id: upstream != nil) {
            guard upstream != nil else {
                upstreamStatus = nil
                return
            }
            while !Task.isCancelled {
                await readUpstream()
                try? await Task.sleep(for: Self.upstreamRefreshInterval)
            }
        }
        .padding(.horizontal, scale.space[2])
        .padding(.vertical, scale.space[1])
        .frame(maxWidth: .infinity, minHeight: scale.sidebarRowMinHeight, alignment: .leading)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(theme.color("accent-soft"))
            } else if hovering || isHighlighted {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(theme.sidebarHoverFill)
            }
        }
        .contentShape(Rectangle())
        .opacity(worktree.isPending ? 0.55 : 1)
        .sidebarHover { hovering = $0 }
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
    }

    /// `WorktreeRowView.branchName`: a dim shared prefix when the whole name
    /// fits, otherwise the leaf alone, cut in the middle.
    private var branchName: some View {
        let parts = WorktreeRowPresentation.nameParts(worktree.title)
        let leaf = Text(parts.leaf).foregroundColor(theme.color("fg"))
        return ViewThatFits(in: .horizontal) {
            if !parts.prefix.isEmpty {
                (Text(parts.prefix).foregroundColor(theme.color("fg-faint")) + leaf)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            leaf
                .lineLimit(isSelected ? 2 : 1)
                .truncationMode(.middle)
        }
    }

    /// `WorktreeRowView.leadingGlyph`: main keeps its home icon with the dot
    /// as a badge; elsewhere the dot replaces the branch icon.
    @ViewBuilder
    private func leadingGlyph(_ dotStatus: WorktreeRowView.StatusPresentation?) -> some View {
        if worktree.isMain {
            Icon(name: "home", size: Self.glyphSlotWidth, color: theme.color("fg-dim"))
                .overlay(alignment: .bottomTrailing) {
                    if let dotStatus {
                        StatusDot(color: theme.color(dotStatus.colorToken), pulses: dotStatus.pulses)
                            .offset(x: scale.space[0], y: scale.space[0])
                    }
                }
        } else if let dotStatus {
            StatusDot(color: theme.color(dotStatus.colorToken), pulses: dotStatus.pulses)
        } else {
            Icon(name: "branch", size: Self.glyphSlotWidth, color: theme.color("fg-dim"))
        }
    }

    @ViewBuilder
    private func secondLine(
        status: WorktreeRowView.StatusPresentation?, leads: Bool, dirty: WorktreeDirtyState
    ) -> some View {
        if status != nil {
            // Everything a row knows stays on screen: narrow sidebars drop the
            // time before the status word is cut short.
            ViewThatFits(in: .horizontal) {
                secondLineContents(status: status, leads: leads, dirty: dirty, showsTime: true)
                secondLineContents(status: status, leads: leads, dirty: dirty, showsTime: false)
            }
            .font(scale.metaFont)
            .foregroundColor(theme.color("fg-dim"))
            .padding(.leading, textInset)
        } else {
            secondLineContents(status: nil, leads: false, dirty: dirty, showsTime: true)
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-dim"))
                .padding(.leading, textInset)
        }
    }

    private func statusNote(_ status: WorktreeRowView.StatusPresentation, leads: Bool) -> some View {
        // A host's failure carries git's message, which can be long.
        Text(status.note)
            .fontWeight(leads ? .semibold : nil)
            .foregroundColor(theme.color(status.colorToken))
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(1)
            .help(status.note)
    }

    private func secondLineContents(
        status: WorktreeRowView.StatusPresentation?,
        leads: Bool,
        dirty: WorktreeDirtyState,
        showsTime: Bool
    ) -> some View {
        HStack(spacing: scale.space[2]) {
            if let status, leads {
                statusNote(status, leads: true)
            }
            if let shepherd, shepherd.isLoud {
                shepherdNoteView(shepherd)
            }
            if let name = worktree.host?.workspaceCheckoutName {
                workspaceCheckoutChip(name)
            }
            if let shepherd, !shepherd.isLoud {
                shepherdNoteView(shepherd)
            }
            // Nothing else to report, so the chat's or console's own title
            // fills the slot a leading status, shepherd or checkout would take.
            if !(leads && status != nil), shepherd == nil, worktree.host?.workspaceCheckoutName == nil {
                if worktree.sessions.count == 1, let session = worktree.sessions.first {
                    Text(session.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if worktree.sessions.isEmpty, worktree.consoles.count == 1 {
                    Text(worktree.consoles[0].title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if let status {
                if !leads { statusNote(status, leads: false) }
            } else if let summary = worktree.worktree, summary.commitCount > 0,
                      WorktreeRowView.showsCommitCount(harnessState: nil, worktreeStatus: dirty, isMain: worktree.isMain) {
                commitCount(summary.commitCount, comparisonRef: summary.comparisonRef)
            }
            let restItems = WorktreeRowPresentation.upstreamItemsAtRest(upstreamItems)
            ForEach(upstreamItems.filter { !restItems.contains($0) }, id: \.text) { upstreamView($0) }
            if let summary = worktree.worktree, summary.metricsAvailable,
               summary.addedLines > 0 || summary.deletedLines > 0 {
                HStack(spacing: scale.space[1]) {
                    if summary.addedLines > 0 {
                        Text("+" + WorktreeRowPresentation.compactCount(summary.addedLines)).foregroundColor(theme.color("add"))
                    }
                    if summary.deletedLines > 0 {
                        Text("−" + WorktreeRowPresentation.compactCount(summary.deletedLines)).foregroundColor(theme.color("del"))
                    }
                }
                .monospacedDigit()
                .fixedSize()
                // Large counts are shortened, so the exact figures live here.
                .help("\(summary.addedLines) lines added, \(summary.deletedLines) lines deleted")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(summary.addedLines) lines added, \(summary.deletedLines) lines deleted")
            }
            Spacer(minLength: 0)
            if showsTime, let lastActivity = worktree.lastActivity {
                let date = Date(timeIntervalSince1970: lastActivity)
                // Keeps aging on its own: a row only re-renders when its data changes.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(WorktreeRowPresentation.compactAge(since: date, now: context.date))
                        .monospacedDigit()
                        .foregroundColor(theme.color("fg-faint"))
                        .fixedSize()
                        .help(Self.relativeDateFormatter.localizedString(for: date, relativeTo: context.date))
                }
            }
        }
    }

    private var upstreamItems: [WorktreeUpstreamStatus.SubtitleItem] {
        WorktreeRowView.upstreamStatusItems(upstreamStatus, isMain: worktree.isMain)
    }

    private func readUpstream() async {
        guard let read = await upstream?.read() else { return }
        upstreamStatus = read
    }

    private func pullFailedNote(_ error: String) -> some View {
        Text("Pull failed")
            .font(scale.metaFont)
            .foregroundColor(theme.color("del"))
            .fixedSize()
            .help("Pull failed: \(error)")
            .accessibilityLabel("Pull failed: \(error)")
    }

    /// `WorktreeRowView.shepherdNoteView`: opens the session shepherding the request.
    private func shepherdNoteView(_ note: WorktreeRowPresentation.ShepherdNote) -> some View {
        let lead = theme.color(note.isLoud ? "caution" : "accent")
        return Button { onSelectTab(.session(note.sessionID)) } label: {
            HStack(spacing: 3) {
                Icon(name: "arrow.triangle.pull", size: 9, color: lead)
                    .accessibilityHidden(true)
                Text(note.number)
                    .monospacedDigit()
                    .foregroundColor(lead)
                if let text = note.note {
                    Text(text)
                        .foregroundColor(note.isLoud ? lead : theme.color("fg-faint"))
                }
            }
            .fontWeight(note.isLoud ? .semibold : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .fixedSize()
        .help(note.tooltip)
        .accessibilityLabel(WorktreeRowView.shepherdAccessibilityText(note))
        .accessibilityHint("Opens the shepherd's session")
    }

    /// `WorktreeRowView.workspaceCheckoutButton`, as a label: the Workspace
    /// lives on the host, which this Mac can't open.
    private func workspaceCheckoutChip(_ name: String) -> some View {
        HStack(spacing: 4) {
            Icon(name: "square.grid.2x2", size: 9, color: theme.color("accent"))
                .accessibilityHidden(true)
            Text(name)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundColor(theme.color("accent"))
        .help("Managed by Workspace checkout \(name) on \(peerName)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Workspace checkout \(name)")
    }

    /// `WorktreeRowView.upstreamView`: behind is a pull button, ahead a label.
    @ViewBuilder
    private func upstreamView(_ item: WorktreeUpstreamStatus.SubtitleItem) -> some View {
        let behind = item.text.hasPrefix("↓")
        let label = Text(item.text)
            .font(scale.metaFont)
            .monospacedDigit()
            .foregroundColor(theme.color(behind ? (pullError == nil ? "caution" : "del") : "accent"))
        if behind, let upstream, let status = upstreamStatus {
            Button {
                guard !pullInFlight else { return }
                pullInFlight = true
                pullError = nil
                Task { @MainActor in
                    pullError = await upstream.pull()
                    await readUpstream()
                    pullInFlight = false
                }
            } label: {
                HStack(spacing: 3) {
                    if pullInFlight {
                        Spinner(lineWidth: 1.2, duration: 0.7)
                            .frame(width: 9, height: 9)
                            .accessibilityHidden(true)
                    }
                    label
                }
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .disabled(pullInFlight)
            .help(pullInFlight
                ? "Pulling from \(status.upstreamRef)…"
                : pullError.map { "Pull failed: \($0)" }
                    ?? "Pull \(status.behind) commit\(status.behind == 1 ? "" : "s") from \(status.upstreamRef) (rebase)")
            .accessibilityLabel(item.accessibilityLabel)
        } else {
            label
                .help(item.accessibilityLabel)
                .accessibilityLabel(item.accessibilityLabel)
        }
    }

    private func commitCount(_ count: Int, comparisonRef: String?) -> some View {
        let label = "\(count) commit\(count == 1 ? "" : "s")"
        let full = comparisonRef.map { "\(label) beyond \($0)" } ?? label
        return HStack(spacing: scale.space[1]) {
            Icon(name: "commit", size: 10, color: theme.color("fg-dim"))
                .accessibilityHidden(true)
            Text(label)
        }
        .fixedSize()
        .help(full)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(full)
    }

    /// The worktree's tabs in the host's order, sharing the visible-badge limit.
    private var agentBadges: some View {
        let badges = worktree.tabRows
        let visible = WorktreeRowView.visibleHarnessSessionCount(for: badges.count)
        return HStack(spacing: 4) {
            ForEach(badges.prefix(visible)) { badge in
                switch badge {
                case .session(let session):
                    NativePeerAgentBadge(
                        session: session,
                        onActivate: { onSelectTab(badge.id) }
                    )
                case .console(let console):
                    NativePeerConsoleBadge(
                        console: console,
                        isSelected: badge.id == selectedTab,
                        onActivate: { onSelectTab(badge.id) }
                    )
                }
            }
            if badges.count > visible {
                let hiddenBadges = Array(badges.dropFirst(visible))
                let hidden = hiddenBadges.compactMap {
                    if case .session(let session) = $0 { session } else { nil }
                }
                Menu {
                    ForEach(hiddenBadges) { badge in
                        switch badge {
                        case .session(let session):
                            Button {
                                onSelectTab(badge.id)
                            } label: {
                                Label {
                                    Text(session.title)
                                } icon: {
                                    if let agent = AgentKind(rawValue: session.agentId) {
                                        Image(nsImage: AgentLogoView.menuImage(for: agent, size: 14))
                                    } else {
                                        Image(systemName: "sparkles")
                                    }
                                }
                            }
                            .badge(Self.overflowBadgeText(for: session).map(Text.init))
                        case .console(let console):
                            Button {
                                onSelectTab(badge.id)
                            } label: {
                                Label(console.title, systemImage: Icon.symbol(for: "terminal"))
                            }
                        }
                    }
                } label: {
                    Text("+\(hiddenBadges.count)")
                        .font(scale.glyph.font(weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.color("fg-dim"))
                        .frame(width: HarnessSessionBadge.diameter, height: HarnessSessionBadge.diameter)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                // Same aggregate surface `HarnessSessionOverflowBadge` uses
                // locally, so a hidden session needing attention still shows
                // through the collapsed chip. Unlike the local, active-only
                // harness collection, a peer's hidden sessions can all be
                // idle history, which draws no chrome at all.
                .modifier(OptionalBadgeChrome(surface: Self.overflowSurface(for: hidden)))
                .accessibilityLabel("\(hiddenBadges.count) more")
            }
        }
    }

    private var accessibilityLabel: String {
        var parts = [worktree.title]
        if let session = worktree.sessions.first {
            parts.append(NativePeerSessionRowPresentation(row: session).detail)
        }
        if !worktree.consoles.isEmpty {
            parts.append(worktree.consoles.count == 1 ? "1 console" : "\(worktree.consoles.count) consoles")
        }
        if worktree.isDetached { parts.append("detached HEAD") }
        if let shepherd { parts.append(WorktreeRowView.shepherdAccessibilityText(shepherd)) }
        if let name = worktree.host?.workspaceCheckoutName { parts.append("Workspace checkout \(name)") }
        parts += upstreamItems.map(\.accessibilityLabel)
        if upstreamStatus == nil, let pullError { parts.append("Pull failed: \(pullError)") }
        parts.append("\(peerName) peer worktree")
        return parts.joined(separator: ", ")
    }

    /// The overflow chip's aggregate surface: mixed when the hidden sessions
    /// span both running and waiting, otherwise whichever of the two they
    /// share. Nil — no chrome at all — when every hidden session is idle:
    /// unlike the active-only local harness collection
    /// `HarnessSessionBadgeSurface.init(sessions:)` mirrors, a peer's hidden
    /// sessions can be idle history with nothing pending.
    private static func overflowSurface(for sessions: [RemoteSessionSummary]) -> HarnessSessionBadgeSurface? {
        let hasRunning = sessions.contains { $0.status == "streaming" }
        let hasWaiting = sessions.contains { NativePeerWorktreeGroup.waitingStatuses.contains($0.status) }
        switch (hasRunning, hasWaiting) {
        case (true, true): return .mixed
        case (true, false): return .running
        case (false, true): return .awaiting
        case (false, false): return nil
        }
    }

    /// A hidden session's own badge in the overflow menu, so a waiting
    /// session doesn't read as indistinguishable from an idle one once it
    /// falls past the visible-badge limit.
    private static func overflowBadgeText(for session: RemoteSessionSummary) -> String? {
        if NativePeerWorktreeGroup.waitingStatuses.contains(session.status) { return "Waiting" }
        if session.status == "streaming" { return "Running" }
        return nil
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}

/// A peer folder's session or console, drawn as `FolderSessionRowView` draws a local folder's.
private struct NativePeerFolderTabRow: View {
    let row: NativePeerTabRow
    let isSelected: Bool
    let onSelect: () -> Void
    /// Nil hides Close: a host that doesn't close this kind of tab for a paired Mac.
    let onClose: (() -> Void)?
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var hovering = false

    private var title: String {
        switch row {
        case .session(let session): session.title
        case .console(let console): console.title
        }
    }

    private var agentName: String? {
        guard case .session(let session) = row else { return nil }
        return AgentKind(rawValue: session.agentId)?.displayName ?? session.agentId
    }

    var body: some View {
        HStack(spacing: scale.space[2]) {
            switch row {
            case .session(let session):
                NativePeerAgentBadge(session: session, onActivate: onSelect)
            case .console:
                Icon(name: "terminal", size: 11, color: theme.color("fg-dim"))
                    .frame(width: HarnessSessionBadge.diameter, height: HarnessSessionBadge.diameter)
            }
            Text(title)
                .font(isSelected ? scale.emphasisFont : scale.bodyFont)
                .foregroundColor(theme.color("fg"))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(title)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let agentName {
                Text(agentName)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-faint"))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, scale.space[2])
        .padding(.vertical, scale.space[1])
        .frame(maxWidth: .infinity, minHeight: HarnessSessionBadge.diameter + 2 * scale.space[1], alignment: .leading)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(theme.color("accent-soft"))
            } else if hovering {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(theme.sidebarHoverFill)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([title, agentName ?? (row.isConsole ? "terminal" : nil)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
        .sidebarHover { hovering = $0 }
        .onTapGesture(perform: onSelect)
        .contextMenu {
            if let onClose {
                Button(row.isConsole ? "Close Terminal" : "Close Session", action: onClose)
            }
        }
    }
}

/// An archived peer worktree, dimmed under an archive icon as an archived
/// Workspace checkout is. Only its menu acts on it.
private struct NativePeerArchivedWorktreeRow: View {
    let worktree: PeerHostWorktree
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        let title = worktree.snapshot.worktree.title
        HStack(spacing: scale.space[2]) {
            Icon(name: "archivebox", size: 12, color: theme.color("fg-faint"))
            Text(title)
                .font(scale.bodyFont)
                .foregroundColor(theme.color("fg-dim"))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, scale.space[2])
        .frame(minHeight: 28) // design-literal: single-line archived row
        .contentShape(Rectangle())
        .help("\(title) is archived on the host")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), archived")
    }
}

/// E1's agent tile for one peer session. A working session gets the filled
/// running/waiting chip the local rows use; an idle one shows the bare logo
/// (E1's `.agent.bare`) so only live work carries color.
private struct NativePeerAgentBadge: View {
    let session: RemoteSessionSummary
    let onActivate: () -> Void
    @Environment(\.theme) private var theme

    private var agent: AgentKind? { AgentKind(rawValue: session.agentId) }

    private var surface: HarnessSessionBadgeSurface? {
        if NativePeerWorktreeGroup.waitingStatuses.contains(session.status) { return .awaiting }
        if session.status == "streaming" { return .running }
        return nil
    }

    var body: some View {
        Button(action: onActivate) {
            Group {
                if let agent {
                    Image(agent.logoAssetName)
                        .resizable()
                        .renderingMode(.original)
                        .scaledToFit()
                } else {
                    Image(systemName: "sparkles")
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(theme.color("fg-muted"))
                }
            }
            .frame(width: HarnessSessionBadge.logoSize, height: HarnessSessionBadge.logoSize)
            .frame(width: HarnessSessionBadge.diameter, height: HarnessSessionBadge.diameter)
            .modifier(OptionalBadgeChrome(surface: surface))
        }
        .buttonStyle(.plain)
        .agentBadgePopover { AgentBadgePopoverModel(peer: session) }
        .accessibilityLabel(tooltip)
    }

    private var tooltip: String {
        let name = agent?.displayName ?? session.agentId
        return "\(name) · \(session.title) · \(NativePeerSessionRowPresentation(row: session).detail)"
    }
}

/// E1's `.need`: an orange dot and the number of sessions waiting on you.
/// A collapsed repo's agents as one dot, as `HarnessPill(.dotOnly)` rolls
/// up a local project: waiting outranks running, and an idle repo draws none.
private struct NativePeerRepoRollupDot: View {
    let repo: NativePeerRepoGroup
    @Environment(\.theme) private var theme

    var body: some View {
        // Both are in the header row's equality, so a change redraws this.
        let running = repo.runningCount
        let waiting = repo.attentionCount
        if running > 0 || waiting > 0 {
            let tooltip = [running > 0 ? "\(running) running" : nil, waiting > 0 ? "\(waiting) awaiting" : nil]
                .compactMap { $0 }
                .joined(separator: ", ")
            Circle()
                .fill(theme.color(waiting > 0 ? "mod" : "add"))
                .frame(width: 6, height: 6)
                .help(tooltip)
                .accessibilityLabel(tooltip)
        }
    }
}

private struct NativePeerAttentionCount: View {
    let count: Int
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(theme.color("mod"))
                .frame(width: 5, height: 5)
            Text("\(count)")
                .font(scale.captionFont)
                .monospacedDigit()
        }
        .foregroundColor(theme.color("mod"))
        .help("\(count) waiting on you")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) need attention")
    }
}

/// A console on a peer's worktree, drawn with the terminal symbol local
/// terminal tabs use. Opens in the center pane on tap.
private struct NativePeerConsoleBadge: View {
    let console: PeerConsoleSummary
    let isSelected: Bool
    let onActivate: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: onActivate) {
            Image(systemName: Icon.symbol(for: "terminal"))
                .resizable()
                .scaledToFit()
                .foregroundColor(theme.color(isSelected ? "fg" : "fg-muted"))
                .frame(width: HarnessSessionBadge.logoSize, height: HarnessSessionBadge.logoSize)
                .frame(width: HarnessSessionBadge.diameter, height: HarnessSessionBadge.diameter)
        }
        .buttonStyle(.plain)
        .help("Console · \(console.title)")
        .accessibilityLabel("Console \(console.title)")
    }
}
