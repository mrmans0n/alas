import Foundation
import AlasPlatform

/// Keeps a worktree's artifacts folder out of `git status` by listing it in
/// the worktree's `info/exclude`.
public actor ArtifactFolderGitExclusion {
    public static let shared = ArtifactFolderGitExclusion()
    public static let entryPath = ".alas/artifacts"

    private var handled: Set<String> = []

    /// Adds `.alas/artifacts/` to the worktree's info/exclude, once per path per launch. Failures are ignored.
    public func ensure(worktreeURL: URL) async {
        let key = worktreeURL.standardizedFileURL.path
        guard handled.insert(key).inserted else { return }
        // A folder project has no git; a failure only leaves the folder untracked.
        guard let result = try? await Process.git(
            ["rev-parse", "--git-path", "info/exclude"], cwd: worktreeURL
        ), result.exitCode == 0 else { return }
        let answer = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return }
        let excludeURL = answer.hasPrefix("/")
            ? URL(fileURLWithPath: answer)
            : worktreeURL.appendingPathComponent(answer)
        _ = try? GitIgnoreService.appendIgnore(
            entryPath: Self.entryPath,
            isDirectory: true,
            destination: .infoExclude,
            repoURL: worktreeURL,
            infoExcludeURL: excludeURL
        )
    }
}
