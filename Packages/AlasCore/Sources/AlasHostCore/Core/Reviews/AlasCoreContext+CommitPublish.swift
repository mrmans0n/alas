import Foundation
import AlasModel
import AlasPlatform
import AlasIntegrations
import AlasFeatures

/// The commit editor's Commit & push for a peer: the local draft commit's
/// publish, run on the host through its own code host login.
extension AlasCoreContext {
    nonisolated static let publishHeadMoved = "The branch moved since the commit editor read it. Close it and commit again."

    /// Commits the staged changes, pushes the branch and, when it has no
    /// request yet, opens one titled and described from the commit, as the
    /// local Commit & PR does; answered with that request's URL. Refused when
    /// the local editor would disable its publish, or when HEAD is no longer
    /// `headSHA`, the one the peer saw. Runs in the project's mutation gate,
    /// as the host's other git changes do. A step that fails after the
    /// commit leaves it committed: the push and the request can be run again
    /// from the review drawer.
    func publishCommit(
        in worktree: Worktree, branch: String, subject: String, body: String, amend: Bool, isDraft: Bool, headSHA: String
    ) async throws -> URL? {
        guard !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HostError.invalidRequest(reason: "A commit needs a subject.")
        }
        await refreshReviewStatus(worktree.id)
        let loop = reviewLoop(for: worktree, baseBranch: environment.configuration().worktrees.baseBranch)
        defer { Task { _ = await refreshFollowedReviewStatus(worktree.id) } }
        return try await ProjectMutationGate.shared.withMutation(projectID: worktree.projectId) { @MainActor [self] in
            let listed = try await listedForGitChange(worktree, branch: branch)
            let git = GitService()
            if try await git.mergeState(worktreePath: listed.path) != nil {
                throw HostError.failed(message: "A rebase, merge, cherry-pick or revert is in progress; finish or abort it first.")
            }
            if !amend, try await Process.git(["diff", "--cached", "--quiet"], cwd: listed.path).exitCode == 0 {
                throw HostError.failed(message: "Nothing is staged to commit.")
            }
            guard let snapshot = loop.snapshot else { throw HostError.failed(message: "Review state is still loading.") }
            guard snapshot.local.headSHA == headSHA else { throw HostError.failed(message: Self.publishHeadMoved) }
            var amendProbe = CommitPublishAmendProbe.notPublished
            if amend {
                do {
                    amendProbe = CommitPublishAmendProbe(try await git.headPublicationState(worktreePath: listed.path))
                } catch {
                    amendProbe = .failed(error.localizedDescription)
                }
            }
            guard let availability = CommitPublishAvailability.review(
                snapshot: snapshot, currentBranch: branch, amend: amend, amendProbe: amendProbe
            ) else { throw HostError.failed(message: "No supported review host.") }
            if let reason = availability.disabledReason { throw HostError.failed(message: reason) }

            let operations = CommitPublishOperations.live(
                worktreePath: listed.path, reviewLoop: loop, comparisonBase: nil,
                syncGG: { _ in throw HostError.failed(message: "A gg stack syncs from its stack drawer.") },
                refreshAfterCompletion: { [self] in await refreshReviewStatus(listed.id) }
            )
            let session = CommitPublishSession(checkpoint: nil, onCheckpointChange: { _ in }, onCompletion: { _ in })
            await session.run(subject: subject, body: body, amend: amend, operations: operations) {
                let target = try await CommitPublishReviewTarget.capture(
                    snapshot: snapshot, createAsDraft: isDraft,
                    runGit: { try await Process.git($0, cwd: listed.path) }
                )
                return .review(target)
            }?.value
            if let error = session.lastError {
                throw HostError.failed(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            return loop.snapshot?.reviewRequest?.url
        }
    }
}
