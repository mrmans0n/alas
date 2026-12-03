import Foundation

/// Agent review from a review tab: what the tab's header button, status line
/// and verdict banner do, forwarded to `ReviewTabReviewer`.
extension AppState {
    /// What `.sameAsSession` resolves to in a tab, which has no session: the
    /// agent of the worktree's newest session, else the agent a new session
    /// there would start with.
    func tabReviewFallbackAgentID(worktree: Worktree) -> String {
        shepherdSessionCandidates(worktree: worktree).first?.agentId
            ?? defaultAgentID(projectId: worktree.projectId, worktreeRoot: worktree.path)
            ?? ""
    }

    func startTabReview(_ sessionID: ReviewSessionID, worktree: Worktree) {
        core.tabReviewer.review(sessionID, worktreeID: worktree.id, fallbackAgentID: tabReviewFallbackAgentID(worktree: worktree))
    }

    /// Retry from the status line: the reviewer the stopped round resolved,
    /// not whatever `.sameAsSession` would pick now.
    func retryTabReview(_ sessionID: ReviewSessionID) {
        core.tabReviewer.retry(sessionID)
    }

    func stopTabReview(_ sessionID: ReviewSessionID) {
        core.tabReviewer.cancel(sessionID)
    }

    /// Opens the reviewer's ACP session while it is still live.
    func openTabReviewerSession(_ sessionID: ReviewSessionID) {
        guard let record = core.tabReviewer.record(for: sessionID),
              let reviewerID = record.reviewerSessionID,
              let worktree = worktree(withId: record.worktreeID)
        else { return }
        selectWorktree(id: worktree.id)
        Task { @MainActor [weak self] in
            await self?.openExistingACPSession(sessionId: reviewerID, worktree: worktree)
        }
    }
}
