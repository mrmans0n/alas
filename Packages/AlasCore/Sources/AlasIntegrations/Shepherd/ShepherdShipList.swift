import Foundation
import AlasModel

extension ShepherdBadgeState {
    /// Lower needs the user sooner. Orders a session's ships and picks the
    /// one badge that stands for all of them.
    public var urgency: Int {
        switch self {
        case .attention: 0
        case .fixing: 1
        case .reviewing: 2
        case .waiting: 3
        case .merging: 4
        case .queued: 5
        case .ready: 6
        case .unshepherded: 7
        case .noRequest: 8
        case .merged: 9
        case .closed: 10
        }
    }
}

/// The requests one session ships from its worktree, most urgent first. A
/// session ships one branch at a time for most work, so the toolbar keeps
/// its single-request pill and popover unless `isList`.
public struct ShepherdShipList: Equatable, Sendable {
    public struct Row: Equatable, Sendable, Identifiable {
        public let id: ShepherdRecordID
        public let presentation: ShepherdPresentation
        /// The worktree has this request's branch checked out.
        public let isCheckedOut: Bool
        public let isResumable: Bool
    }

    public let rows: [Row]

    /// Whether the session's ships need a list: more than one, or a single
    /// one on a branch that is not checked out, which the pill for the
    /// checked-out branch would hide.
    public var isList: Bool {
        rows.count > 1 || rows.first?.isCheckedOut == false
    }

    /// The most urgent ship's badge.
    public var badge: ShepherdBadgeState? { rows.first?.presentation.badge }

    /// "3 ships · #2944 · needs attention: merge conflict"
    public var tooltip: String {
        guard let first = rows.first else { return "" }
        return "\(rows.count) \(rows.count == 1 ? "ship" : "ships") · \(first.presentation.tooltip)"
    }

    /// `records` are the session's in the worktree; finished ones are left
    /// out. `isCheckedOut` says whether a record's request is the checked-out
    /// branch's (`ReviewShepherd.isRequest(_:onCheckedOut:)`), and `present`
    /// gives each record's pill state.
    public static func make(
        records: [ShepherdRecord],
        isCheckedOut: (ShepherdRecord) -> Bool,
        present: (ShepherdRecord) -> ShepherdPresentation
    ) -> ShepherdShipList {
        let rows = records
            .filter { !$0.phase.isTerminal }
            .map { record in
                Row(
                    id: record.id,
                    presentation: present(record),
                    isCheckedOut: isCheckedOut(record),
                    isResumable: record.phase.isResumable
                )
            }
            .sorted { lhs, rhs in
                let left = (lhs.presentation.badge.urgency, lhs.isCheckedOut ? 0 : 1, lhs.id.requestNumber)
                let right = (rhs.presentation.badge.urgency, rhs.isCheckedOut ? 0 : 1, rhs.id.requestNumber)
                return left < right
            }
        return ShepherdShipList(rows: rows)
    }
}
