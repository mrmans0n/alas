import Crypto
import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures

/// Reads a review tab's target the way the tab's loader does, from the same
/// git primitives (and the provider for a pull or merge request), so the
/// reviewer reviews what the tab shows.
public struct CodeReviewSubjectResolver: Sendable {
    /// Untracked files beyond this many are left out of the diff.
    public static let untrackedFileLimit = 200
    static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    public var git: GitService
    public var providers: CodeHostProviderRegistry

    public init(git: GitService = GitService(), providers: CodeHostProviderRegistry = .live()) {
        self.git = git
        self.providers = providers
    }

    public func resolve(_ target: ReviewSessionTarget, worktreePath path: URL) async throws -> CodeReviewSubject {
        switch target.payload {
        case let .commit(sha):
            return try await commit(sha, in: path)
        case let .trackedCommit(revision):
            return try await commit(revision.resolvedSHA, in: path)
        case let .commitRange(base, head):
            let trees = try await git.resolvedRangeTrees(worktreePath: path, base: base, head: head, threeDot: false)
            return CodeReviewSubject(
                diff: try await treeDiff(trees.before, trees.after, in: path), revision: Self.revision(trees.after, from: trees.before),
                description: "Commits \(base)..\(head), head \(Self.short(trees.after)).",
                code: .commit(trees.after), namespace: .fixed("range")
            )
        case let .branch(base, head):
            let trees = try await git.resolvedRangeTrees(worktreePath: path, base: base, head: head, threeDot: true)
            return CodeReviewSubject(
                diff: try await treeDiff(trees.before, trees.after, in: path), revision: Self.revision(trees.after, from: trees.before),
                description: "Branch \(head) → \(base), head \(Self.short(trees.after)).",
                // The commit, not the worktree: a matching HEAD says nothing about uncommitted
                // edits, which this diff leaves out and which would hide what the branch holds.
                code: .commit(trees.after),
                namespace: .fixed("range")
            )
        case let .branchWithLocalChanges(base):
            let current = try await git.workingTreeSnapshot(worktreePath: path)
            let left = try await git.resolvedRangeTrees(worktreePath: path, base: base, head: "HEAD", threeDot: true).before
            return CodeReviewSubject(
                diff: try await treeDiff(left, current, in: path), revision: Self.revision(current, from: left),
                description: "The branch → \(base), uncommitted changes included.",
                code: .workingTree, namespace: .fixed("range")
            )
        case let .sinceSnapshot(tree):
            let current = try await git.workingTreeSnapshot(worktreePath: path)
            return CodeReviewSubject(
                diff: try await treeDiff(tree, current, in: path), revision: current,
                description: "Changes to the working tree since an earlier snapshot.",
                code: .workingTree, namespace: .fixed("range")
            )
        case let .localChanges(scope):
            return try await localChanges(scope, in: path, description: "Uncommitted changes (\(scope.rawValue)).")
        case .draftCommit:
            return try await localChanges(.staged, in: path, description: "Staged changes for the next commit.")
        case let .draftReviewRequest(_, _, base, head, expectedHeadSHA):
            // The draft reads HEAD, so HEAD must still be what the tab shows, as its loader checks.
            try await validateDraftHead(branch: head, sha: expectedHeadSHA, in: path)
            let context = try await git.reviewRequestDraftContext(worktreePath: path, baseRef: base)
            let headSHA: String
            if let sha = context.headSHA {
                headSHA = sha
            } else {
                headSHA = try await ShipReviewGit.live.headSHA(path)
            }
            return CodeReviewSubject(
                diff: CodeReviewDiff(rawDiff: context.diff), revision: Self.revision(headSHA, from: context.mergeBaseSHA),
                description: "Branch \(head) → \(base), a pull request not opened yet, head \(Self.short(headSHA)).",
                // Committed changes only, as for a branch: the reviewer reads the commit.
                code: .commit(headSHA), namespace: .fixed("draft-review-request")
            )
        case let .reviewRequest(kind, _, _, number, _):
            let (remote, provider) = try source(target, kind: kind)
            let request = try await provider.reviewRequest(remote: remote, number: number, cwd: path)
            guard let head = request.headSHA, !head.isEmpty else {
                throw CodeReviewSubjectError("the provider didn't report the head commit")
            }
            let diff = try await provider.reviewDiff(remote: remote, request: request, cwd: path)
            let ref = kind == .github ? "refs/pull/\(number)/head" : "refs/merge-requests/\(number)/head"
            // No destination ref: the object only has to outlive the scratch checkout that uses it.
            let fetch = try await Process.git(
                ["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--refmap=", "--", remote.remoteName, ref],
                cwd: path, timeout: 120
            )
            guard fetch.exitCode == 0 else {
                let detail = fetch.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw CodeReviewSubjectError("couldn't fetch \(request.displayIdentity): \(detail)")
            }
            return CodeReviewSubject(
                diff: CodeReviewDiff(rawDiff: diff), revision: Self.revision(head, from: request.baseSHA),
                description: "\(request.displayIdentity): \(request.title), head \(Self.short(head)).",
                code: .commit(head), namespace: .fixed(kind == .github ? "github-pr" : "gitlab-mr")
            )
        }
    }

