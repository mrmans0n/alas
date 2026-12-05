import Foundation

public struct RemoteWorktreeSummary: Codable, Equatable, Sendable {
    public let projectName: String
    public let worktreeName: String
    public let branch: String
    public let path: String
    public let metricsAvailable: Bool
    public let comparisonRef: String?
    public let commitCount: Int
    public let changedFileCount: Int
    public let addedLines: Int
    public let deletedLines: Int
    public let conflictCount: Int
    /// Ordering inputs for a peer's sidebar, so it can follow the owning
    /// Mac's own worktree ordering. Nil from an older peer that predates them.
    public var isMain: Bool? = nil
    public var createdAt: Double? = nil
    public var lastActivity: Double? = nil
    /// True for a folder project, which has no git and so no Changes. Sent
    /// only when true; nil (git, or an older host) keeps today's behavior.
    public var isFolder: Bool? = nil
    /// The local project a Machine's checkout is listed under; nil for a
    /// project of its own, and from a host before linked projects.
    public var linkedProjectId: String? = nil
    /// The repository's identity, `host/owner/repo` from its git origin, so a
    /// client can group one repository's checkouts across machines. Nil for a
    /// folder, a repository without an origin, and an older host.
    public var repositoryKey: String? = nil
    /// The checkout's lineage marker, which an archive or delete names so a
    /// checkout replaced since is refused. Nil without one and from an older host.
    public var lineageID: String? = nil
    /// What the host's sidebar says under the branch beyond its changes. Nil
    /// with nothing to say, and from an older host.
    public var glance: RemoteWorktreeGlance? = nil
    /// The icon of the project it is listed under, as its host draws it.
    /// Nil from an older host, where a client draws one from the name.
    public var projectIcon: RemoteProjectIcon? = nil

    public init(projectName: String, worktreeName: String, branch: String, path: String, metricsAvailable: Bool, comparisonRef: String?, commitCount: Int, changedFileCount: Int, addedLines: Int, deletedLines: Int, conflictCount: Int, isMain: Bool? = nil, createdAt: Double? = nil, lastActivity: Double? = nil, isFolder: Bool? = nil) {
        self.projectName = projectName
        self.worktreeName = worktreeName
        self.branch = branch
        self.path = path
        self.metricsAvailable = metricsAvailable
        self.comparisonRef = comparisonRef
        self.commitCount = commitCount
        self.changedFileCount = changedFileCount
        self.addedLines = addedLines
        self.deletedLines = deletedLines
        self.conflictCount = conflictCount
        self.isMain = isMain
        self.createdAt = createdAt
        self.lastActivity = lastActivity
        self.isFolder = isFolder
    }
}

extension RemoteWorktreeSummary {
    /// How many of `count` diff marks read as added, the rest as deleted.
    /// A side with any lines keeps at least one mark.
    public func addedMarks(of count: Int = 4) -> Int {
        let total = addedLines + deletedLines
        guard total > 0, count > 0 else { return 0 }
        if deletedLines == 0 { return count }
        if addedLines == 0 { return 0 }
        let share = (Double(addedLines) / Double(total) * Double(count)).rounded()
        return min(count - 1, max(1, Int(share)))
    }
}

/// A worktree's sidebar subtitle on its host, beyond the git metrics: its gg
/// stack, its branch against upstream, what it is for, and its pull request.
public struct RemoteWorktreeGlance: Codable, Equatable, Sendable {
    public struct Stack: Codable, Equatable, Sendable {
        /// Nil while the host has not learned which commits merged.
        public var merged: Int?
        public var total: Int

        public init(merged: Int?, total: Int) {
            self.merged = merged
            self.total = total
        }

        public var text: String { merged.map { "\($0)/\(total)" } ?? "\(total)" }
        public var accessibilityLabel: String {
            let commits = "\(total) commit\(total == 1 ? "" : "s")"
            return merged.map { "gg stack, \($0) of \(commits) merged" } ?? "gg stack, \(commits)"
        }
    }

    public struct Upstream: Codable, Equatable, Sendable {
        public var ahead: Int
        public var behind: Int

        public init(ahead: Int, behind: Int) {
            self.ahead = ahead
            self.behind = behind
        }
    }

