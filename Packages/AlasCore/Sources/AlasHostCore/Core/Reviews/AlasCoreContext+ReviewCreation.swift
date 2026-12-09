import Foundation
import AlasModel
import AlasPlatform
import AlasIntegrations
import AlasAgentKit

/// The Create PR editor, run on the host for a peer, through the host's own
/// code host login, as the local editor creates the request.
extension AlasCoreContext {
    nonisolated static let reviewDraftMoved = "The branch moved since this draft was opened. Reopen it to review the new commits."
    nonisolated static let reviewDraftRebased = "The base branch changed since this draft was opened. Reopen it to review the commits against it."

    /// The branch's review state and its commits since its base, read again first.
    private func reviewRequestDraftContext(
        of worktree: Worktree
    ) async throws -> (snapshot: ReviewLoopSnapshot, context: ReviewRequestDraftContext) {
        await refreshReviewStatus(worktree.id)
        let loop = reviewLoop(for: worktree, baseBranch: environment.configuration().worktrees.baseBranch)
        guard let snapshot = loop.snapshot else { throw HostError.failed(message: "Review state is still loading.") }
        let git = AlasPlatform.GitService()
        // The ref the drawer counted the commits ahead against, remote first,
        // so a base with no local branch lists them too.
        let baseBranch = snapshot.local.baseBranch
        let baseRef = try await git.resolveBaseRef(worktreePath: worktree.path, baseBranch: baseBranch)?.baseRef ?? baseBranch
        return (snapshot, try await git.reviewRequestDraftContext(worktreePath: worktree.path, baseRef: baseRef))
    }

    /// A title and description for the branch's request, written by the AI
    /// tool Settings → Changes picks, from the same commits and diff the local
    /// editor's Generate sends it.
    func writeReviewRequestMessage(in worktree: Worktree) async throws -> ReviewRequestDraft.GeneratedMessage {
        let config = environment.configuration().changes
        guard let agent = RepositoryAgentSelectionPolicy.selection(
            selectedID: config.aiToolId,
            availability: await environment.agentAvailability(in: worktree, core: self),
            where: \.supportsTerminal
        ).agent else {
            throw HostError.failed(message: "Pick an AI tool in Alas Settings → Changes.")
        }
        let (snapshot, context) = try await reviewRequestDraftContext(of: worktree)
        let payload = ReviewRequestContextBuilder.build(
            provider: snapshot.remote?.kind.displayName ?? "",
            repository: snapshot.remote?.repositorySlug ?? "",
            branch: snapshot.local.branchName,
            base: snapshot.local.baseBranch,
            hasUncommittedChanges: context.hasUncommittedChanges,
            commitSubjects: context.commitSubjects,
            diff: context.diff
        )
        let message: ReviewRequestDraft.GeneratedMessage
        do {
            let raw = try await AgentRunner.runPromptRaw(
                agent: agent, input: payload, prompt: config.reviewRequestPrompt,
                target: executionTarget(of: worktree), workingDirectory: worktree.path.path
            )
            message = try ReviewRequestDraft.parseGeneratedMessage(raw)
        } catch {
            throw HostError.failed(message: error.localizedDescription)
        }
        guard !message.title.isEmpty else { throw HostError.failed(message: "\(agent.displayName) didn't write a title.") }
        return message
    }

    /// The branch's commits since its base, read again first, as the editor opens on them.
    func reviewRequestDraft(of worktree: Worktree) async throws -> HostReviewRequestDraft {
        let (snapshot, context) = try await reviewRequestDraftContext(of: worktree)
        let baseBranch = snapshot.local.baseBranch
        return HostReviewRequestDraft(
            baseBranch: baseBranch, headSHA: context.headSHA, commitSubjects: context.commitSubjects,
            singleCommitBody: context.singleCommitBody, hasUncommittedChanges: context.hasUncommittedChanges,
            mergeBaseSHA: context.mergeBaseSHA
        )
    }

    /// Opens `worktree`'s pull or merge request, read again first, and only
    /// while the editor's checks pass and HEAD and the base are still the
    /// drafted `headSHA` and `baseBranch`.
    func createReviewRequest(
        in worktree: Worktree, title: String, body: String, isDraft: Bool, headSHA: String, baseBranch: String
    ) async throws -> URL {
        await refreshReviewStatus(worktree.id)
        let loop = reviewLoop(for: worktree, baseBranch: environment.configuration().worktrees.baseBranch)
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let blocker = Self.reviewCreationBlocker(loop.snapshot, title: title, body: body, headSHA: headSHA, baseBranch: baseBranch) {
            throw HostError.failed(message: blocker)
        }
        guard let snapshot = loop.snapshot, let remote = snapshot.remote else {
            throw HostError.failed(message: "Review state is still loading.")
        }
        // The snapshot's HEAD was read before the provider refresh, which can
        // take a while; the branch is read from git once more, as Merge does.
        guard (try? await AlasPlatform.GitService().revParseHEAD(worktreePath: worktree.path)) == headSHA else {
            throw HostError.failed(message: Self.reviewDraftMoved)
        }
        let url: URL
        do {
            url = try await loop.createReviewRequest(snapshot: snapshot, title: title, body: body, isDraft: isDraft)
        } catch let error as CodeHostProviderError {
            throw HostError.failed(message: Self.prProviderErrorMessage(error, kind: remote.kind))
        }
        await refreshReviewStatus(worktree.id)
        return url
    }

    /// Why the editor cannot create the request now: its own checks, or a HEAD
    /// or base other than the ones the peer drafted on.
    static func reviewCreationBlocker(
        _ snapshot: ReviewLoopSnapshot?, title: String, body: String, headSHA: String, baseBranch: String
    ) -> String? {
        if let message = ReviewRequestDraft.validationMessage(for: .init(title: title, body: body, snapshot: snapshot)) {
            return message
        }
        guard snapshot?.local.headSHA == headSHA else { return reviewDraftMoved }
        return snapshot?.local.baseBranch == baseBranch ? nil : reviewDraftRebased
    }
}
