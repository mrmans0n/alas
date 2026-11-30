import Foundation

/// What a click on a rail tab button means, given what is currently active
/// and whether the pane body is collapsed.
enum RightPaneRailAction: Equatable {
    case collapse
    case expand(RightPaneTab)
    case select(RightPaneTab)

    /// `active` is nil while a plugin panel is selected.
    static func resolve(tapped: RightPaneTab, active: RightPaneTab?, collapsed: Bool) -> Self {
        if collapsed { return .expand(tapped) }
        return tapped == active ? .collapse : .select(tapped)
    }
}

/// The overlay a rail tab carries. `liveDot` signals activity without a
/// number; the Run tab uses it because the count is almost always one.
enum RightPaneRailBadge: Equatable {
    case none
    case count(Int)
    case liveDot

    /// Text drawn inside the badge pill, or `nil` when the badge draws no
    /// text. Capped so a large count cannot widen the 36pt rail.
    var displayText: String? {
        guard case .count(let value) = self else { return nil }
        return value > 99 ? "99+" : String(value)
    }
}

/// The right pane state a resolved rail action leads to: which tab is active
/// and whether the pane body is expanded.
struct RightPaneRailOutcome: Equatable {
    var tab: RightPaneTab
    var visible: Bool
}

/// How a rail tab button paints. The collapsed active tab is its own state:
/// it drops its accent fill and becomes a muted "last used" marker.
enum RightPaneRailTabState: Equatable {
    case active
    case activeCollapsed
    case inactive
}

enum RightPaneRailModel {
    /// A plugin panel's badge (API 15) and the theme color it fills with. `normal` counts keep the built-in grey; a dot
    /// never takes the Run tab's green, which means "running".
    static func badge(for plugin: PluginPanelBadge?) -> (badge: RightPaneRailBadge, tone: String?) {
        guard let plugin else { return (.none, nil) }
        guard let count = plugin.count else { return (.liveDot, plugin.tone == .normal ? "fg-dim" : plugin.tone.colorKey) }
        return (.count(count), plugin.tone == .normal ? nil : plugin.tone.colorKey)
    }

    static func badge(
        for tab: RightPaneTab,
        changesCount: Int,
        activeAgentCount: Int,
        activeRunCount: Int,
        activeScheduleCount: Int = 0
    ) -> RightPaneRailBadge {
        switch tab {
        case .changes: return changesCount > 0 ? .count(changesCount) : .none
        case .files, .artifacts: return .none
        case .agent:   return activeAgentCount > 0 ? .count(activeAgentCount) : .none
        case .run:     return activeRunCount > 0 ? .liveDot : .none
        case .schedules: return activeScheduleCount > 0 ? .liveDot : .none
        case .device:  return .none
        }
    }

    static func tabState(
        for tab: RightPaneTab,
        active: RightPaneTab?,
        collapsed: Bool
    ) -> RightPaneRailTabState {
        guard tab == active else { return .inactive }
        return collapsed ? .activeCollapsed : .active
    }

    /// Applies a resolved rail action to the pane's state. Kept pure and
    /// separate from the view so the transition that decides which tab a
    /// collapsed pane reopens on is covered by tests rather than only by
    /// clicking the rail.
    static func apply(
        _ action: RightPaneRailAction,
        currentTab: RightPaneTab,
        currentVisible: Bool
    ) -> RightPaneRailOutcome {
        switch action {
        case .collapse:
            return RightPaneRailOutcome(tab: currentTab, visible: false)
        case .expand(let tab):
            return RightPaneRailOutcome(tab: tab, visible: true)
        case .select(let tab):
            // Selecting never changes whether the body is showing; it is only
            // reachable while the pane is already expanded.
            return RightPaneRailOutcome(tab: tab, visible: currentVisible)
        }
    }
}
