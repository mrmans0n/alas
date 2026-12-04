import Foundation
import AlasModel
import AlasPlatform
import AlasIntegrations

/// The review drawer's Merge and "Rerun failed checks", run on the host for a
/// peer, through the host's own code host login, as the local drawer runs them.
extension AlasCoreContext {
    static let reviewMergeUnavailable = "Merge is no longer available — the review state changed."

    /// Squash-merges `worktree`'s pull request and deletes its branch, as the local Merge does: read
    /// again first, and only while it is still the request and head the peer confirmed, with that head
    /// checked out and nothing uncommitted.
    func mergeReviewRequest(in worktree: Worktree, requestID: String, headSHA: String) async throws -> ReviewMergeOutcome {
        await refreshReviewStatus(worktree.id)
        let loop = reviewLoop(for: worktree, baseBranch: environment.configuration().worktrees.baseBranch)
        guard let snapshot = loop.snapshot,
              Self.canMerge(snapshot, requestID: requestID, headSHA: headSHA)
        else { throw HostError.failed(message: Self.reviewMergeUnavailable) }
        // The refresh can be superseded without publishing, so the head and a clean tree are read
        // from git once more, as the local Merge does.
        let git = AlasPlatform.GitService()
        guard (try? await git.revParseHEAD(worktreePath: worktree.path)) == headSHA,
              (try? await git.status(worktreePath: worktree.path))?.isEmpty == true
        else { throw HostError.failed(message: Self.reviewMergeUnavailable) }
        guard let outcome = await loop.merge(snapshot: snapshot) else {
            throw HostError.failed(message: loop.lastError ?? Self.reviewMergeUnavailable)
        }
        await refreshReviewStatus(worktree.id)
        return outcome
    }

    /// Whether `snapshot` still allows the merge a peer confirmed for `requestID` at `headSHA`.
    static func canMerge(_ snapshot: ReviewLoopSnapshot, requestID: String, headSHA: String) -> Bool {
        guard let request = snapshot.reviewRequest else { return false }
        return ReviewReadinessModel.canMergeReviewRequest(snapshot: snapshot)
            && request.id == requestID && request.headSHA == headSHA
            && snapshot.local.headSHA == headSHA && !snapshot.local.hasWorkingTreeChanges
    }

    /// Reruns the failed checks of `worktree`'s branch, as read again first.
    func rerunFailedChecks(in worktree: Worktree) async throws {
        await refreshReviewStatus(worktree.id)
        let loop = reviewLoop(for: worktree, baseBranch: environment.configuration().worktrees.baseBranch)
        guard let snapshot = loop.snapshot else {
            throw HostError.failed(message: "The branch's checks could not be read.")
        }
        guard await loop.rerunFailedChecks(snapshot: snapshot) else {
            throw HostError.failed(message: loop.lastError ?? "The failed checks could not be rerun.")
        }
        await refreshReviewStatus(worktree.id)
    }
}
