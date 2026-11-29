import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasAgentKit

extension AlasCoreContext {
    /// A commit message for what is staged in `worktree`, written by the AI
    /// tool Settings → Changes picks, as the Mac's commit tab writes one.
    func writeCommitMessage(in worktree: Worktree) async throws -> GeneratedMessage {
        let config = environment.configuration().changes
        guard let agent = RepositoryAgentSelectionPolicy.selection(
            selectedID: config.aiToolId,
            availability: await environment.agentAvailability(in: worktree, core: self),
            where: \.supportsTerminal
        ).agent else {
            throw HostError.failed(message: "Pick an AI tool in Alas Settings → Changes.")
        }
        let staged = try await Process.git(["diff", "--cached", "--name-only"], cwd: worktree.path)
        guard !staged.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HostError.failed(message: "Nothing is staged.")
        }
        let payload = try await CommitContextBuilder.staged(worktreePath: worktree.path, base: nil, priorMessage: nil)
        let message: GeneratedMessage
        do {
            message = try await AgentRunner.runPrompt(
                agent: agent, input: payload, prompt: config.prompt,
                target: executionTarget(of: worktree), workingDirectory: worktree.path.path
            )
        } catch {
            throw HostError.failed(message: error.localizedDescription)
        }
        guard !message.subject.isEmpty else { throw HostError.failed(message: "\(agent.displayName) didn't write a message.") }
        return message
    }
}
