import Foundation

/// What a reviewer reads for a review tab's target.
public struct CodeReviewSubject: Equatable, Sendable {
    /// Where the reviewed code lives, which decides where the reviewer runs.
    public enum Code: Equatable, Sendable {
        /// The worktree's checked-out commit `headSHA`: a scratch checkout of
        /// it for an agent whose read-only mode Alas can't enforce.
        case worktree(headSHA: String)
        /// The working tree, uncommitted and untracked files included.
        case workingTree
        /// The index: staged content, which the working tree may have moved
        /// past. Read from a checkout of an index snapshot.
        case index
        /// A commit the worktree is not at.
        case commit(String)

        /// The worktree's own files are not the reviewed revision.
        public var isElsewhere: Bool {
            switch self {
            case .index, .commit: true
            case .worktree, .workingTree: false
            }
        }
    }

    /// The diff the prompt carries and findings are checked against; local
    /// changes "all" keeps staged and unstaged as sections, as the tab does.
    public var diff: CodeReviewDiff
    /// Compared with a later read to tell a stale result: a head SHA, a
    /// snapshot tree, or a hash of a working tree diff.
    public var revision: String
    /// The line under "What to review", without the round.
    public var description: String
    public var code: Code
    public var namespace: CodeReviewFileNamespace

    public init(diff: CodeReviewDiff, revision: String, description: String, code: Code, namespace: CodeReviewFileNamespace) {
        self.diff = diff
        self.revision = revision
        self.description = description
        self.code = code
        self.namespace = namespace
    }
}

/// Why a subject couldn't be read; the message reads after "Review didn't finish: ".
public struct CodeReviewSubjectError: LocalizedError, Equatable, Sendable {
    public let errorDescription: String?

    public init(_ message: String) {
        errorDescription = message
    }
}
