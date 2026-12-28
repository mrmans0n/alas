import Foundation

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
        case noMatch
        case several([Int])      // handles, in read order
        case unsure([Int])       // the read was incomplete: what it did find
    }

    /// An element of the window's read, as a `find` looks at it.
    public struct FindCandidate: Sendable, Equatable {
        public var handle: Int
        /// 0 for the window's root element.
        public var depth: Int
        public var role: String
        public var isEnabled: Bool
        public var title: String?
        public var description: String?
        public var value: String?

        public init(
            handle: Int, depth: Int, role: String, isEnabled: Bool,
            title: String? = nil, description: String? = nil, value: String? = nil
        ) {
            self.handle = handle
            self.depth = depth
            self.role = role
            self.isEnabled = isEnabled
            self.title = title
            self.description = description
            self.value = value
        }
    }

    /// Roles a `find` never names: an input there goes to whatever is at their middle.
    public static let findContainerRoles = ComputerUseClickTarget.stopRoles.union([
        "AXGroup", "AXRadioGroup", "AXMenu", "AXMenuBar",
    ])
    /// The only roles a type step's `find` names: text sent at anything else, such as the label
    /// beside an untitled field, goes to whatever has focus.
    public static let findTextEntryRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    private static let labelRoles: Set<String> = ["AXStaticText", "AXImage"]

    /// The one enabled element `text` names among `elements`, a window's read in read order.
    /// `parents`: handle -> handle of its nearest ancestor that has one. `complete` is false when
    /// the read was cut short or depth limited. `typing`: for a type step.
    ///
    /// The text is looked for in titles, descriptions and values (a text field's value aside),
    /// case-insensitively, and an element that is exactly the text hides the ones that only
    /// contain it. A disabled element
    /// takes part until the end, so it leaves no match rather than passing the input on to its
    /// label or to a partial match.
    public static func resolve(
        find text: String, among elements: [FindCandidate], parents: [Int: Int], complete: Bool, typing: Bool
    ) -> Found {
        func normalized(_ string: String) -> String {
            string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        // What a text field holds is its content, not its name: a document that has the word in
        // it is not the button of that name.
        func fields(_ element: FindCandidate) -> [String] {
            let value = findTextEntryRoles.contains(element.role) ? nil : element.value
            return [element.title, element.description, value].compactMap { $0 }
        }
        let needle = text.lowercased()
        var matches = elements.filter { element in
            element.depth > 0 && !findContainerRoles.contains(element.role)
                && (!typing || findTextEntryRoles.contains(element.role))
                && fields(element).contains { $0.lowercased().contains(needle) }
        }
        // A label stands for the control it is in.
        let matched = Set(matches.map(\.handle))
        matches.removeAll { element in
            guard labelRoles.contains(element.role), let parent = parents[element.handle] else { return false }
            return matched.contains(parent) || parents[parent].map(matched.contains) == true
        }
        let exact = matches.filter { fields($0).contains { normalized($0) == normalized(text) } }
        if !exact.isEmpty { matches = exact }
        let enabled = matches.filter(\.isEnabled).map(\.handle)
        switch enabled.count {
        case 0: return complete ? .noMatch : .unsure([])
        case 1: return complete ? .one(enabled[0]) : .unsure(enabled)
        default: return .several(enabled)
        }
    }
}
