import Foundation
import AlasFoundation
import AlasModel

/// An Artifacts Folder on a Machine. Listing it and reading one of its files
/// each take one SSH command.
public struct RemoteArtifactFolder: Sendable {
    /// Runs a script on `host` and returns its raw output; ssh's own failures exit 255.
    public typealias Runner = @Sendable (_ host: String, _ command: String) async throws -> ProcessResultData

    /// One listed file. `path` is relative to the folder.
    public struct File: Equatable, Sendable {
        public let path: String
        public let byteSize: Int
        public let modifiedAt: Date

        public init(path: String, byteSize: Int, modifiedAt: Date) {
            self.path = path
            self.byteSize = byteSize
            self.modifiedAt = modifiedAt
        }
    }

    public let host: String
    /// The folder as Alas addresses it: the host's virtual path (`RemotePath`).
    public let folder: String
    private let runner: Runner

    public static let ssh: Runner = { host, command in
        try await RemoteExec.runData(host: host, cwd: nil, command: command)
    }

    public init(host: String, folder: String, runner: @escaping Runner = RemoteArtifactFolder.ssh) {
        self.host = host
        self.folder = folder
        self.runner = runner
    }

    /// Nil unless `folder` is a virtual path (`RemotePath`).
    public init?(virtualFolder folder: String, runner: @escaping Runner = RemoteArtifactFolder.ssh) {
        guard let host = RemotePath.split(folder)?.host else { return nil }
        self.init(host: host, folder: folder, runner: runner)
    }

    /// Prints `<size> <mtime> <path>\0` for every regular file under `folder`,
    /// relative to its physical path. Dot names are pruned at any depth, and
    /// `find` neither follows nor lists symlinks, so nothing outside the folder
    /// is reached. A missing folder prints nothing.
    ///
    /// GNU `find` prints the record itself with `-printf`. BSD and BusyBox
    /// `find` have no `-printf`; there each file is `stat`ed, GNU/BusyBox
    /// spelling first, then BSD's.
    public static func listScript(folder: String) -> String {
        let quoted = SSHCommand.shellQuote(folder)
        return """
        dir=$(cd \(quoted) 2>/dev/null && pwd -P) || exit 0; cd "$dir" || exit 0; \
        if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then \
        find . -mindepth 1 -name '.*' -prune -o -type f -printf '%s %T@ %P\\0'; \
        else \
        find . -mindepth 1 -name '.*' -prune -o -type f -exec sh -c '\
        for f; do \
        m=$(stat -c "%s %Y" -- "$f" 2>/dev/null || stat -f "%z %.9Fm" -- "$f" 2>/dev/null) || continue; \
        printf "%s %s\\0" "$m" "${f#./}"; \
        done' sh {} +; \
        fi
        """
    }

    /// Parses `listScript`'s output. A record that does not parse, is not
    /// UTF-8, or names a path the scan would not list is dropped.
    public static func parseListing(_ data: Data) -> [File] {
        data.split(separator: 0).compactMap { record in
            guard let sizeEnd = record.firstIndex(of: UInt8(ascii: " ")) else { return nil }
            let rest = record[record.index(after: sizeEnd)...]
            guard let timeEnd = rest.firstIndex(of: UInt8(ascii: " ")),
                  let size = Int(String(decoding: record[..<sizeEnd], as: UTF8.self)), size >= 0,
                  let seconds = Double(String(decoding: rest[..<timeEnd], as: UTF8.self)), seconds.isFinite,
                  let path = String(data: Data(rest[rest.index(after: timeEnd)...]), encoding: .utf8),
                  isListable(path)
            else { return nil }
            return File(path: path, byteSize: size, modifiedAt: Date(timeIntervalSince1970: seconds))
        }
    }

    /// Relative, with no empty or dot-named component.
    private static func isListable(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }

    /// Every file `listScript` prints. Throws only when ssh itself failed: an
    /// unreadable subfolder makes `find` exit non-zero after listing the rest.
    public func list() async throws -> [File] {
        let result = try await runner(host, Self.listScript(folder: folder))
        if RemoteExec.isConnectionFailure(exitCode: result.exitCode) {
            throw RemoteFileAccessError.connectionFailed(result.stderr)
        }
        return Self.parseListing(result.stdout)
    }

    /// `RemotePathContainment.containedRead` with the folder as the root:
    /// containment, symlink and file-type checks and a read of at most
    /// `maxBytes + 1` bytes, in one command. Throws `ContainmentError` for a
    /// path that leaves the folder as written.
    public func read(_ relativePath: String, maxBytes: Int) async throws -> RemotePathContainment.ContainedReadOutcome {
        let target = try RemotePathContainment.lexicallyResolveInsideWorktree(path: relativePath, worktreeRoot: folder)
        let result = try await runner(
            host, RemotePathContainment.containedReadScript(path: target, worktreeRoot: folder, maxBytes: maxBytes))
        if RemoteExec.isConnectionFailure(exitCode: result.exitCode) {
            throw RemoteFileAccessError.connectionFailed(result.stderr)
        }
        return RemotePathContainment.parseContainedReadResult(
            exitCode: result.exitCode, stdout: result.stdout, maxBytes: maxBytes)
    }
}