    /// The pull request or stack a shepherd watches, worded by the host.
    public struct Shepherd: Codable, Equatable, Sendable {
        /// "#2041", or "4 PRs" for a stack.
        public var number: String
        /// "ready to merge", "agent fixing"; nil while it only waits.
        public var note: String?
        /// Needs the user.
        public var isLoud: Bool
        /// A stack's shepherd, which stands in for the stack count.
        public var replacesStack: Bool

        public init(number: String, note: String?, isLoud: Bool, replacesStack: Bool) {
            self.number = number
            self.note = note
            self.isLoud = isLoud
            self.replacesStack = replacesStack
        }

        public var text: String { [number, note ?? ""].filter { !$0.isEmpty }.joined(separator: " ") }
    }

    public var stack: Stack?
    public var upstream: Upstream?
    /// One line on what the worktree is for, when the host has worked it out.
    public var explanation: String?
    public var shepherd: Shepherd?

    public init(stack: Stack? = nil, upstream: Upstream? = nil, explanation: String? = nil, shepherd: Shepherd? = nil) {
        self.stack = stack
        self.upstream = upstream
        self.explanation = explanation
        self.shepherd = shepherd
    }

    public var isEmpty: Bool { self == RemoteWorktreeGlance() }

    /// The stack count, unless a stack's shepherd already counts it.
    public var shownStack: Stack? { shepherd?.replacesStack == true ? nil : stack }
}

/// A project's icon as its host's sidebar draws it: letters, a symbol, an
/// emoji or an image, on a colour or a gradient.
public struct RemoteProjectIcon: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case letter, symbol, emoji, image
    }

    /// A `Mode` raw value; one this client doesn't know draws the label.
    public var mode: String
    /// "#rrggbb": the fill, or the glyph's tint without a background.
    public var color: String
    /// The letters, which every other mode falls back to.
    public var label: String
    /// An SF Symbol name.
    public var symbol: String?
    public var emoji: String?
    /// Two or three "#rrggbb" stops filling the tile instead of `color`.
    public var gradient: [String]?
    /// down, right, downRight, upRight or radial.
    public var gradientDirection: String?
    /// No fill: the glyph carries the colour.
    public var transparentBackground: Bool?
    /// Names the image by its content, so a client keeps what it has seen.
    public var imageKey: String?
    /// A small PNG of the image. A list sends it once per `imageKey`, on
    /// the first worktree that shows it.
    public var imageData: Data?

    public init(mode: Mode, color: String, label: String, symbol: String? = nil, emoji: String? = nil,
                gradient: [String]? = nil, gradientDirection: String? = nil, transparentBackground: Bool? = nil,
                imageKey: String? = nil, imageData: Data? = nil) {
        self.mode = mode.rawValue
        self.color = color
        self.label = label
        self.symbol = symbol
        self.emoji = emoji
        self.gradient = gradient
        self.gradientDirection = gradientDirection
        self.transparentBackground = transparentBackground
        self.imageKey = imageKey
        self.imageData = imageData
    }

    /// What a client holding `images` draws in the tile.
    public enum Glyph: Equatable, Sendable {
        case label(String)
        case symbol(String)
        case emoji(String)
        case image(Data)
    }

    /// The mode's glyph when the client can draw it, else the letters:
    /// a symbol it lacks, an image it has not been sent, a mode it doesn't know.
    public func glyph(images: [String: Data], hasSymbol: (String) -> Bool) -> Glyph {
        switch Mode(rawValue: mode) {
        case .symbol:
            if let symbol, hasSymbol(symbol) { return .symbol(symbol) }
        case .emoji:
            if let emoji, !emoji.isEmpty { return .emoji(emoji) }
        case .image:
            if let data = imageData ?? imageKey.flatMap({ images[$0] }) { return .image(data) }
        case .letter, nil:
            break
        }
        return .label(label)
    }

    /// Every image the summaries carry, by key, for the ones sent without it.
    public static func images(in summaries: some Sequence<RemoteWorktreeSummary>) -> [String: Data] {
        var images: [String: Data] = [:]
        for icon in summaries.lazy.compactMap(\.projectIcon) {
            if let key = icon.imageKey, let data = icon.imageData { images[key] = data }
        }
        return images
    }
}
