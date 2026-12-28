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

    public enum Decision: Sendable, Equatable {
        case read
        /// Wait this long, then ask again.
        case wait(Duration)
    }

    /// `events`: what the app posted, any order. `deliveryStarted`: when the input began to be
    /// delivered, relative to the settle's start (zero or negative). `waited`: time since the
    /// settle's start. `fallback`: when to read if the app posts nothing.
    public static func decide(
        events: [ComputerUseSettleEvent], deliveryStarted: Duration, waited: Duration, fallback: Duration
    ) -> Decision {
        let lookbackStart = deliveryStarted - backgroundLookback
        let background = Set(
            events.filter { $0.offset >= lookbackStart && $0.offset < deliveryStarted }.map(\.source))
        let lastReaction = events
            .filter { $0.offset >= deliveryStarted && !background.contains($0.source) }
            .map(\.offset)
            .max()
        let readAt = lastReaction.map { min(max($0 + quiet, .zero), ceiling) } ?? fallback
        return waited >= readAt ? .read : .wait(min(readAt - waited, pollStep))
    }
}