    /// The revision alone: no provider diff and no fetch for a request.
    public func revision(of target: ReviewSessionTarget, worktreePath path: URL) async throws -> String {
        guard case let .reviewRequest(kind, _, _, number, _) = target.payload else {
            return try await resolve(target, worktreePath: path).revision
        }
        let (remote, provider) = try source(target, kind: kind)
        let request = try await provider.reviewRequest(remote: remote, number: number, cwd: path)
        guard let head = request.headSHA, !head.isEmpty else {
            throw CodeReviewSubjectError("the provider didn't report the head commit")
        }
        return Self.revision(head, from: request.baseSHA)
    }

    /// "<head>@<base>": a moved base changes the diff as much as a moved head.
    /// The head comes first, so its short form is what the banner shows.
    static func revision(_ head: String, from base: String?) -> String {
        guard let base, !base.isEmpty else { return head }
        return "\(head)@\(base)"
    }

    /// The worktree is still on `branch` at `sha`, as `ReviewSessionLoader`
    /// requires before it shows a draft pull request.
    private func validateDraftHead(branch: String, sha: String?, in path: URL) async throws {
        let current = try await output(["rev-parse", "--abbrev-ref", "HEAD"], in: path)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard current == branch || branch == "HEAD" else {
            throw CodeReviewSubjectError("the worktree is on \(current), not \(branch); reopen the draft")
        }
        guard let sha, !sha.isEmpty else { return }
        let currentSHA = try await output(["rev-parse", "HEAD"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
        guard currentSHA == sha || currentSHA.hasPrefix(sha) else {
            throw CodeReviewSubjectError("\(branch) moved since the draft opened; reopen the draft")
        }
    }

    // MARK: - Targets

    private func commit(_ sha: String, in path: URL) async throws -> CodeReviewSubject {
        // `sha^` on a root commit resolves to the empty tree.
        let trees = try await git.resolvedRangeTrees(worktreePath: path, base: "\(sha)^", head: sha, threeDot: false)
        return CodeReviewSubject(
            diff: try await treeDiff(trees.before, trees.after, in: path), revision: trees.after,
            description: "Commit \(Self.short(trees.after)).", code: .commit(trees.after), namespace: .fixed("commit")
        )
    }

    /// The tab shows staged and unstaged changes as separate sections, so
    /// "all" keeps them apart too: a path can change in both, and a change
    /// the working tree undid is still staged.
    private func localChanges(
        _ scope: ReviewDraftLocalChangesScope,
        in path: URL,
        description: String
    ) async throws -> CodeReviewSubject {
        let head = try await git.hasHead(worktreePath: path) ? "HEAD" : Self.emptyTree
        let staged = scope == .unstaged ? "" : try await output(
            ["-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C", "--cached", head], in: path
        )
        var unstaged = ""
        if scope != .staged {
            unstaged = try await output(["-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C"], in: path)
            let untracked = try await output(
                ["-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard", "-z"], in: path
            ).split(separator: "\0").map(String.init)
            for file in untracked.prefix(Self.untrackedFileLimit) {
                unstaged += try await untrackedDiff(file, in: path)
            }
        }
        let revision = Self.hash("\(staged)\u{0}\(unstaged)")
        switch scope {
        case .staged:
            return CodeReviewSubject(
                diff: CodeReviewDiff(rawDiff: staged), revision: revision, description: description,
                code: .index, namespace: .fixed("staged")
            )
        case .unstaged:
            return CodeReviewSubject(
                diff: CodeReviewDiff(rawDiff: unstaged), revision: revision, description: description,
                code: .workingTree, namespace: .fixed("unstaged")
            )
        case .all:
            return CodeReviewSubject(
                diff: CodeReviewDiff(sections: [("staged", staged), ("unstaged", unstaged)]), revision: revision,
                description: description, code: .workingTree, namespace: .bySection(fallback: "unstaged")
            )
        }
    }

    // MARK: - Git

    private func source(_ target: ReviewSessionTarget, kind: CodeHostKind) throws -> (CodeHostRemote, any CodeHostProvider) {
        guard let remote = target.providerRemote, let provider = providers.provider(for: kind) else {
            throw CodeReviewSubjectError("this review's \(kind.displayName) remote is unknown")
        }
        return (remote, provider)
    }

    /// `git diff -M -C <before> <after>`, as `treeDiffsByFile` runs it.
    private func treeDiff(_ before: String, _ after: String, in path: URL) async throws -> CodeReviewDiff {
        CodeReviewDiff(rawDiff: try await output(["-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C", before, after], in: path))
    }

    /// An untracked file as an added file, as the tab's single-file fallback shows it.
    private func untrackedDiff(_ file: String, in path: URL) async throws -> String {
        let result = try await Process.git(
            ["-c", "core.quotePath=false", "diff", "--no-color", "--no-index", "--", "/dev/null", file], cwd: path, timeout: 120
        )
        // `--no-index` exits 1 when the files differ, which they always do here.
        guard result.exitCode == 0 || result.exitCode == 1 else {
            try GitService.assertSuccess(result, op: "diff")
            return ""
        }
        return result.stdout
    }

    private func output(_ args: [String], in path: URL) async throws -> String {
        let result = try await Process.git(args, cwd: path, timeout: 120)
        try GitService.assertSuccess(result, op: "diff")
        return result.stdout
    }

    static func short(_ sha: String) -> String {
        String(sha.prefix(7))
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
    }
}
