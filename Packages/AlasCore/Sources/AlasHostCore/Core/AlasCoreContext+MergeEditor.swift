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
}
