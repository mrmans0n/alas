/// What an action's reply tells an agent that already holds an older picture of the window.
public enum ComputerUseReplyDiff {
    /// One listed element: its ref and a hash of everything the reply says about it.
    public struct Listed: Sendable, Equatable {
        public var ref: String
        public var hash: Int

        public init(ref: String, hash: Int) {
            self.ref = ref
            self.hash = hash
        }
    }

    public struct Changes: Sendable, Equatable {
        /// Indices into the listing, in listing order.
        public var added: [Int]
        public var changed: [Int]
        /// Refs the agent was sent that no longer work, ascending by number.
        public var removed: [String]

        public init(added: [Int], changed: [Int], removed: [String]) {
            self.added = added
            self.changed = changed
            self.removed = removed
        }
    }

    /// How many removed refs weigh as much as one listed element when sizing a diff.
    public static let removedPerElement = 8

    /// The changes to send, or nil to send the listing whole: when the agent was sent nothing
    /// (`sent` is empty), when nothing is listed (an empty list says so plainly and is no
    /// longer), or when the changes are more than half the listing and save little.
    /// `sent`: ref -> hash of the element as last sent. `valid`: refs that still work.
    public static func changes(listing: [Listed], sent: [String: Int], valid: Set<String>) -> Changes? {
        guard !sent.isEmpty, !listing.isEmpty else { return nil }
        var changes = Changes(added: [], changed: [], removed: [])
        for (index, element) in listing.enumerated() {
            guard let hash = sent[element.ref] else {
                changes.added.append(index)
                continue
            }
            if hash != element.hash { changes.changed.append(index) }
        }
        // A listed ref is one the reply itself hands the agent, so it is never also reported gone.
        let listed = Set(listing.map(\.ref))
        changes.removed = sent.keys
            .filter { !valid.contains($0) && !listed.contains($0) }
            .sorted { (number(of: $0), $0) < (number(of: $1), $1) }
        let weight = changes.added.count + changes.changed.count + changes.removed.count / removedPerElement
        return weight > listing.count / 2 ? nil : changes
    }

    /// The agent's picture after a reply about `listing`, whole or as changes: what it was sent
    /// before and still works, with every listed element as it reads now.
    public static func baseline(after listing: [Listed], sent: [String: Int], valid: Set<String>) -> [String: Int] {
        var baseline = sent.filter { valid.contains($0.key) }
        for element in listing { baseline[element.ref] = element.hash }
        return baseline
    }

    /// Refs are `e` plus a number; compared as strings, `e10` would sort before `e2`.
    private static func number(of ref: String) -> Int {
        let digits = ref.dropFirst()
        guard ref.hasPrefix("e"), digits.allSatisfy(\.isNumber), let number = Int(digits) else { return .max }
        return number
    }
}
