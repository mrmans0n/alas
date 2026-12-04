import Foundation
import AlasModel
import AlasPlatform

/// The merge editor for a peer: a conflicted file read and resolved on the
/// host, as the local editor reads and resolves it.
extension AlasCoreContext {
    nonisolated static let mergeEditorRemoteRefusal = "The host does not merge files of remote projects."

    /// `path`'s three sides and merged text; nil once it is no longer conflicted.
    /// Only a worktree on this machine: the editor reads and writes its files here.
    func conflictedFile(_ path: String, in worktree: Worktree) async throws -> ConflictedFile? {
        guard !worktree.path.isRemoteAlasPath else {
            throw HostError.invalidRequest(reason: Self.mergeEditorRemoteRefusal)
        }
        try await Self.refuseOutside([path], of: worktree.path)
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
    /// binary file or a deleted side: writing would undo the side kept.
    func resolveConflict(_ path: String, content: String?, in worktree: Worktree) async throws {
        guard let file = try await conflictedFile(path, in: worktree) else {
            throw HostError.failed(message: "\(path) is no longer conflicted.")
        }
        let absolute = worktree.path.appendingPathComponent(path)
        if let content, !file.isBinary, FileManager.default.fileExists(atPath: absolute.path) {
            do {
                try content.write(to: absolute, atomically: true, encoding: .utf8)
            } catch {
                throw HostError.failed(message: error.localizedDescription)
            }
        }
        do {
            try await GitService().markResolved(worktreePath: worktree.path, relativePath: path)
        } catch {
            throw HostError.failed(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }
}
