/// One accessibility notification an observed app posted.
public struct ComputerUseSettleEvent: Sendable, Equatable {
    /// When it was posted, relative to the start of the settle wait (negative: before it).
    public var offset: Duration
    /// The element and notification it came from, hashed together.
    public var source: Int

    public init(offset: Duration, source: Int) {
        self.offset = offset
        self.source = source
    }
}

/// Decides when the window can be read back after an input, from what the app posted.
public enum ComputerUseSettlePolicy {
    /// How long the app must post nothing new before its reaction counts as over.
    public static let quiet: Duration = .milliseconds(60)
    /// An app that never goes quiet is read at this point anyway.
    public static let ceiling: Duration = .milliseconds(600)
    /// A source that posted this shortly before the input was already busy, so it says nothing about it.
    public static let backgroundLookback: Duration = .milliseconds(1500)
    public static let pollStep: Duration = .milliseconds(15)

    /// Why the window is read now.
    public enum Reason: String, Sendable {
        /// The app reacted and went quiet.
        case quiet
        /// It never went quiet.
        case ceiling
        /// It posted nothing from the input's delivery on.
        case noEvents = "no_events"
        /// All it posted came from background sources.
        case backgroundOnly = "background_only"
    }

    public enum Decision: Sendable, Equatable {
        case read(Reason)
        /// Wait this long, then ask again.
        case wait(Duration)
    }

    /// `events`: what the app posted, any order. `deliveryStarted`: when the input began to be
    /// delivered, relative to the settle's start (zero or negative). `waited`: time since the
    /// settle's start. `fallback`: when to read if the app posts nothing. `ownActivity`: when
    /// earlier inputs of ours on this app were being delivered and settled. What a source posted
    /// then may be a reaction to them, so it doesn't make the source background. The cost: a
    /// slow ticker whose only recent posts fell inside those intervals counts as a reaction at
    /// its next tick, and a read right after it can miss a later, real one.
    public static func decide(
        events: [ComputerUseSettleEvent], deliveryStarted: Duration, waited: Duration, fallback: Duration,
        ownActivity: [ClosedRange<Duration>] = []
    ) -> Decision {
        let lookbackStart = deliveryStarted - backgroundLookback
        let background = Set(
            events.filter { event in
                event.offset >= lookbackStart && event.offset < deliveryStarted
                    && !ownActivity.contains { $0.contains(event.offset) }
            }.map(\.source))
        let sinceDelivery = events.filter { $0.offset >= deliveryStarted }
        let quietAt = sinceDelivery.filter { !background.contains($0.source) }.map(\.offset).max().map { $0 + quiet }
        let readAt = quietAt.map { min(max($0, .zero), ceiling) } ?? fallback
        guard waited >= readAt else { return .wait(min(readAt - waited, pollStep)) }
        guard let quietAt else { return .read(sinceDelivery.isEmpty ? .noEvents : .backgroundOnly) }
        return .read(waited >= quietAt ? .quiet : .ceiling)
    }
}
