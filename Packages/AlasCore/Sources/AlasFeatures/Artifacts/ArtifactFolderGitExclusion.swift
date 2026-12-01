import Foundation
import AlasModel
import AlasPlatform

/// Keeps a worktree's artifacts folder out of `git status` by listing it in
/// the worktree's `info/exclude`.
public actor ArtifactFolderGitExclusion {
    public static let shared = ArtifactFolderGitExclusion()
    public static let entryPath = ".alas/artifacts"

    /// Paths whose exclude entry is in place, and paths with an attempt running.
    private var handled: Set<String> = []
    private var inFlight: Set<String> = []

    /// Adds `.alas/artifacts/` to the worktree's info/exclude, once per path per launch.
    /// A failed attempt is retried by the next call. Failures are otherwise ignored.
    public func ensure(worktreeURL: URL) async {
        let key = worktreeURL.standardizedFileURL.path
        guard !handled.contains(key), inFlight.insert(key).inserted else { return }
        defer { inFlight.remove(key) }
        if await Self.exclude(worktreeURL: worktreeURL) { handled.insert(key) }
    }

    /// True once the entry is in the exclude file. A folder project has no
    /// git, and a failure only leaves the folder untracked.
    private static func exclude(worktreeURL: URL) async -> Bool {
        guard let result = try? await Process.git(
            ["rev-parse", "--git-path", "info/exclude"], cwd: worktreeURL
        ), result.exitCode == 0 else { return false }
        let answer = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return false }
        let excludeURL = answer.hasPrefix("/")
            ? URL(fileURLWithPath: answer)
            : worktreeURL.appendingPathComponent(answer)
        return (try? GitIgnoreService.appendIgnore(
            entryPath: Self.entryPath,
            isDirectory: true,
            destination: .infoExclude,
            repoURL: worktreeURL,
            infoExcludeURL: excludeURL
        )) != nil
    }

    /// The Machine counterpart of `ensure(worktreeURL:)` for a Machine
    /// worktree (`worktreePath` virtual or real): one SSH command runs
    /// `remoteExcludeScript` there. Retries and failures as locally.
    public func ensure(host: String, worktreePath: String) async {
        let realPath = RemotePath.realPath(worktreePath)
        let key = "\(host):\(realPath)"
        guard !handled.contains(key), inFlight.insert(key).inserted else { return }
        defer { inFlight.remove(key) }
        guard let result = try? await RemoteExec.run(host: host, cwd: realPath, command: Self.remoteExcludeScript),
              result.exitCode == 0
        else { return }
        handled.insert(key)
    }

    /// Run in the worktree root: appends `.alas/artifacts/` to the resolved
    /// `info/exclude` unless a line already equals it. Exits non-zero outside
    /// a repository and below a repository's top level, so a folder project
    /// is left alone.
    public static let remoteExcludeScript = [
        "p=$(git rev-parse --show-prefix 2>/dev/null) && [ -z \"$p\" ] || exit 1",
        "f=$(git rev-parse --git-path info/exclude 2>/dev/null) && [ -n \"$f\" ] || exit 1",
        "grep -qxF '\(entryPath)/' \"$f\" 2>/dev/null && exit 0",
        "mkdir -p \"$(dirname \"$f\")\" || exit 1",
        "if [ -s \"$f\" ] && [ -n \"$(tail -c 1 \"$f\")\" ]; then printf '\\n' >> \"$f\" || exit 1; fi",
        "printf '%s\\n' '\(entryPath)/' >> \"$f\"",
    ].joined(separator: "; ")
}
