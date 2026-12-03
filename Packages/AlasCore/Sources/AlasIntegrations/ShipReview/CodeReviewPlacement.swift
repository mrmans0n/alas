import Foundation

/// Where a reviewer runs, given where the reviewed code is: an agent whose
/// read-only mode Alas enforces may run in the worktree, any other only in a
/// throwaway checkout, which an SSH worktree can't have.
public enum CodeReviewPlacement: Equatable, Sendable {
    case worktree
    case checkout(sha: String)
    /// A checkout of a commit made from the working tree's snapshot.
    case checkoutOfWorkingTree
    /// A checkout of a commit made from the index.
    case checkoutOfIndex
    case refused

    public static func decide(_ code: CodeReviewSubject.Code, enforcesReadOnly: Bool, isRemote: Bool) -> CodeReviewPlacement {
        switch code {
        case let .worktree(headSHA):
            if enforcesReadOnly { return .worktree }
            return isRemote ? .refused : .checkout(sha: headSHA)
        case .workingTree:
            if enforcesReadOnly { return .worktree }
            return isRemote ? .refused : .checkoutOfWorkingTree
        case let .commit(sha):
            // The worktree isn't at `sha`: every agent needs a checkout, except
            // on SSH, where an enforced agent judges the diff from the worktree.
            if !isRemote { return .checkout(sha: sha) }
            return enforcesReadOnly ? .worktree : .refused
        case .index:
            // Staged content: the working tree may have moved past it.
            if !isRemote { return .checkoutOfIndex }
            return enforcesReadOnly ? .worktree : .refused
        }
    }
}
