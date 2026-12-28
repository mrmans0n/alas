/// The rules of a `computer_steps` batch that need no app: when it stops, how long it may run,
/// and which element a `find` names.
public enum ComputerUseSteps {
    public static let stepsBudget: Duration = .seconds(30)
    public static let callBudget: Duration = .seconds(55)

    /// How long the steps may take, when the call had already run `elapsedBeforeSteps` (resolving
    /// the window, waiting for approval): the smaller of `stepsBudget` and what is left of
    /// `callBudget`, never negative.
    public static func budget(elapsedBeforeSteps: Duration) -> Duration {
        max(.zero, min(stepsBudget, callBudget - elapsedBeforeSteps))
    }

    /// A wait step's timeout, cut to what is left of the budget; never under 100 ms.
    public static func waitTimeoutMS(requested: Int, remaining: Duration) -> Int {
        let (seconds, attoseconds) = remaining.components
        let remainingMS = Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
        return max(100, min(requested, remainingMS))
    }

    public enum Kind: Sendable { case click, type, key, scroll, wait }

    /// What a step that ran left behind.
    public struct Outcome: Sendable, Equatable {
        public var deliveryWarning: Bool
        public var unchanged: Bool
        public var retried: Bool
        public var credentialPrompt: Bool
        public var readFailed: Bool
        public var waitedForUser: Bool

        public init(
            deliveryWarning: Bool = false, unchanged: Bool = false, retried: Bool = false,
            credentialPrompt: Bool = false, readFailed: Bool = false, waitedForUser: Bool = false
        ) {
            self.deliveryWarning = deliveryWarning
            self.unchanged = unchanged
            self.retried = retried
            self.credentialPrompt = credentialPrompt
            self.readFailed = readFailed
            self.waitedForUser = waitedForUser
        }
    }

    public enum StopReason: String, Sendable {
        case credentialPrompt = "credential_prompt"
        case readFailed = "read_failed"
        case deliveryWarning = "delivery_warning"
        case retried
        case userActive = "user_active"
        case unchanged
    }

    /// Why the batch stops after this step, nil to go on. In the order of the cases above.
    /// `unchanged` stops only after a click or a scroll: a key or typed text can change nothing a read shows.
    public static func stop(after kind: Kind, outcome: Outcome) -> StopReason? {
        if outcome.credentialPrompt { return .credentialPrompt }
        if outcome.readFailed { return .readFailed }
        if outcome.deliveryWarning { return .deliveryWarning }
        if outcome.retried { return .retried }
        if outcome.waitedForUser { return .userActive }
        if outcome.unchanged, kind == .click || kind == .scroll { return .unchanged }
        return nil
    }

    public enum Found: Equatable, Sendable {
        case one(Int)            // handle
        case none
        case several([Int])      // handles, in read order
        case unsure([Int])       // the read was incomplete: what it did find
    }

    /// `matches`: the elements a query read listed, in read order, with a handle. `parents`:
    /// handle -> handle of its nearest ancestor that has one. Only enabled matches count. When
    /// every one of them is inside one of them (a button and its text child), that outermost one
    /// is taken. `complete` is false when the read was cut short or depth limited.
    public static func resolve(
        matches: [(handle: Int, isEnabled: Bool)], parents: [Int: Int], complete: Bool
    ) -> Found {
        let enabled = matches.filter(\.isEnabled).map(\.handle)
        if enabled.isEmpty { return complete ? .none : .unsure([]) }
        let matched = Set(enabled)
        let outermost = enabled.filter { handle in
            !sequence(first: handle, next: { parents[$0] }).dropFirst().contains(where: matched.contains)
        }
        guard outermost.count == 1 else { return .several(enabled) }
        return complete ? .one(outermost[0]) : .unsure(enabled)
    }
}
