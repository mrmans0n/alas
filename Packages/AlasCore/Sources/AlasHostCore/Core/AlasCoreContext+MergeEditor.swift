import Foundation
import AlasModel
import AlasPlatform
import AlasAgentKit
import AlasHighlight

/// The merge editor for a peer: a conflicted file read and resolved on the
/// host, as the local editor reads and resolves it.
extension AlasCoreContext {
    nonisolated static let mergeEditorRemoteRefusal = "The host does not merge files of remote projects."
    nonisolated static let mergeEditorSymlinkRefusal = "A symbolic link can't be merged here. Use ours or Use theirs in the Conflicts list."

    /// `path`'s three sides and merged text; nil once it is no longer conflicted.
    /// Only a worktree on this machine: the editor reads and writes its files here.
    func conflictedFile(_ path: String, in worktree: Worktree) async throws -> ConflictedFile? {
        guard !worktree.path.isRemoteAlasPath else {
            throw HostError.invalidRequest(reason: Self.mergeEditorRemoteRefusal)
        }
        try await Self.refuseOutside([path], of: worktree.path)
        // The merged buffer is read through the file: a symlink would hand over wherever it points.
        var status = stat()
        if lstat(worktree.path.appendingPathComponent(path).path, &status) == 0, status.st_mode & S_IFMT == S_IFLNK {
            throw HostError.invalidRequest(reason: Self.mergeEditorSymlinkRefusal)
        }
        do {
            return try await GitService().conflictedFile(worktreePath: worktree.path, relativePath: path)
        } catch ConflictedFileError.notConflicted {
            return nil
        } catch {
            throw HostError.failed(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Writes `content` over `path` and stages it, as the local Mark
    /// Resolved does, while it is still conflicted. Nothing is written over a
    /// binary file or a deleted side: writing would undo the side kept. The
    /// check, write and stage run in the project's mutation gate, as the
    /// host's other conflict changes do, so an abort or Use ours from another
    /// client can't land between them.
    func resolveConflict(_ path: String, content: String?, in worktree: Worktree) async throws {
        guard !worktree.path.isRemoteAlasPath else {
            throw HostError.invalidRequest(reason: Self.mergeEditorRemoteRefusal)
        }
        try await changeListedFiles(in: worktree) { [self] listed in
            guard let file = try await conflictedFile(path, in: listed) else {
                throw HostError.failed(message: "\(path) is no longer conflicted.")
            }
            let absolute = listed.path.appendingPathComponent(path)
            if let content, !file.isBinary, FileManager.default.fileExists(atPath: absolute.path) {
                do {
                    try content.write(to: absolute, atomically: true, encoding: .utf8)
                } catch {
                    throw HostError.failed(message: error.localizedDescription)
                }
            }
            do {
                // A literal pathspec, as the host's other conflict changes stage: `[x].txt` must not stage `x.txt`.
                try await Process.$gitLiteralPathspecs.withValue(true) {
                    try await GitService().markResolved(worktreePath: listed.path, relativePath: path)
                }
            } catch {
                throw HostError.failed(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// The merge editor's Ask Agent for a peer: the AI tool Settings → Changes
    /// picks proposes the whole file, in the worktree, from the host's own
    /// read of its sides and `merged`, the peer's result so far, with the
    /// prompt the local editor sends. Nothing is written: the peer reviews
    /// the proposal and applies it to its result.
    func proposeConflictResolution(_ path: String, merged: String, in worktree: Worktree) async throws -> String {
        guard let file = try await conflictedFile(path, in: worktree) else {
            throw HostError.failed(message: "\(path) is no longer conflicted.")
        }
        guard !file.isBinary else {
            throw HostError.invalidRequest(reason: "An agent can't merge a binary file.")
        }
        let config = environment.configuration().changes
        guard let agent = RepositoryAgentSelectionPolicy.selection(
            selectedID: config.aiToolId,
            availability: await environment.agentAvailability(in: worktree, core: self),
            where: \.supportsTerminal
        ).agent else {
            throw HostError.failed(message: "Pick an AI tool in Alas Settings → Changes.")
        }
        let language = LanguageRegistry.highlighterExtension(forPath: path)
        do {
            return try await MergeAgent.resolveFile(
                agent: agent,
                template: config.mergeSingleResolvePrompt,
                filePath: path,
                local: file.local ?? "",
                base: file.base,
                remote: file.remote ?? "",
                mergedWithMarkers: merged,
                language: language.isEmpty ? nil : language,
                target: executionTarget(of: worktree),
                workingDirectory: worktree.path.path
            )
        } catch {
            throw HostError.failed(message: error.localizedDescription)
        }
    }

    nonisolated static let resolveAllRunning = "The agent is already resolving this worktree's conflicts."
    nonisolated static let resolveAllNeedsBypassAgent =
        "Pick an AI tool in Alas Settings → Changes that supports non-interactive permission bypass (e.g. Claude, Codex, Cursor)."

    /// The Conflicts list's Resolve all with agent for a peer: the AI tool
    /// Settings → Changes picks resolves and stages every conflicted file in
    /// the worktree, with the host's bulk resolve prompt, as the local button
    /// runs it; answered with what the agent printed. Refused when the
    /// worktree moved off `branch` or has no conflicts. `cancelResolveAllConflicts`
    /// stops it, its checks included.
    func resolveAllConflicts(in worktree: Worktree, branch: String) async throws -> String {
        guard !worktree.path.isRemoteAlasPath else {
            throw HostError.invalidRequest(reason: Self.mergeEditorRemoteRefusal)
        }
        guard bulkConflictResolves[worktree.id] == nil else { throw HostError.failed(message: Self.resolveAllRunning) }
        // Registered before its first suspension, so a Cancel sent while it
        // waits on the project's gate or its checks stops it before the agent starts.
        let task = Task { try await runResolveAllConflicts(in: worktree, branch: branch) }
        bulkConflictResolves[worktree.id] = task
        defer { bulkConflictResolves[worktree.id] = nil }
        do {
            return try await task.value
        } catch {
            if task.isCancelled || error is CancellationError { throw HostError.failed(message: "Stopped.") }
            throw error
        }
    }

    private func runResolveAllConflicts(in worktree: Worktree, branch: String) async throws -> String {
        // Checked as the host's other file changes are, under the project's gate: listed,
        // idle, and no checkpoint restore running or interrupted. Run once before the
        // agent starts, as the local button checks; the gate isn't held for its run.
        let listed = try await changeListedFiles(in: worktree) { listed in
            let changed = HostError.failed(message: "The worktree changed since it was listed.")
            guard listed.branch == branch else { throw changed }
            // A headless host watches no HEAD, so the listing can lag a checkout
            // made on the host: git has the last word, as for the other git changes.
            let git = GitService()
            let head = try await git.currentBranch(worktreePath: listed.path)
            if (head.isEmpty ? "(detached)" : head) != branch {
                // A rebase stopped on conflicts is detached while the listing still names its branch.
                guard head.isEmpty, case .rebase(let plan)? = try await git.mergeState(worktreePath: listed.path),
                      plan.sourceBranch == branch
                else { throw changed }
            }
            return listed
        }
        let unmerged = try await Process.git(["diff", "--name-only", "--diff-filter=U"], cwd: listed.path)
        guard !unmerged.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HostError.failed(message: "There are no conflicts to resolve.")
        }
        let config = environment.configuration().changes
        guard let agent = RepositoryAgentSelectionPolicy.selection(
            selectedID: config.aiToolId,
            availability: await environment.agentAvailability(in: listed, core: self),
            // As the local button: the agent runs with no TTY to answer write
            // approvals, so it must be able to bypass them.
            where: { $0.supportsTerminal && $0.bypassPermissionsFlag != nil }
        ).agent else {
            throw HostError.failed(message: Self.resolveAllNeedsBypassAgent)
        }
        // Shutdown, archive and delete cancel the agents they find running, and a
        // checkpoint restore waits for them; one that starts after them would
        // outlive the host or the checkout, or write under the restore.
        try Task.checkCancellation()
        try refuseIfStopping()
        guard isWorktreeIdle(listed), !projects.isWorktreeHidden(projectId: listed.projectId, path: listed.path) else {
            throw WorktreeBusyError()
        }
        guard !isHeldByCheckpointRestore(.worktree(listed.id)) else {
            throw HostError.failed(message: "A checkpoint restore is running on the host; try again once it finishes.")
        }
        do {
            return try await MergeAgent.resolveAllInWorkspace(
                agent: agent, prompt: config.mergeBulkResolvePrompt, worktreePath: listed.path, target: executionTarget(of: listed)
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HostError.failed(message: error.localizedDescription)
        }
    }

    /// Stops `worktree`'s Resolve all with agent, if one is running.
    func cancelResolveAllConflicts(in worktree: Worktree) {
        bulkConflictResolves[worktree.id]?.cancel()
    }

    /// Cancels worktree `worktreeID`'s Resolve all with agent and waits for its
    /// agent to exit, before the checkout is archived or deleted.
    func stopResolveAllConflicts(worktreeID: String) async {
        guard let resolve = bulkConflictResolves[worktreeID] else { return }
        resolve.cancel()
        _ = try? await resolve.value
    }
}
