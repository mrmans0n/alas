import Foundation

/// One agent's Model Curation: the models pickers list first, in the user's
/// order, the ones they leave out, and the one new sessions start on. Keys
/// are Model Keys (see
/// `ModelCuration.key`). A key is never both pinned and hidden. The key
/// lists are arrays used as sets, so `app.json` keeps a stable order.
public struct AgentModelCuration: Codable, Equatable, Sendable {
    /// What happens to a model the agent starts listing later.
    public enum NewModels: String, Codable, Sendable, CaseIterable {
        case show, hide
    }

    public enum Visibility: Codable, Equatable, Sendable {
        /// New models appear. Holds the hidden keys.
        case allExcept(hidden: [String])
        /// New models stay hidden. Holds the shown keys, pins excluded.
        case only(shown: [String])
    }

    /// Model Keys in the user's order.
    public private(set) var pinned: [String]
    public private(set) var visibility: Visibility
    /// The model new sessions start on, ahead of the pins. Nil leaves it to
    /// the first pin.
    public private(set) var defaultModel: String?

    public init(pinned: [String] = [], visibility: Visibility = .allExcept(hidden: []), defaultModel: String? = nil) {
        self.pinned = pinned
        self.visibility = visibility
        self.defaultModel = defaultModel
    }

    /// The Model Keys a new session tries, best first: the default, then the
    /// pins in order.
    public var preferredKeys: [String] {
        guard let defaultModel else { return pinned }
        return [defaultModel] + pinned.filter { $0 != defaultModel }
    }

    /// Sets the model new sessions start on; nil falls back to the first pin.
    /// A hidden model is shown again.
    public mutating func setDefault(_ key: String?, knownKeys: [String]) {
        defaultModel = key
        if let key, isHidden(key) { setHidden(key, false, knownKeys: knownKeys) }
    }

    public var newModels: NewModels {
        if case .only = visibility { return .hide }
        return .show
    }

    /// Nothing pinned, nothing hidden, new models shown: the same as no curation.
    public var isDefault: Bool { self == AgentModelCuration() }

    public func isPinned(_ key: String) -> Bool { pinned.contains(key) }

    public func isHidden(_ key: String) -> Bool {
        if isPinned(key) { return false }
        switch visibility {
        case .allExcept(let hidden): return hidden.contains(key)
        case .only(let shown): return !shown.contains(key)
        }
    }

    /// Whether hiding `key` leaves another of `knownKeys` visible.
    public func canHide(_ key: String, knownKeys: [String]) -> Bool {
        knownKeys.contains { $0 != key && !isHidden($0) }
    }

    public mutating func pin(_ key: String) {
        guard !isPinned(key) else { return }
        pinned.append(key)
        switch visibility {
        case .allExcept(let hidden): visibility = .allExcept(hidden: hidden.filter { $0 != key })
        case .only(let shown): visibility = .only(shown: shown.filter { $0 != key })
        }
    }

    /// The model stays visible.
    public mutating func unpin(_ key: String) {
        guard let index = pinned.firstIndex(of: key) else { return }
        pinned.remove(at: index)
        if case .only(let shown) = visibility {
            visibility = .only(shown: shown + [key])
        }
    }

    /// Moves `key` to the place `destination` holds; the pins between shift by one.
    public mutating func movePin(_ key: String, to destination: String) {
        guard key != destination,
              let from = pinned.firstIndex(of: key),
              let to = pinned.firstIndex(of: destination) else { return }
        pinned.remove(at: from)
        pinned.insert(key, at: to)
    }

    /// Hides or shows `key`. Hiding unpins it and clears it as the default,
    /// and is refused, returning false, when no other of `knownKeys` would
    /// stay visible.
    @discardableResult
    public mutating func setHidden(_ key: String, _ hidden: Bool, knownKeys: [String]) -> Bool {
        if hidden {
            guard canHide(key, knownKeys: knownKeys) else { return false }
            pinned.removeAll { $0 == key }
            if defaultModel == key { defaultModel = nil }
            switch visibility {
            case .allExcept(let keys): visibility = .allExcept(hidden: keys.contains(key) ? keys : keys + [key])
            case .only(let keys): visibility = .only(shown: keys.filter { $0 != key })
            }
        } else {
            switch visibility {
            case .allExcept(let keys): visibility = .allExcept(hidden: keys.filter { $0 != key })
            case .only(let keys):
                if !keys.contains(key), !isPinned(key) { visibility = .only(shown: keys + [key]) }
            }
        }
        return true
    }

    /// Switches policy without changing which of `knownKeys` are visible.
    public mutating func setNewModels(_ policy: NewModels, knownKeys: [String]) {
        guard policy != newModels else { return }
        switch visibility {
        case .allExcept(let hidden):
            visibility = .only(shown: knownKeys.filter { !hidden.contains($0) && !isPinned($0) })
        case .only(let shown):
            visibility = .allExcept(hidden: knownKeys.filter { !shown.contains($0) && !isPinned($0) })
        }
    }

    public mutating func showAll(knownKeys: [String]) {
        switch visibility {
        case .allExcept: visibility = .allExcept(hidden: [])
        case .only: visibility = .only(shown: knownKeys.filter { !isPinned($0) })
        }
    }

    /// Hides every listed model that isn't pinned, the default excepted.
    /// Refused, returning false, when none of `knownKeys` is pinned.
    @discardableResult
    public mutating func hideAllExceptPinned(knownKeys: [String]) -> Bool {
        guard knownKeys.contains(where: isPinned) else { return false }
        switch visibility {
        case .allExcept(let hidden):
            let added = knownKeys.filter { !isPinned($0) && !hidden.contains($0) && $0 != defaultModel }
            visibility = .allExcept(hidden: hidden + added)
        case .only:
            visibility = .only(shown: defaultModel.map { isPinned($0) ? [] : [$0] } ?? [])
        }
        return true
    }
}
