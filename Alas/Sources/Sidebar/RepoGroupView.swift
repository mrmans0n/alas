import SwiftUI
import UniformTypeIdentifiers

struct ProjectDragId: Codable, Transferable {
    let id: String
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
    }
}

/// Worktree rows the sidebar's single drop target can reorder onto. One
/// target for the whole list replaces a `.dropDestination` per row: each of
/// those is an AppKit view that SwiftUI hit-tests on every scroll frame.
/// Mounted rows register their frames in the list's coordinate space.
@MainActor
final class SidebarWorktreeDropTargets {
    static let coordinateSpace = "sidebarWorktreeDropTargets"

    private struct Target {
        var frame: CGRect
        let drop: (_ draggedId: String) -> Void
    }

    private var targets: [String: Target] = [:]

    func register(_ id: String, frame: CGRect, drop: @escaping (_ draggedId: String) -> Void) {
        targets[id] = Target(frame: frame, drop: drop)
    }

    func unregister(_ id: String) {
        targets[id] = nil
    }

    /// Drops `draggedId` on the row at `location`; false when none is there.
    func drop(_ draggedId: String, at location: CGPoint) -> Bool {
        guard let (id, target) = targets.first(where: { $0.value.frame.contains(location) }),
              id != draggedId else { return false }
        target.drop(draggedId)
        return true
    }
}

extension EnvironmentValues {
    @Entry var sidebarWorktreeDropTargets: SidebarWorktreeDropTargets? = nil
}

struct RepoGroupView: View {
    /// Leading inset that nests worktree rows under their repo header.
    static let worktreeIndent: CGFloat = 16

    let project: ProjectConfig
    /// Resolves the icon to display for a project, which may come from the
    /// repo's `.alas/` directory when the project has no explicit icon.
    let icon: (ProjectConfig) -> ProjectIcon
    let worktrees: [Worktree]
    @Binding var collapsed: Bool
    /// Directories this project lists that another project owns.
    var alsoInNotes: [String] = []
    let selectedWorktreeId: String?
    let isMain: (Worktree) -> Bool
    let upstreamStatus: (Worktree) -> WorktreeUpstreamStatus?
    var onPullUpstream: ((Worktree) -> Void)? = nil
    var isPullUpstreamInFlight: ((Worktree) -> Bool)? = nil
    let workspaceCheckout: (Worktree) -> WorktreeWorkspaceCheckoutPresentation?
    var onOpenWorkspaceCheckout: (WorktreeWorkspaceCheckoutPresentation) -> Void = { _ in }
    let operationState: (Worktree) -> WorktreeOperationState?
    var landingHostWorktreeId: String? = nil
    var landingStatus: GGLandingPresentation.SidebarStatus? = nil
    var onOpenGGLanding: (() -> Void)? = nil
    let harnessSummary: (String) -> HarnessService.WorktreeHarnessSummary?
    var harnessBadges: (String) -> [HarnessService.WorktreeBadgeSession] = { _ in [] }
    /// Session id, then worktree id.
    var badgePopoverModel: (String, String) -> AgentBadgePopoverModel? = { _, _ in nil }
    let ggMenuModel: (Worktree) -> GGWorktreeMenuModel
    let onSelect: (Worktree) -> Void
    let onNewWorktree: () -> Void
    let onEditProject: () -> Void
    let onRemoveProject: () -> Void
    let onOpenGGInbox: (() -> Void)?
    let onResetSort: () -> Void
    let spaces: [SpaceConfig]
    let activeSpaceId: String
    let isProjectInSpace: (_ spaceId: String) -> Bool
    let canRemoveFromSpace: (_ spaceId: String) -> Bool
    let onToggleSpaceMembership: (_ spaceId: String) -> Void
    let onOpenTerminal: (Worktree) -> Void
    var onOpenIssue: ((Worktree) -> (() -> Void)?)? = nil
    let onCopyPath: (Worktree) -> Void
    let onCopyBranch: (Worktree) -> Void
    var onRenameBranch: ((Worktree) -> Void)? = nil
    var isBranchNamePending: (Worktree) -> Bool = { _ in false }
    var isNamingBranch: (Worktree) -> Bool = { _ in false }
    let onRevealInFinder: (Worktree) -> Void
    let onArchive: (Worktree) -> Void
    let onCleanupWorktrees: () -> Void
    let onDelete: (Worktree) -> Void
    let onDeleteKeepBranch: (Worktree) -> Void
    let showKeepBranchOption: Bool
    let onActivateHarness: (Worktree, String) -> Void
    let onCopyError: (String) -> Void
    let onRetryCreate: (Worktree) -> Void
    let onRetryLaunch: (Worktree) -> Void
    let onRetryDelete: (Worktree) -> Void
    let onSetGGWorktreeMode: (Worktree, GGWorktreeMode) -> Void
    let onRemoveFailed: (Worktree) -> Void
    let onDropWorktree: (_ draggedId: String, _ destinationId: String) -> Void
    let onDropProject: (_ draggedId: String, _ destinationId: String) -> Void
    var commitQuery: (Worktree) -> WorktreeRowView.CommitQuery? = { _ in nil }
    var worktreeExplanation: (Worktree) -> String? = { _ in nil }
    var worktreeExplainerEvidence: (Worktree) -> WorktreeExplainerEvidence? = { _ in nil }
    var onPrepareWorktreeExplanation:
        @MainActor (Worktree, WorktreeExplainerEvidence) async -> Bool = { _, _ in true }

