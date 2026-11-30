import Foundation

/// The trailing accessory of the right pane toolbar, which differs per tab.
enum RightPaneToolbarTrailing: Equatable {
    case none
    case search
}

/// Derives the right pane toolbar's text and accessories from the active tab.
/// The toolbar replaces the panel title: the selected rail tab already names
/// the panel, so this row carries context instead.
enum RightPaneToolbarModel {
    static func leading(
        for tab: RightPaneTab,
        branch: String,
        activeAgentCount: Int,
        waitingAgentCount: Int,
        runningScriptNames: [String],
        scheduleCount: Int = 0,
        schedulesPaused: Bool = false
    ) -> String {
        switch tab {
        case .schedules:
            if schedulesPaused { return "Paused" }
            switch scheduleCount {
            case 0:  return "No schedules"
            case 1:  return "1 schedule"
            default: return "\(scheduleCount) schedules"
            }
        case .changes:
            return branch.isEmpty ? "Detached HEAD" : branch
        case .files:
            return "Working tree"
        case .artifacts:
            return "Artifacts"
        case .agent:
            guard activeAgentCount > 0 else { return "No agents" }
            guard waitingAgentCount > 0 else { return "\(activeAgentCount) active" }
            return "\(activeAgentCount) active · \(waitingAgentCount) waiting"
        case .run:
            switch runningScriptNames.count {
            case 0:  return "Nothing running"
            case 1:  return runningScriptNames[0]
            default: return "\(runningScriptNames.count) running"
            }
        case .device:
            return "Devices"
        }
    }

    /// Changes has none: its diff totals already sit on the Working Tree
    /// header and each file row, so the row keeps its width for the branch.
    static func trailing(for tab: RightPaneTab) -> RightPaneToolbarTrailing {
        switch tab {
        case .files:
            return .search
        case .changes, .artifacts, .agent, .run, .schedules, .device:
            return .none
        }
    }

    /// Only Files has anything to put in the overflow menu, and an empty menu
    /// is worse than no button.
    static func showsOverflowMenu(for tab: RightPaneTab) -> Bool {
        tab == .files
    }
}
