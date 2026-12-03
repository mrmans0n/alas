import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasAgents
import AlasIntegrations
import AlasACP

extension AlasCoreContext {
    /// How long one reviewer turn may run.
    static let codeReviewTimeoutMinutes = 20

    /// One reviewer turn, Ship's or a review tab's.
    struct CodeReviewTurnRequest {
        let worktreeID: String
        let checkoutKey: ReviewCheckoutKey
        /// A real session for Ship; `review-tab:<id>` for a tab, which keeps
        /// the reviewer an ephemeral session no ACP session owns.
        let parentSessionID: String
        let title: String
        let reviewer: ResolvedReviewer
        let reuseSessionID: String?
        let code: CodeReviewSubject.Code
        let prompt: String
        let sessionStarted: @MainActor @Sendable (String) -> Void
    }

    /// Runs the turn where `CodeReviewPlacement` says: the worktree, a
    /// scratch checkout of a commit, or one of the working tree's snapshot.
    func runCodeReviewTurn(_ request: CodeReviewTurnRequest) async -> CodeReviewTurnOutcome {
        guard let worktree = worktree(withId: request.worktreeID), let manager = orchestrationManager(for: worktree) else {
            return .failed(sessionID: nil, reason: "the worktree is gone")
        }
        let agentID = request.reviewer.agentID
        let agent = environment.agent(id: agentID)?.displayName ?? agentID
        let repository = URL(fileURLWithPath: manager.worktreePath)
        let placement = CodeReviewPlacement.decide(
            request.code,
            enforcesReadOnly: ACPSideQuestionSupportPolicy.enforcesReadOnly(agentId: agentID),
            isRemote: manager.executionRemoteHost != nil
        )
        var workingDirectory: String?
        do {
            switch placement {
            case .worktree:
                break
            case .refused:
                return .failed(sessionID: nil, reason: "\(agent) can't review an SSH worktree; pick Claude Code or Codex")
            case let .checkout(sha):
                // A round stopped while it waited must not touch the checkout a newer round may use.
                guard !Task.isCancelled else { return .failed(sessionID: nil, reason: "the review was cancelled") }
                workingDirectory = try await reviewCheckouts.prepare(request.checkoutKey, repository: repository, sha: sha).path
            case .checkoutOfWorkingTree, .checkoutOfIndex:
                let tree = placement == .checkoutOfIndex
                    ? try await Self.indexTree(in: repository)
                    : try await GitService().workingTreeSnapshot(worktreePath: repository)
                let sha = try await Self.snapshotCommit(of: tree, in: repository)
                guard !Task.isCancelled else { return .failed(sessionID: nil, reason: "the review was cancelled") }
                workingDirectory = try await reviewCheckouts.prepare(request.checkoutKey, repository: repository, sha: sha).path
            }
        } catch {
            return .failed(sessionID: nil, reason: "couldn't prepare a review checkout: \(error.localizedDescription)")
        }
        guard !Task.isCancelled else { return .failed(sessionID: nil, reason: "the review was cancelled") }
        let outcome = await manager.runReviewTurn(ACPReviewTurnRequest(
            parentSessionID: request.parentSessionID,
            reuseSessionID: request.reuseSessionID,
            agentID: agentID,
            modelID: request.reviewer.modelID,
            title: request.title,
            prompt: request.prompt,
            timeout: .seconds(Self.codeReviewTimeoutMinutes * 60),
            workingDirectory: workingDirectory,
            onSessionReady: request.sessionStarted
        ))
        switch outcome {
        case let .finished(sessionID, finalText):
            return .finished(sessionID: sessionID, finalText: finalText)
        case let .failed(sessionID, failure):
            return .failed(sessionID: sessionID, reason: Self.codeReviewFailureReason(failure, agent: agent))
        }
    }

    /// The index as a tree: staged content, whatever the working tree holds.
    private static func indexTree(in repository: URL) async throws -> String {
        let result = try await Process.git(["write-tree"], cwd: repository)
        try GitService.assertSuccess(result, op: "write-tree")
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A dangling commit of `tree`, for a scratch checkout. Nothing in the
    /// worktree or its refs changes.
    private static func snapshotCommit(of tree: String, in repository: URL) async throws -> String {
        let parents = try await GitService().hasHead(worktreePath: repository) ? ["-p", "HEAD"] : []
        let result = try await Process.git(
            ["-c", "user.name=Alas", "-c", "user.email=alas@localhost", "commit-tree", tree] + parents + ["-m", "Alas review snapshot"],
            cwd: repository
        )
        try GitService.assertSuccess(result, op: "commit-tree")
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reads after "Review didn't finish: ".
    private static func codeReviewFailureReason(_ failure: ACPReviewTurnFailure, agent: String) -> String {
        switch failure {
        case let .attachFailed(reason): "\(agent) couldn't start: \(reason)"
        case .cannotRunReadOnly: "\(agent) can't run read-only"
        case .notAccepted: "\(agent) didn't take the review prompt"
        case .timedOut: "the review ran past \(codeReviewTimeoutMinutes) minutes"
        case let .turnFailed(reason): reason
        }
    }
}
