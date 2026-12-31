import Foundation

/// Decides which of the inbox's items page the phone. A new item is held
/// first, and pages only if it is still open when released: one that resolves
/// by itself would leave an alert about nothing.
public struct RemoteInboxPushPlanner: Sendable {
    private var open: Set<UUID>
    /// Open items that have not paged yet.
    private var held: Set<UUID> = []

    /// Items already in `open` page nobody.
    public init(open: Set<UUID>) {
        self.open = open
    }

    /// The items to hold, and the ones whose alert to clear. An item that
    /// closes while held needs neither.
    public mutating func update(_ now: Set<UUID>) -> (held: Set<UUID>, cleared: Set<UUID>) {
        let new = now.subtracting(open)
        let closed = open.subtracting(now)
        let cleared = closed.subtracting(held)
        held.subtract(closed)
        held.formUnion(new)
        open = now
        return (new, cleared)
    }

    /// Whether a held item is still open, and so pages now.
    public mutating func release(_ id: UUID) -> Bool {
        held.remove(id) != nil
    }
}
