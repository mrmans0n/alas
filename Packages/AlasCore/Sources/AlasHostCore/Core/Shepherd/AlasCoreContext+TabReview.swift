import Foundation
import AlasFoundation
import AlasModel
import AlasFeatures
import AlasIntegrations

/// Agent reviews from review tabs through the host's own pieces: the
/// worktree's session manager for the reviewer, git and the code host for
/// what it reads, and the review stores for its findings.
extension AlasCoreContext {
    func installTabReviewerEffects() {
        tabReviewer.effects = ReviewTabReviewer.Effects(
            context: { [weak self] worktreeID in
                guard let self, let resolved = projectAndWorktree(withWorktreeId: worktreeID) else { return nil }
                return ReviewTabReviewer.Context(
                    worktreePath: resolved.worktree.path,
                    isRemote: resolved.project.host != nil,
                    projectSettings: resolved.project.codeReview
                )
            },
            settings: { [weak self] in
                self?.environment.configuration().changes.codeReview ?? CodeReviewSettings()
            },
            agentLabel: { [weak self] reviewer in
                self?.codeReviewerLabel(reviewer)
            },
            reviewSession: { [weak self] id in
                (try? self?.reviewSessions.load(id: id)) ?? nil
            },
            comments: { [weak self] id in
                (try? self?.reviewComments(id)) ?? []
            },
            subject: { [weak self] target, path in
                guard let self else { throw PRShepherdCLIError(message: "Alas is shutting down") }
                return try await CodeReviewSubjectResolver(providers: codeHostProviders).resolve(target, worktreePath: path)
            },
            revision: { [weak self] target, path in
                guard let self else { throw PRShepherdCLIError(message: "Alas is shutting down") }
                return try await CodeReviewSubjectResolver(providers: codeHostProviders).revision(of: target, worktreePath: path)
            },
            instructions: { path, project in
                try await CodeReviewInstructionsResolver.load(worktreePath: path, projectInstructions: project)
            },
            runReviewer: { [weak self] run in
                await self?.runCodeReviewTurn(CodeReviewTurnRequest(
                    worktreeID: run.worktreeID, checkoutKey: .tab(run.sessionID),
                    parentSessionID: "review-tab:\(run.sessionID.rawValue)", title: "Review",
                    reviewer: run.reviewer, reuseSessionID: run.reuseSessionID, code: run.code,
                    prompt: run.prompt, sessionStarted: run.sessionStarted
                )) ?? .failed(sessionID: nil, reason: "Alas is shutting down")
            },
            discardReviewer: { [weak self] worktreeID, sessionID in
                guard let self, let worktree = worktree(withId: worktreeID) else { return }
                await orchestrationManager(for: worktree)?.discardReviewSession(id: sessionID)
            },
            removeCheckout: { [weak self] id in
                await self?.reviewCheckouts.remove(.tab(id))
            },
            file: { [weak self] filing in
                guard let self else { throw PRShepherdCLIError(message: "Alas is shutting down") }
                guard let session = try reviewSessions.load(id: filing.sessionID) else {
                    throw PRShepherdCLIError(message: "the review session is gone")
                }
                try CodeReviewFiling.file(
                    filing.result, findingIDs: filing.findingIDs, reviewerLabel: filing.reviewerLabel,
                    into: session, namespace: filing.namespace, earlierSessions: [session], marksReviewed: false,
                    drafts: reviewDrafts, sessions: reviewSessions, now: Date()
                )
                reviewCommentsDidChange()
            }
        )
    }
}