    /// Commands for a worktree row's project, or for the group's when the worktree is nil.
    var pluginCommands: (PluginCommandSlot, Worktree?) -> [PluginCommandItem] = { _, _ in [] }
    var onRunPluginCommand: (PluginCommandItem, PluginCommandSlot, Worktree?) -> Void = { _, _, _ in }
    /// Plugin badges for a worktree row, or for the project's header when nil.
    var pluginDecorations: (Worktree?) -> [PluginDecorationItem] = { _ in [] }
    var onRunPluginDecoration: (PluginDecorationItem) -> Void = { _ in }
    /// Set while the sidebar filter is active and `worktrees` holds only the
    /// matches. Rows then follow the matches rather than `collapsed`, which is
    /// left untouched so clearing the filter restores the tree exactly.
    var isFiltering = false
    var highlightedWorktreeId: String? = nil
    /// Set for rows a linked record on another machine contributes.
    var machineBadge: (Worktree) -> WorktreeRowPresentation.MachineBadge? = { _ in nil }
    var onRemoveLinkedCheckout: (Worktree) -> Void = { _ in }
    var onReconnectMachine: (Worktree) -> Void = { _ in }
    /// What a row is running: VMs, devices, a stack ship, a shepherd.
    /// Given whether the row has a machine badge, which rules out local activity.
    var liveActivity: (Worktree, _ hasMachineBadge: Bool) -> WorktreeRowPresentation.LiveActivity = { _, _ in .none }
    var onOpenVM: (Worktree, VMGuestOS) -> Void = { _, _ in }
    var onShowDevice: (Worktree, String) -> Void = { _, _ in }
    /// A folder project lists its sessions and terminals in place of a row
    /// for the folder.
    var folderSessionRows: (Worktree) -> [FolderSessionRow] = { _ in [] }
    var folderActiveTabId: (Worktree) -> TabID? = { _ in nil }
    var onSelectFolderSession: (Worktree, TabID) -> Void = { _, _ in }
    var onCloseFolderSession: (Worktree, TabID) -> Void = { _, _ in }
    var onNewFolderSession: (Worktree) -> Void = { _ in }
    @Environment(\.theme) var theme
    @Environment(\.designScale) private var scale
    @Environment(\.sidebarWorktreeDropTargets) private var dropTargets
    @ObservedObject private var hostStatus = RemoteHostStatusStore.shared
    @State private var hovering = false

    private var isCollapsed: Bool { isFiltering ? worktrees.isEmpty : collapsed }

