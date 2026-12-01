import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform

/// Reads `path` inside `folder` on Machine `host` with at most `maxBytes + 1`
/// bytes transferred: `RemoteArtifactPathPolicy.sshRead`, or the same script
/// in a local shell for tests. Paths are Alas's virtual spelling.
public typealias RemoteArtifactRead = @Sendable (_ host: String, _ path: String, _ folder: String, _ maxBytes: Int)
    async throws -> RemotePathContainment.ContainedReadOutcome

/// `ArtifactPathPolicy` for an Artifacts Folder on a Machine. The host checks
/// the spelling; the Machine checks containment, symlinks and the file type
/// physically in the same script that reads the bytes.
public enum RemoteArtifactPathPolicy {
    /// `RemotePathContainment.containedRead` by the rules of a local publish,
    /// and stricter: a symlink in any component below the folder is
    /// `.symlink`, so the stored path is the one the folder listing shows; a
    /// folder that does not exist means the file does not either.
    public static let sshRead: RemoteArtifactRead = { host, path, folder, maxBytes in
        try await RemotePathContainment.containedRead(
            host: host, path: path, worktreeRoot: folder, maxBytes: maxBytes, refusingSymlinks: true,
            missingRootIsMissing: true)
    }

    /// The Artifacts Folder of a Machine owner whose root is a virtual `RemotePath`.
    public static func folder(ownerRoot: String) -> String {
        ArtifactPathPolicy.folder(ownerRoot: URL(fileURLWithPath: ownerRoot)).standardizedFileURL.path
    }

    public struct Resolved: Equatable, Sendable {
        /// Relative to the Artifacts Folder, as the caller spelled it: the
        /// read refuses a symlinked folder, so this is the path on disk (up to
        /// letter case, on a case-insensitive Machine).
        public let relativePath: String
        /// Virtual, like the folder.
        public let path: String

        public init(relativePath: String, path: String) {
            self.relativePath = relativePath
            self.path = path
        }
    }

    /// `path` is absolute on the Machine, or relative to `folder`, which is
    /// virtual. Surrounding whitespace is trimmed. Refuses, before anything
    /// runs on the Machine, a path outside the folder, a name starting with
    /// `.`, and a name with a line break, which the Machine's shell would not
    /// keep intact.
    public static func resolve(_ path: String, folder: String) -> Result<Resolved, ArtifactPublishError> {
        resolveSpelling(path.trimmingCharacters(in: .whitespacesAndNewlines), folder: folder)
    }

    /// As `resolve`, for a path the folder listing showed: untrimmed, relative
    /// to `folder`, and only under that spelling.
    public static func resolveExact(_ path: String, folder: String) -> Result<Resolved, ArtifactPublishError> {
        let result = resolveSpelling(path, folder: folder)
        if case .success(let resolved) = result, resolved.relativePath != path {
            return .failure(.notFound("\(path) is no longer in the folder under that name"))
        }
        return result
    }

    private static func resolveSpelling(_ path: String, folder: String) -> Result<Resolved, ArtifactPublishError> {
        guard !path.isEmpty else { return .failure(.notFound("path is empty")) }
        let candidate = URL(fileURLWithPath: path.hasPrefix("/")
            ? RemotePath.virtualizing(path, like: folder)
            : folder + "/" + path).standardizedFileURL.path
        guard candidate.hasPrefix(folder + "/") else {
            return .failure(.outsideArtifactsFolder(RemotePath.realPath(folder)))
        }
        let relative = String(candidate.dropFirst(folder.count + 1))
        guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else {
            return .failure(.notFound("\(relative): names starting with '.' are ignored"))
        }
        guard !relative.contains("\n") else {
            return .failure(.notFound("names with a line break are ignored on a Machine"))
        }
        return .success(Resolved(relativePath: relative, path: candidate))
    }

    /// The file's bytes, read on `host` within `maxBytes`. Throws `ArtifactPublishError`.
    public static func read(_ resolved: Resolved, folder: String, host: String, maxBytes: Int,
                            using read: RemoteArtifactRead) async throws -> Data {
        let outcome: RemotePathContainment.ContainedReadOutcome
        do {
            outcome = try await read(host, resolved.path, folder, maxBytes)
        } catch RemotePathContainment.ContainmentError.outsideWorktree {
            throw ArtifactPublishError.outsideArtifactsFolder(RemotePath.realPath(folder))
        } catch RemoteFileAccessError.connectionFailed(let detail) {
            let reason = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ArtifactPublishError.unreadable("cannot reach \(host)" + (reason.isEmpty ? "" : ": \(reason)"))
        } catch {
            throw ArtifactPublishError.unreadable(
                "cannot read \(RemotePath.realPath(resolved.path)) on \(host): \(error.localizedDescription)")
        }
        return try bytes(of: outcome, resolved: resolved, folder: folder, host: host, maxBytes: maxBytes).get()
    }

    /// What a contained read's outcome means to `artifact_publish`.
    public static func bytes(of outcome: RemotePathContainment.ContainedReadOutcome, resolved: Resolved,
                             folder: String, host: String, maxBytes: Int) -> Result<Data, ArtifactPublishError> {
        let path = RemotePath.realPath(resolved.path)
        switch outcome {
        case .ok(let byteSize, let prefix):
            guard byteSize <= maxBytes else { return .failure(.tooLarge(limit: maxBytes, actual: byteSize)) }
            return .success(prefix)
        case .outsideWorktree: return .failure(.outsideArtifactsFolder(RemotePath.realPath(folder)))
        case .symlink: return .failure(.symlink(path))
        case .directory: return .failure(.unreadable("\(path) is not a regular file"))
        case .missing: return .failure(.notFound(path))
        case .unreadable:
            return .failure(.unreadable("cannot read \(path) on \(host); it must be a regular file in an existing folder"))
        }
    }
}
