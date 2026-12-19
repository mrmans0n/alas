import AlasCore
import SwiftUI

/// A folder project has no branches to tell apart, so its sidebar lists the
/// folder's agent sessions and terminals instead of one row for the folder.
struct FolderSessionRow: Equatable, Identifiable {
    let tabId: TabID
    let title: String
    /// The agent running in this tab, when one is known. A terminal running a
    /// CLI agent has one too.
    let badge: HarnessService.WorktreeBadgeSession?
    let isTerminal: Bool
    var id: TabID { tabId }

    /// Session tabs in tab-bar order. Other tabs (files, diffs, previews)
    /// stay in the center only. `title` overrides a tab's stored title.
    static func rows(
        tabs: [Tab],
        badges: [HarnessService.WorktreeBadgeSession],
        title: (Tab) -> String?
    ) -> [FolderSessionRow] {
        let badgesById = Dictionary(badges.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return tabs.compactMap { tab in
            switch tab {
            case .acpSession(let s):
                return FolderSessionRow(
                    tabId: tab.id, title: title(tab) ?? s.title,
                    badge: badgesById[s.sessionId], isTerminal: false
                )
            case .terminal(let s):
                guard !s.isHidden else { return nil }
                // A split tab shows the agent of its focused pane first.
                let all = s.root.leaves()
                let leaves = all.filter { $0.id == s.focusedLeafId } + all.filter { $0.id != s.focusedLeafId }
                let badge = leaves.lazy.compactMap { badgesById[$0.sessionId] }.first
                return FolderSessionRow(
                    tabId: tab.id, title: title(tab) ?? s.title,
                    badge: badge, isTerminal: true
                )
            default:
                return nil
            }
        }
    }
}

struct FolderSessionRowView: View {
    let row: FolderSessionRow
    let isSelected: Bool
    let onTap: () -> Void
    /// Opens the badge's session, focusing its pane in a split terminal,
    /// which may not be the tab's focused pane.
    let onActivateBadge: () -> Void
    let onClose: () -> Void
    var popoverModel: @MainActor () -> AgentBadgePopoverModel? = { nil }
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var hovering = false

    var body: some View {
        HStack(spacing: scale.space[2]) {
            glyph
            Text(row.title)
                .font(isSelected ? scale.emphasisFont : scale.bodyFont)
                .foregroundColor(theme.color("fg"))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(row.title)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let badge = row.badge {
                Text(badge.agent.displayName)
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
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .sidebarHover { hovering = $0 }
        .onTapGesture(perform: onTap)
        .nativeContextMenu(mountsWhileHovered: true) {
            Button(row.isTerminal ? "Close Terminal" : "Close Session", action: onClose)
        }
    }

    @ViewBuilder
    private var glyph: some View {
        if let badge = row.badge {
            HarnessSessionBadge(session: badge, onActivate: onActivateBadge, popoverModel: popoverModel)
        } else {
            Icon(name: row.isTerminal ? "terminal" : "sparkle", size: 11, color: theme.color("fg-dim"))
                .frame(width: HarnessSessionBadge.diameter, height: HarnessSessionBadge.diameter)
        }
    }

    private var accessibilityLabel: String {
        var parts = [row.title]
        if let badge = row.badge {
            parts.append(badge.agent.displayName)
            if let state = badge.state { parts.append(state.rawValue) }
        } else if row.isTerminal {
            parts.append("terminal")
        }
        return parts.joined(separator: ", ")
    }
}

/// Stands in for a folder with no sessions, so the project never looks empty.
struct FolderNewSessionRowView: View {
    let isSelected: Bool
    let onTap: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var hovering = false

    var body: some View {
        HStack(spacing: scale.space[2]) {
            Icon(name: "plus", size: 11, color: theme.color("fg-faint"))
                .frame(width: HarnessSessionBadge.diameter, height: HarnessSessionBadge.diameter)
            Text("New session")
                .font(scale.bodyFont)
                .foregroundColor(theme.color("fg-faint"))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, scale.space[2])
        .padding(.vertical, scale.space[1])
        .frame(maxWidth: .infinity, minHeight: HarnessSessionBadge.diameter + 2 * scale.space[1], alignment: .leading)
        .background {
            if isSelected || hovering {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(isSelected ? theme.color("accent-soft") : theme.sidebarHoverFill)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .sidebarHover { hovering = $0 }
        .onTapGesture(perform: onTap)
    }
}

extension AppState {
    func folderSessionRows(worktreeId: String) -> [FolderSessionRow] {
        let manager = acpManager(forWorktreeId: worktreeId)
        return FolderSessionRow.rows(
            tabs: tabs.tabs(forWorktree: worktreeId),
            badges: harnessBadges(forWorktree: worktreeId)
        ) { tab in
            // The same live titles the tab bar shows.
            if case .acpSession(let s) = tab {
                let title = manager?.sessions[s.sessionId]?.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return title?.isEmpty == false ? title : nil
            }
            return tabs.displayTerminalTitle(for: tab)
        }
    }

    func selectFolderSession(worktreeId: String, tabId: TabID) {
        if selectedWorktreeId != worktreeId || peerCoversCenterPane {
            selectWorktreeFromSidebar(id: worktreeId)
        }
        activateWorktreeCenterTab(worktreeId: worktreeId, tabId: tabId)
    }

    /// Selects the folder and opens the agent launcher, which also offers a
    /// session in a terminal.
    func newFolderSession(worktreeId: String) {
        if selectedWorktreeId != worktreeId || peerCoversCenterPane {
            selectWorktreeFromSidebar(id: worktreeId)
        }
        openAgentLauncherOverlay()
    }
}
