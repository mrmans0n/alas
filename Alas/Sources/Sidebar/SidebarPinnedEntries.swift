import AppKit
import SwiftUI

/// An entry pinned above the projects in every space. "No project" is the only
/// one today; dashboards and plugin entries are expected to join it here.
enum PinnedSidebarEntry: Hashable, Identifiable {
    case noProject

    var id: Self { self }

    /// The entries to show, in order. They are not filter results, so a
    /// filtered sidebar drops them.
    static func visible(noProjectEnabled: Bool, isFiltering: Bool) -> [PinnedSidebarEntry] {
        guard !isFiltering else { return [] }
        return noProjectEnabled ? [.noProject] : []
    }
}

/// The pinned entries for one space page.
struct SidebarPinnedEntriesView: View {
    let state: AppState
    let isFiltering: Bool

    var body: some View {
        let worktree = state.noProjectEntryWorktree
        let entries = PinnedSidebarEntry.visible(noProjectEnabled: worktree != nil, isFiltering: isFiltering)
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    switch entry {
                    case .noProject:
                        if let worktree {
                            NoProjectSidebarRow(
                                worktree: worktree,
                                isSelected: state.nativePeerSessions?.coversCenterPane != true
                                    && state.selectedWorktreeId == worktree.id,
                                harnessBadges: state.harnessBadges(forWorktree: worktree.id),
                                badgePopoverModel: { state.agentBadgePopoverModel(sessionId: $0, worktreeId: worktree.id) },
                                onSelect: { state.selectWorktreeFromSidebar(id: worktree.id) },
                                onOpenTerminal: {
                                    state.selectWorktree(id: worktree.id)
                                    Task { @MainActor in
                                        _ = try? await state.openTerminalTabPreparingRemoteZmxIfNeeded(for: worktree)
                                    }
                                },
                                onActivateHarness: { sessionId in
                                    state.activateHarnessSession(
                                        projectId: worktree.projectId,
                                        worktreeId: worktree.id,
                                        sessionId: sessionId
                                    )
                                }
                            )
                        }
                    }
                }
            }
            .padding(.bottom, RepoGroupView.groupMargin)
        }
    }
}

/// Sessions with no project: a selectable row whose sessions start in `~`.
private struct NoProjectSidebarRow: View {
    let worktree: Worktree
    let isSelected: Bool
    let harnessBadges: [HarnessService.WorktreeBadgeSession]
    let badgePopoverModel: (String) -> AgentBadgePopoverModel?
    let onSelect: () -> Void
    let onOpenTerminal: () -> Void
    let onActivateHarness: (String) -> Void

    @Environment(\.designScale) private var scale
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "square.dashed")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(theme.color(isSelected ? "accent" : "fg-dim"))
                .frame(width: 18, height: 18)
            Text("No project")
                .font(scale.titleFont)
                .foregroundColor(theme.color("fg"))
                .lineLimit(1)
            Text("~")
                .font(scale.metaFont.monospaced())
                .foregroundColor(theme.color("fg-faint"))
            Spacer(minLength: 0)
            if !harnessBadges.isEmpty {
                HStack(spacing: 4) {
                    let visible = WorktreeRowView.visibleHarnessSessionCount(for: harnessBadges.count)
                    ForEach(harnessBadges.prefix(visible)) { session in
                        HarnessSessionBadge(
                            session: session,
                            onActivate: { onActivateHarness(session.id) },
                            popoverModel: { badgePopoverModel(session.id) }
                        )
                    }
                    if harnessBadges.count > visible {
                        HarnessSessionOverflowBadge(
                            sessions: Array(harnessBadges.dropFirst(visible)),
                            onActivate: onActivateHarness
                        )
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Agent sessions")
            }
        }
        .padding(.horizontal, scale.space[2])
        .padding(.vertical, scale.space[2])
        .frame(maxWidth: .infinity, minHeight: HarnessSessionBadge.diameter, alignment: .leading)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(theme.color("accent-soft"))
            } else if hovering {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(theme.sidebarHoverFill)
            }
        }
        .padding(.horizontal, scale.space[1])
        .padding(.top, scale.space[1])
        .contentShape(Rectangle())
        .help("Sessions that belong to no project. They start in \(worktree.path.path).")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("No project, home folder")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            ForEach(harnessBadges) { session in
                Button("Open \(session.agent.displayName) session") { onActivateHarness(session.id) }
            }
        }
        .sidebarHover { hovering = $0 }
        .onTapGesture(perform: onSelect)
        .nativeContextMenu(mountsWhileHovered: true) {
            Button("New Terminal", action: onOpenTerminal)
            Divider()
            Button("Copy Path") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(worktree.path.path, forType: .string)
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([worktree.path])
            }
        }
    }
}
