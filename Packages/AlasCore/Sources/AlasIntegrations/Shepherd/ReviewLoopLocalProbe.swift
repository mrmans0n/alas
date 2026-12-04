import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform

/// Builds the `ReviewLoopLocalState` the review loop needs, for callers that
/// have no Changes pane: the PR shepherd and `pr_status`. `RightPaneState`
/// keeps its own assembly because it shares these probes with the file tree
/// refresh.
public struct ReviewLoopLocalProbe: Sendable {
    public var probe: @Sendable (_ worktreePath: URL, _ baseBranch: String) async throws -> (local: ReviewLoopLocalState, remotes: [GitRemote])

    /// The same state for a local branch that is not checked out, read from
    /// its own ref: its head and how it stands against its upstream, with a
    /// clean tree, since the checkout's edits belong to another branch. Nil
    /// when the repository has no such local branch. A probe without it
    /// can't describe such a branch at all.
    public var branchProbe: (@Sendable (_ worktreePath: URL, _ branch: String, _ baseBranch: String) async throws -> ReviewLoopLocalState?)?

    public init(
        probe: @escaping @Sendable (_ worktreePath: URL, _ baseBranch: String) async throws -> (local: ReviewLoopLocalState, remotes: [GitRemote]),
        branchProbe: (@Sendable (_ worktreePath: URL, _ branch: String, _ baseBranch: String) async throws -> ReviewLoopLocalState?)? = nil
    ) {
        self.probe = probe
        self.branchProbe = branchProbe
    }

    /// The fields `RightPaneState.refreshReviewLoop` fills, from the same
    /// `GitService` probes, without the file tree and stash work the pane
    /// also does. The ahead count uses the review-loop base resolution
    /// (`origin/<base>` first). Unlike the pane, a status or HEAD read that
    /// fails throws, so a broken worktree backs off instead of reading as a
    /// clean, unborn branch. The other probes keep the pane's fallbacks:
    /// `needsPush` true, upstream-ahead 0, no upstream, no remotes.
    public static let live = ReviewLoopLocalProbe(probe: { worktreePath, baseBranch in
        let git = GitService()
        async let status = git.status(worktreePath: worktreePath)
        async let head = git.revParseHEAD(worktreePath: worktreePath)
        async let branch = git.currentBranch(worktreePath: worktreePath)
        async let ahead = git.commitsAhead(at: worktreePath, baseBranch: baseBranch, resolution: .baseOriginFirst)
        async let upstream = git.resolveUpstreamRef(worktreePath: worktreePath)
        async let remotes = git.remotes(worktreePath: worktreePath)
        async let needsPush = git.needsPush(worktreePath: worktreePath)
        async let upstreamAhead = git.upstreamAheadCommitCount(worktreePath: worktreePath)
        let changes = try await status
        let headSHA = try await head
        let resolvedUpstream = try? await upstream
        let local = ReviewLoopLocalState(
            branchName: (try? await branch) ?? "",
            headSHA: headSHA,
            baseBranch: baseBranch,
            hasWorkingTreeChanges: !changes.isEmpty,
            hasStagedChanges: changes.contains { $0.stage == .staged },
            aheadCommitCount: (try? await ahead)?.commits.count ?? 0,
            hasUpstream: resolvedUpstream != nil,
            upstreamRemoteName: resolvedUpstream?.remote,
            upstreamBranchName: resolvedUpstream.map { String($0.ref.dropFirst($0.remote.count + 1)) },
            upstreamAheadCommitCount: (try? await upstreamAhead) ?? 0,
            needsPush: (try? await needsPush) ?? true
        )
        return (local: local, remotes: (try? await remotes) ?? [])
    }, branchProbe: { worktreePath, branch, baseBranch in
        guard let tracking = try await GitService().branchTracking(worktreePath: worktreePath, branch: branch) else {
            return nil
        }
        return ReviewLoopLocalState(
            branchName: branch,
            headSHA: tracking.headSHA,
            baseBranch: baseBranch,
            hasWorkingTreeChanges: false,
            hasStagedChanges: false,
            // Read only to offer creating a request, and this branch has one.
            aheadCommitCount: 0,
            hasUpstream: tracking.upstream != nil,
            upstreamRemoteName: tracking.upstream?.remote,
            upstreamBranchName: tracking.upstream.map { String($0.ref.dropFirst($0.remote.count + 1)) },
            upstreamAheadCommitCount: tracking.upstreamAheadCommitCount,
            needsPush: tracking.needsPush
        )
    })
}