    /// The header and each worktree row are separate elements of the
    /// sidebar's lazy stack, so only rows on screen are mounted. Spacing that
    /// a wrapping VStack used to supply is applied per element instead.
    var body: some View {
        header
            // Outer margin of the group, above the header's own top inset.
            .padding(.top, Self.groupMargin)
            .padding(.bottom, isCollapsed ? Self.groupMargin : 0)
        if !isCollapsed, project.isFolder {
            ForEach(worktrees) { wt in folderRows(wt) }
                .padding(.bottom, Self.groupMargin)
        } else if !isCollapsed {
            ForEach(Array(worktrees.enumerated()), id: \.element.id) { index, wt in
                row(wt)
                    .padding(.top, index == 0 ? 0 : 1)
                    .padding(.bottom, index == worktrees.count - 1 ? Self.groupMargin : 0)
                    // Worktrees are nested under their repo by indentation alone.
                    .padding(.leading, Self.worktreeIndent)
                    .padding(.trailing, scale.space[1])
                    // Scroll target for the sidebar filter's highlight.
                    .id(wt.id)
            }
            if !isFiltering {
                ForEach(alsoInNotes, id: \.self) { note in
                    Text(note)
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-faint"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, scale.space[0])
                        .padding(.leading, Self.worktreeIndent + scale.space[2])
                        .padding(.trailing, scale.space[1])
                        .help("This directory belongs to one project at a time.")
                }
            }
        }
    }

    @ViewBuilder
    private func folderRows(_ wt: Worktree) -> some View {
        let rows = folderSessionRows(wt)
        let isFolderSelected = wt.id == selectedWorktreeId
        let activeTabId = isFolderSelected ? folderActiveTabId(wt) : nil
        Group {
            if rows.isEmpty {
                FolderNewSessionRowView(isSelected: isFolderSelected) { onNewFolderSession(wt) }
                    .id(wt.id)
            } else {
                ForEach(rows) { session in
                    FolderSessionRowView(
                        row: session,
                        isSelected: session.tabId == activeTabId,
                        onTap: { onSelectFolderSession(wt, session.tabId) },
                        onActivateBadge: {
                            if let badge = session.badge { onActivateHarness(wt, badge.id) }
                        },
                        onClose: { onCloseFolderSession(wt, session.tabId) },
                        popoverModel: { session.badge.flatMap { badgePopoverModel($0.id, wt.id) } }
                    )
                    .padding(.top, 1)
                    // The first row is the folder's scroll target for the
                    // sidebar filter's highlight; ids must stay unique.
                    .id(session.tabId == rows.first?.tabId ? wt.id : "\(wt.id)#\(session.tabId)")
                }
            }
        }
        .padding(.leading, Self.worktreeIndent)
        .padding(.trailing, scale.space[1])
    }

    /// Vertical margin around a repo group.
    static let groupMargin: CGFloat = 3

