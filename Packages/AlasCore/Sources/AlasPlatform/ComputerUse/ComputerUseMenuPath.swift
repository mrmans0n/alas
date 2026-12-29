import Foundation

/// Naming menu items by their titles, for `computer_menu`.
public enum ComputerUseMenuPath {
    public static let maxTitles = 7
    /// Candidates and paths an error message names at most.
    public static let maxListed = 12

    /// Lowercased, whitespace-trimmed, a trailing "..." written "…". Titles equal so are the same
    /// title; "Run" and "Run…" are not.
    public static func normalized(_ title: String) -> String {
        let title = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return title.hasSuffix("...") ? title.dropLast(3) + "…" : title
    }

    /// `normalized` with one trailing "…" dropped (then trimmed again).
    public static func folded(_ title: String) -> String {
        let title = normalized(title)
        return title.hasSuffix("…") ? title.dropLast().trimmingCharacters(in: .whitespacesAndNewlines) : title
    }

    public enum Match: Equatable, Sendable {
        case one(Int)
        case several([Int])
        /// No title is equal; `containing` are those the folded text is a substring of.
        case none(containing: [Int])
    }

    /// Titles equal but for case and whitespace win; only without one does the ellipsis not count,
    /// so "Run" and "Run…" side by side are each named by their own title.
    public static func match(_ title: String, among titles: [String]) -> Match {
        let wanted = folded(title)
        // A bare ellipsis folds to nothing, which would equal every separator.
        guard !wanted.isEmpty else { return .none(containing: []) }
        let exact = normalized(title)
        let candidates = titles.map(folded)
        var equal = titles.indices.filter { normalized(titles[$0]) == exact }
        if equal.isEmpty { equal = candidates.indices.filter { candidates[$0] == wanted } }
        switch equal.count {
        case 0: return .none(containing: candidates.indices.filter { candidates[$0].contains(wanted) })
        case 1: return .one(equal[0])
        default: return .several(equal)
        }
    }

    /// An item found by a one-title search of every menu.
    public struct Found: Equatable, Sendable {
        public var path: [String]
        public var isEnabled: Bool
        public var hasSubmenu: Bool

        public init(path: [String], isEnabled: Bool, hasSubmenu: Bool) {
            self.path = path
            self.isEnabled = isEnabled
            self.hasSubmenu = hasSubmenu
        }
    }

    /// The index of the item a lone title names, among every item whose folded title equals it or
    /// contains it (`match`). Submenu holders never win: they are reported as a menu only when
    /// every equal item is one. Among the rest the title names the only enabled one. An app whose
    /// window isn't key may read items as disabled that aren't: without `enabledIsReliable` two or
    /// more are ambiguous whatever their flags say, since the one meant may be one that reads disabled.
    public static func choose(
        _ title: String, among items: [Found], enabledIsReliable: Bool
    ) -> Result<Int, Failure> {
        let found = match(title, among: items.map { $0.path.last ?? "" })
        let equal: [Int]
        switch found {
        case .one(let index): equal = [index]
        case .several(let indices): equal = indices
        case .none(let containing):
            return .failure(.notFound(title: title, under: nil, near: containing.map { items[$0].path }))
        }
        let plain = equal.filter { !items[$0].hasSubmenu }
        guard let first = plain.first else { return .failure(.isMenu(path: items[equal[0]].path)) }
        let enabled = plain.filter { items[$0].isEnabled }
        let candidates = enabledIsReliable ? enabled : plain
        if candidates.count > 1 {
            return .failure(.ambiguous(title: title, paths: candidates.map { items[$0].path }))
        }
        guard let only = enabled.first else { return .failure(.disabled(path: items[first].path)) }
        return .success(only)
    }

    public enum Failure: Error, Equatable, Sendable {
        /// `under` is empty for the menu bar; nil for a one-title search of every menu.
        case notFound(title: String, under: [String]?, near: [[String]])
        case ambiguous(title: String, paths: [[String]])
        case disabled(path: [String])
        /// `path` names a menu where an item was asked for.
        case isMenu(path: [String])
        /// `path` names an item where a menu was asked for (a list).
        case notMenu(path: [String])
        /// The walk hit its item limit or deadline before a one-title search finished.
        case tooLarge

        public var message: String {
            switch self {
            case .notFound(let title, let under, let near):
                let place = switch under {
                case nil: "in any menu"
                case let under? where under.isEmpty: "in the menu bar"
                case let under?: "under \(Self.joined(under))"
                }
                let notFound = "No menu item titled \"\(title)\" \(place)."
                if !near.isEmpty { return "\(notFound) Close titles: \(Self.listed(near))." }
                if let under, !under.isEmpty { return "\(notFound) List that level with list: \(under)." }
                return "\(notFound) List the menu bar with list: [], then a menu by its title."
            case .ambiguous(let title, let paths):
                return "Several menu items are titled \"\(title)\": \(Self.listed(paths)). "
                    + "Give the full path; items that share a full path cannot be told apart by title."
            case .disabled(let path):
                return "The menu item \(Self.joined(path)) is disabled."
            case .isMenu(let path):
                return "\(Self.joined(path)) is a menu, not an item. See its items with list: \(path)."
            case .notMenu(let path):
                return "\(Self.joined(path)) is an item, not a menu. Press it with path: \(path)."
            case .tooLarge:
                return "The menus are too large to search for one title. Give the full path, such as path: [\"File\", \"Save\"]."
            }
        }

        private static func joined(_ path: [String]) -> String { path.joined(separator: " > ") }

        private static func listed(_ paths: [[String]]) -> String {
            let shown = paths.prefix(maxListed).map(joined).joined(separator: "; ")
            return paths.count > maxListed ? "\(shown); and \(paths.count - maxListed) more" : shown
        }
    }
}

/// One item of a listed menu level.
public struct ComputerUseMenuEntry: Equatable, Sendable {
    public var title: String
    public var shortcut: String?
    public var isEnabled: Bool
    public var isChecked: Bool
    public var hasSubmenu: Bool

    public init(
        title: String, shortcut: String? = nil, isEnabled: Bool = true, isChecked: Bool = false,
        hasSubmenu: Bool = false
    ) {
        self.title = title
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.isChecked = isChecked
        self.hasSubmenu = hasSubmenu
    }

    /// `title`, and only when they apply `shortcut`, `disabled: true`, `checked: true`, `submenu: true`.
    public var object: [String: Any] {
        var object: [String: Any] = ["title": title]
        if let shortcut { object["shortcut"] = shortcut }
        if !isEnabled { object["disabled"] = true }
        if isChecked { object["checked"] = true }
        if hasSubmenu { object["submenu"] = true }
        return object
    }
}