    private var header: some View {
        // Collapse toggle and the inline + are independent controls in the
        // same row. Don't wrap the row in a parent Button — that nests the
        // + inside another button's hit region and clicking the + can also
        // fire the collapse action.
        HStack(spacing: scale.space[2]) {
            // The chevron's frame ends one step before the project icon, which
            // starts where the worktree rows' glyphs do.
            HStack(spacing: scale.space[2]) {
                Icon(name: isCollapsed ? "chev-right" : "chev-down", size: 10, color: theme.color("fg-faint"))
                    .frame(width: 12, height: 14)
                    .contentShape(Rectangle())
                ProjectIconView(icon: icon(project), fallbackName: project.name, size: .repoHeader)
                    .accessibilityLabel(ProjectIconView.accessibilityLabel(project: project))
                Text(project.name)
                    .font(scale.titleFont)
                    .foregroundColor(theme.color("fg"))
                    .lineLimit(1)
                if let host = project.host {
                    HStack(spacing: 3) {
                        if hostStatus.isOffline(host) {
                            Image(systemName: "bolt.horizontal.circle")
                                .font(scale.captionFont)
                                .foregroundColor(.orange)
                        }
                        Text(host)
                    }
                    .font(scale.captionFont)
                    .foregroundColor(theme.color("fg-dim"))
                    .padding(.horizontal, scale.space[1])
                    .padding(.vertical, 1) // design-literal: fits the chip inside a header line
                    .background(theme.color("bg-4"))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
                    .help(hostStatus.isOffline(host)
                        ? "Host \(host) is unreachable"
                        : "Remote project on \(host) (SSH)")
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { if !isFiltering { collapsed.toggle() } }
            headerAccessory
        }
        .padding(.horizontal, scale.space[1])
        .padding(.vertical, scale.space[2])
        // A project with no filter matches stays in place, dimmed.
        .opacity(isFiltering && worktrees.isEmpty ? 0.45 : 1)
        .contentShape(Rectangle())
        .nativeContextMenu(mountsWhileHovered: true) {
            Button("Edit Project…", action: onEditProject)
            if let onOpenGGInbox {
                Button("gg Inbox", action: onOpenGGInbox)
            }
            Button("Reset Sort to Default", action: onResetSort)
                .disabled(!project.worktreeOrderIsManual)
            if !project.isFolder {
                Button("Clean Up Worktrees…", action: onCleanupWorktrees)
            } else if let folder = worktrees.first {
                // The folder has no row of its own, so its actions live here.
                Button("New Session…") { onNewFolderSession(folder) }
                Button("New Terminal") { onOpenTerminal(folder) }
                Button("Copy Path") { onCopyPath(folder) }
                if !folder.path.isRemoteAlasPath {
                    Button("Reveal in Finder") { onRevealInFinder(folder) }
                }
            }
            Menu("Spaces") {
                ForEach(spaces) { space in
                    let isMember = isProjectInSpace(space.id)
                    Button {
                        onToggleSpaceMembership(space.id)
                    } label: {
                        HStack {
                            Text("\(space.emoji) \(space.name)")
                            if isMember { Text("✓") }
                        }
                    }
                    .disabled(isMember && !canRemoveFromSpace(space.id))
                }
            }
            let commands = pluginCommands(.repoMenu, nil)
            if !commands.isEmpty {
                Divider()
                PluginCommandButtons(items: commands) { onRunPluginCommand($0, .repoMenu, nil) }
            }
            Divider()
            Button("Remove Project…", role: .destructive, action: onRemoveProject)
        }
        .sidebarHover { hovering = $0 }
        .draggable(ProjectDragId(id: project.id))
        .dropDestination(for: ProjectDragId.self) { items, _ in
            guard let draggedId = items.first?.id, draggedId != project.id else { return false }
            onDropProject(draggedId, project.id)
            return true
        }
    }

    private func row(_ wt: Worktree) -> some View {
        let badge = machineBadge(wt)
        return WorktreeRowView(
            worktree: wt,
            isSelected: wt.id == selectedWorktreeId,
            isMain: isMain(wt),
            upstreamStatus: upstreamStatus(wt),
            onPullUpstream: onPullUpstream.map { pull in { pull(wt) } },
            isPullUpstreamInFlight: isPullUpstreamInFlight?(wt) ?? false,
            operationState: operationState(wt),
            landingStatus: wt.id == landingHostWorktreeId ? landingStatus : nil,
            onOpenGGLanding: onOpenGGLanding,
            harnessSummary: harnessSummary(wt.id),
            harnessBadges: harnessBadges(wt.id),
            badgePopoverModel: { sessionId in badgePopoverModel(sessionId, wt.id) },
            ggMenuModel: ggMenuModel(wt),
            onTap: { onSelect(wt) },
            onOpenTerminal: { onOpenTerminal(wt) },
            onOpenIssue: onOpenIssue?(wt),
            onCopyPath: { onCopyPath(wt) },
            onCopyBranch: { onCopyBranch(wt) },
            onRenameBranch: onRenameBranch.map { rename in { rename(wt) } },
            isBranchNamePending: isBranchNamePending(wt),
            isNamingBranch: isNamingBranch(wt),
            onRevealInFinder: { onRevealInFinder(wt) },
            onArchive: { onArchive(wt) },
            onDelete: { onDelete(wt) },
            onDeleteKeepBranch: { onDeleteKeepBranch(wt) },
            showKeepBranchOption: showKeepBranchOption,
            onActivateHarness: { sessionId in onActivateHarness(wt, sessionId) },
            onCopyError: onCopyError,
            onRemoveFailed: { onRemoveFailed(wt) },
            onRetryCreate: { onRetryCreate(wt) },
            onRetryLaunch: { onRetryLaunch(wt) },
            onRetryDelete: { onRetryDelete(wt) },
            onSetGGWorktreeMode: { mode in onSetGGWorktreeMode(wt, mode) },
            workspaceCheckout: workspaceCheckout(wt),
            onOpenWorkspaceCheckout: onOpenWorkspaceCheckout,
            commitQuery: commitQuery(wt),
            worktreeExplanation: worktreeExplanation(wt),
            worktreeExplainerEvidence: worktreeExplainerEvidence(wt),
            onPrepareWorktreeExplanation: { evidence in
                await onPrepareWorktreeExplanation(wt, evidence)
            },
            pluginCommands: pluginCommands(.worktreeMenu, wt),
            onRunPluginCommand: { onRunPluginCommand($0, .worktreeMenu, wt) },
            pluginDecorations: pluginDecorations(wt),
            onRunPluginDecoration: onRunPluginDecoration,
            isHighlighted: wt.id == highlightedWorktreeId,
            machineBadge: badge,
            onRemoveLinkedCheckout: { onRemoveLinkedCheckout(wt) },
            onReconnectMachine: { onReconnectMachine(wt) },
            liveActivity: liveActivity(wt, badge != nil),
            onOpenVM: { guest in onOpenVM(wt, guest) },
            onShowDevice: { id in onShowDevice(wt, id) }
        )
        .draggable(wt.id)
        .modifier(WorktreeRowDropTarget(id: wt.id, targets: dropTargets) { draggedId in
            onDropWorktree(draggedId, wt.id)
        })
    }

    private var headerAccessory: some View {
        // This lives in the header's HStack rather than a trailing overlay so
        // the project title always yields space to the count and new-worktree
        // control at narrow sidebar widths.
        HStack(spacing: 6) {
            PluginDecorationBadges(items: pluginDecorations(nil), run: onRunPluginDecoration)
            if isCollapsed, let summary = projectSummary() {
                HarnessPill(
                    summary: summary,
                    variant: .dotOnly,
                    tooltip: headerTooltip()
                )
            }
            if !project.isFolder {
                SidebarHeaderCountPlusButton(
                    count: worktrees.count,
                    rowHovering: hovering,
                    help: "New worktree in \(project.name)",
                    action: onNewWorktree
                )
            } else if let folder = worktrees.first {
                SidebarHeaderCountPlusButton(
                    count: folderSessionRows(folder).count,
                    rowHovering: hovering,
                    help: "New session in \(project.name)",
                    action: { onNewFolderSession(folder) }
                )
            }
        }
    }

    private var summaries: [HarnessService.WorktreeHarnessSummary] {
        worktrees.compactMap { harnessSummary($0.id) }
    }

    /// Project-level rollup: awaiting wins across worktrees, then failed,
    /// then running, then limited. Returns nil if no worktree in this project has any badge.
    private func projectSummary() -> HarnessService.WorktreeHarnessSummary? {
        summaries.min { $0.state.rollUpRank < $1.state.rollUpRank }
    }

    private func headerTooltip() -> String {
        let runningCount = summaries.reduce(0) { $0 + $1.runningSessionCount }
        let awaitingCount = summaries.reduce(0) { $0 + $1.awaitingSessionCount }
        let limitedCount = summaries.reduce(0) { $0 + $1.sessions.count { $0.state == .limited } }
        let failedCount = summaries.reduce(0) { $0 + $1.sessions.count { $0.state == .failed } }
        let distinctAgents: [AgentKind] = AgentKind.allCases.filter { agent in
            summaries.contains { $0.agent == agent }
        }
        let kindList = distinctAgents.map(\.displayName).joined(separator: ", ")

        var parts: [String] = []
        if runningCount > 0 { parts.append("\(runningCount) running") }
        if awaitingCount > 0 { parts.append("\(awaitingCount) awaiting") }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        if limitedCount > 0 { parts.append("\(limitedCount) limited") }
        let head = parts.joined(separator: ", ")
        return kindList.isEmpty ? head : "\(head) (\(kindList))"
    }
}

/// Registers the row with the list's shared drop target, or, outside a
/// sidebar list, accepts drops itself.
private struct WorktreeRowDropTarget: ViewModifier {
    let id: String
    let targets: SidebarWorktreeDropTargets?
    let drop: (_ draggedId: String) -> Void

    func body(content: Content) -> some View {
        if let targets {
            content
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .named(SidebarWorktreeDropTargets.coordinateSpace))
                } action: { frame in
                    targets.register(id, frame: frame, drop: drop)
                }
                .onDisappear { targets.unregister(id) }
        } else {
            content.dropDestination(for: String.self) { ids, _ in
                guard let draggedId = ids.first, draggedId != id else { return false }
                drop(draggedId)
                return true
            }
        }
    }
}
