import Foundation
import AlasFoundation
import AlasModel

public struct GitService: Sendable {
    private static let logger = Logger(subsystem: "io.nlopez.alas", category: "git-service")

    public func isGitRepository(_ path: URL) async throws -> Bool {
        let result = try await Process.git(["rev-parse", "--is-inside-work-tree"], cwd: path)
        return result.exitCode == 0 &&
            result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    /// Returns the directory name of the repository path as the default project name.
    public func suggestProjectName(_ path: URL) async throws -> String {
        path.lastPathComponent
    }

    public func branches(at repoPath: URL) async throws -> [String] {
        let local = try await localBranches(at: repoPath)

        let remote = try await Process.git(
            ["branch", "--remotes", "--format=%(refname:short)"],
            cwd: repoPath
        )
        guard remote.exitCode == 0 else {
            throw BranchListError(stderr: remote.stderr)
        }

        return Self.parseBranchList(local.joined(separator: "\n") + "\n" + remote.stdout)
    }

    /// Local branch names only — excludes remote-tracking branches (e.g.
    /// `origin/main`). Use this instead of `branches(at:)` whenever "is this
    /// a local branch" is the actual question, since `branches(at:)`
    /// deliberately returns the union of local and remote-tracking branches
    /// for callers (branch pickers) that want to display both.
    public func localBranches(at repoPath: URL) async throws -> [String] {
        let local = try await Process.git(
            ["branch", "--list", "--format=%(refname:short)"],
            cwd: repoPath
        )
        guard local.exitCode == 0 else {
            throw BranchListError(stderr: local.stderr)
        }
        return Self.parseBranchList(local.stdout)
    }

    public static func parseBranchList(_ output: String) -> [String] {
        var seen = Set<String>()
        var branches: [String] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            var branch = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if branch.hasPrefix("* ") {
                branch.removeFirst(2)
                branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !branch.isEmpty, seen.insert(branch).inserted else { continue }
            branches.append(branch)
        }
        return branches
    }

    public init() {
    }
}

private struct BranchListError: LocalizedError {
    let stderr: String

    var errorDescription: String? {
        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.isEmpty {
            return "Could not load branches."
        }
        return message
    }

    public init(stderr: String) {
        self.stderr = stderr
    }
}

public enum HeadBlobTextResult: Equatable, Sendable {
    case available(String)
    case missing
    case undisplayable
}

extension GitService {
    public struct BranchCommitCount: Equatable, Sendable {
        public let count: Int
        public let baseRef: String

        public init(count: Int, baseRef: String) {
            self.count = count
            self.baseRef = baseRef
        }
    }

    /// Counts all branch commits beyond the base, including already-pushed commits.
    public func branchCommitCount(
        worktreePath: URL,
        baseBranch: String,
        preferLocal: Bool = false
    ) async throws -> BranchCommitCount? {
        guard let base = try await resolveBaseRef(
            worktreePath: worktreePath, baseBranch: baseBranch, preferLocal: preferLocal
        ) else { return nil }
        let result = try await Process.git(
            ["rev-list", "--count", "\(base.baseRef)..HEAD", "--"],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else {
            throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
        }
        guard let count = Int(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), count >= 0 else {
            return nil
        }
        return BranchCommitCount(count: count, baseRef: base.baseRef)
    }

    public struct UpstreamDivergence: Equatable, Sendable {
        public let upstreamRef: String
        public let ahead: Int
        public let behind: Int

        public init(upstreamRef: String, ahead: Int, behind: Int) {
            self.upstreamRef = upstreamRef
            self.ahead = ahead
            self.behind = behind
        }
    }

    /// Whether the repo has any commits yet. `git diff HEAD` and friends
    /// fail with `bad revision 'HEAD'` on unborn branches; callers swap to
    /// index-based diffs in that case.
    public func hasHead(worktreePath: URL) async throws -> Bool {
        let result = try await Process.git(
            ["rev-parse", "--verify", "--quiet", "HEAD"],
            cwd: worktreePath
        )
        return result.exitCode == 0
    }

    public func headBlobText(worktreePath: URL, relativePath: String) async throws -> HeadBlobTextResult {
        let result = try await Process.gitData(["show", "HEAD:\(relativePath)"], cwd: worktreePath)
        guard result.exitCode == 0 else {
            return .missing
        }
        guard !result.stdout.contains(0),
              let text = String(data: result.stdout, encoding: .utf8)
        else {
            return .undisplayable
        }
        return .available(text)
    }

    public func status(worktreePath: URL) async throws -> [ChangedFile] {
        var entries = try await statusIdentity(worktreePath: worktreePath)

        // Numstat needs a base revision. Use HEAD if one exists; on unborn
        // branches diff against git's well-known empty-tree object hash
        // instead of `--cached` — `--cached` compares only the INDEX
        // against nothing, so a file staged and then edited AGAIN
        // (unstaged changes on top of a stage) would report only the staged
        // version's line count while `remoteFileDiff`'s own all-add diff
        // (working tree vs /dev/null) shows the current, fuller content.
        // Diffing the empty tree WITHOUT `--cached` compares the whole
        // working tree instead, matching that.
        let head = try await hasHead(worktreePath: worktreePath)
        // Whole-working-tree metric (staged + unstaged combined) — correct
        // for `.unstaged` entries, which must reflect the CURRENT on-disk
        // content of a path regardless of what's staged, matching
        // `diffAgainstHEAD`'s own all-add diff (see the comment there).
        // `GIT_OPTIONAL_LOCKS=0` does not stop `git diff` refreshing a stale
        // stat cache, which takes `index.lock` and rewrites the index: a
        // background read must not, or the user's git or a restore fails.
        let workingTreeNumstatArgs: [String] = head
            ? ["-c", "core.quotePath=false", "-c", "diff.autoRefreshIndex=false", "diff", "--numstat", "-z", "HEAD"]
            : ["-c", "core.quotePath=false", "-c", "diff.autoRefreshIndex=false", "diff", "--numstat", "-z",
               "4b825dc642cb6eb9a060e54bf8d69288fbee4904"]   // canonical empty tree
        let workingTreeNumstat = try await Process.git(workingTreeNumstatArgs, cwd: worktreePath)
        guard workingTreeNumstat.exitCode == 0 else {
            throw ProcessError.nonZeroExit(workingTreeNumstat.exitCode, workingTreeNumstat.stderr)
        }
        let workingTreeCounts = Self.parseNumstatZOutput(workingTreeNumstat.stdout)
        // Index-only metric — correct for `.staged` entries. Without this,
        // an "AM" path (staged, then further modified in the working tree)
        // got the SAME whole-working-tree count applied to BOTH its staged
        // and unstaged rows below, so a staged-only consumer (e.g. a
        // draft-commit summary) reported the unstaged edit's line count as
        // if it were already staged.
        let stagedNumstatArgs: [String] = head
            ? ["-c", "core.quotePath=false", "-c", "diff.autoRefreshIndex=false", "diff", "--cached", "--numstat", "-z", "HEAD"]
            : ["-c", "core.quotePath=false", "-c", "diff.autoRefreshIndex=false", "diff", "--cached", "--numstat", "-z",
               "4b825dc642cb6eb9a060e54bf8d69288fbee4904"]
        let stagedNumstat = try await Process.git(stagedNumstatArgs, cwd: worktreePath)
        guard stagedNumstat.exitCode == 0 else {
            throw ProcessError.nonZeroExit(stagedNumstat.exitCode, stagedNumstat.stderr)
        }
        let stagedCounts = Self.parseNumstatZOutput(stagedNumstat.stdout)
        func count(
            in counts: (add: [String: Int], del: [String: Int]),
            for path: String
        ) -> (add: Int, del: Int)? {
            guard let add = counts.add[path], let del = counts.del[path] else { return nil }
            return (add, del)
        }
        let untrackedPaths = entries.filter { $0.add == 0 && $0.del == 0 }.map(\.path)
        let remoteCounts: [String: Int]
        if worktreePath.isRemoteAlasPath, let host = RemoteHostRegistry.shared.host(forPath: worktreePath.path) {
            remoteCounts = try await RemoteFileStats.lineCounts(host: host, cwd: worktreePath.path, paths: untrackedPaths)
        } else {
            remoteCounts = [:]
        }

        for i in entries.indices {
            let counts = entries[i].stage == .staged ? stagedCounts : workingTreeCounts
            if let c = count(in: counts, for: entries[i].path) {
                entries[i] = ChangedFile(path: entries[i].path,
                                          status: entries[i].status,
                                          stage: entries[i].stage,
                                          add: c.add,
                                          del: c.del,
                                          renameFrom: entries[i].renameFrom,
                                          conflict: entries[i].conflict)
            } else if entries[i].add == 0 && entries[i].del == 0 {
                // Numstat doesn't include unstaged untracked files, so they'd
                // show 0/0 in the Changes pane and the totals would
                // under-report. Count the file's lines as adds when it exists
                // on disk; deleted files (no longer present) stay at 0/0.
                if worktreePath.isRemoteAlasPath, let lines = remoteCounts[entries[i].path] {
                    entries[i] = ChangedFile(path: entries[i].path, status: entries[i].status, stage: entries[i].stage, add: lines, del: 0, renameFrom: entries[i].renameFrom, conflict: entries[i].conflict)
                } else if !worktreePath.isRemoteAlasPath {
                    // Shares `addedLineCount`'s exact counting logic (also
                    // used by `changedFilesAgainstRef`'s ref-resolved
                    // untracked-file branch) rather than a separately
                    // maintained duplicate: the duplicate used to omit the
                    // trailing-newline adjustment `addedLineCount` applies,
                    // so the SAME untracked file could report a different
                    // add-count here than in the ref-resolved Changes view
                    // depending on which code path served the request.
                    let lines = Self.addedLineCount(worktreePath: worktreePath, path: entries[i].path)
                    entries[i] = ChangedFile(path: entries[i].path,
                                             status: entries[i].status,
                                             stage: entries[i].stage,
                                             add: lines,
                                             del: 0,
                                             renameFrom: entries[i].renameFrom,
                                             conflict: entries[i].conflict)
                }
            }
        }
        return entries
    }

    public func statusIdentity(worktreePath: URL) async throws -> [ChangedFile] {
        async let statusResult = Process.git(
            ["status", "--porcelain=v2", "-z", "--untracked-files=all"],
            cwd: worktreePath
        )
        let s = try await statusResult
        // Unlike `--no-index diff`/`check-ignore`, plain `git status` has no
        // legitimate nonzero exit for a healthy repo — ANY failure here (a
        // dropped SSH connection, an invalid/corrupt repository) is fatal
        // and must propagate. This is a widely shared method (the desktop
        // Changes panel, the remote nil-ref fallback, `alas` CLI actions);
        // silently returning `[]` previously meant a genuine failure looked
        // identical to "nothing has changed" everywhere it's called.
        guard s.exitCode == 0 else {
            throw ProcessError.nonZeroExit(s.exitCode, s.stderr)
        }
        return try StatusParser.parse(s.stdout)
    }

    public func statusForRemoteChangeList(
        worktreePath: URL,
        knownStatusEntries: [ChangedFile]? = nil
    ) async throws -> [ChangedFile] {
        var entries: [ChangedFile]
        if let knownStatusEntries {
            entries = knownStatusEntries
        } else {
            entries = try await status(worktreePath: worktreePath)
        }
        let numstat = try await Process.git(
            // As `status`: a read never rewrites the index.
            ["-c", "core.quotePath=false", "-c", "diff.autoRefreshIndex=false", "diff", "--numstat", "-z", "-M", "-C"],
            cwd: worktreePath
        )
        guard numstat.exitCode == 0 else {
            throw ProcessError.nonZeroExit(numstat.exitCode, numstat.stderr)
        }
        let counts = Self.parseNumstatZOutput(numstat.stdout)
        let untrackedWithoutNumstat = entries
            .filter { $0.stage == .unstaged && $0.status == "A" && counts.add[$0.path] == nil }
            .map(\.path)
        let remoteUntrackedCounts: [String: Int]
        if worktreePath.isRemoteAlasPath, let host = RemoteHostRegistry.shared.host(forPath: worktreePath.path) {
            remoteUntrackedCounts = try await RemoteFileStats.lineCounts(
                host: host, cwd: worktreePath.path, paths: untrackedWithoutNumstat)
        } else {
            remoteUntrackedCounts = [:]
        }
        for i in entries.indices where entries[i].stage == .unstaged {
            let add: Int
            let del: Int
            if let countedAdd = counts.add[entries[i].path],
               let countedDel = counts.del[entries[i].path] {
                add = countedAdd
                del = countedDel
            } else if entries[i].status == "A" {
                add = worktreePath.isRemoteAlasPath
                    ? (remoteUntrackedCounts[entries[i].path] ?? 0)
                    : Self.addedLineCount(worktreePath: worktreePath, path: entries[i].path)
                del = 0
            } else {
                continue
            }
            entries[i] = ChangedFile(
                path: entries[i].path,
                status: entries[i].status,
                stage: entries[i].stage,
                add: add,
                del: del,
                renameFrom: entries[i].renameFrom,
                conflict: entries[i].conflict)
        }
        return entries
    }

    public func diff(worktreePath: URL, file: String, staged: Bool = false, originalPath: String? = nil) async throws -> ParsedDiff {
        try await remoteDiff(worktreePath: worktreePath, file: file, staged: staged, originalPath: originalPath, maxOutputBytes: nil)
    }

    public func remoteDiff(worktreePath: URL, file: String, staged: Bool, originalPath: String?, maxOutputBytes: Int?, conflicted: Bool = false) async throws -> ParsedDiff {
        // Untracked files have no HEAD entry, so `git diff HEAD -- <path>`
        // returns nothing. Detect via `git ls-files --error-unmatch` (exit 0
        // iff tracked) and fall back to comparing against /dev/null so the
        // user sees the file's contents as a single all-add hunk.
        let tracked = try await Process.git(
            ["--literal-pathspecs", "ls-files", "--error-unmatch", "--", file],
            cwd: worktreePath
        )
        if tracked.exitCode != 0 && !staged {
            let result = try await Process.gitCapped(
                ["--literal-pathspecs", "diff", "--no-color", "--no-index", "--", "/dev/null", file], cwd: worktreePath,
                maxOutputBytes: maxOutputBytes ?? .max)
            // `git diff --no-index` exits non-zero (1) when there ARE differences
            // — that's the normal case for an untracked file. Only treat exit
            // codes >= 2 as real failures.
            guard result.stdoutTruncated || result.exitCode <= 1 else {
                throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
            }
            return await Self.parseOffMain(result.stdout)
        }

        // Two distinct views, never combine HEAD and worktree:
        //   staged: false → unstaged delta (worktree vs index): `git diff`.
        //     Works as-is on unborn HEAD (index may be empty tree). This is
        //     the patch shape `git apply --cached` expects when staging
        //     hunks, and it correctly surfaces AM-state worktree edits even
        //     on unborn branches.
        //   staged: true  → staged delta (index vs HEAD): `git diff --cached
        //     HEAD` when HEAD exists, otherwise `git diff --cached` (index
        //     vs empty tree) so initial-commit workflows still render the
        //     staged side.
        let head = try await hasHead(worktreePath: worktreePath)
        var args = ["--literal-pathspecs", "-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C"]
        if staged {
            args.append("--cached")
            if head { args.append("HEAD") }
        }
        if conflicted { args.append("--ours") }
        args.append("--")
        args.append(file)
        if let originalPath, !originalPath.isEmpty {
            args.append(originalPath)
        }
        let result = try await Process.gitCapped(args, cwd: worktreePath, maxOutputBytes: maxOutputBytes ?? .max)
        guard result.stdoutTruncated || result.exitCode <= 1 else {
            throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
        }
        let stdout: String
        if originalPath?.isEmpty == false {
            let sliced = Self.sliceDiffForFile(result.stdout, file: file)
            guard !(result.stdoutTruncated && sliced.isEmpty) else {
                throw ProcessError.nonZeroExit(
                    result.exitCode,
                    "diff for \(file) exceeded the size cap before its section was captured")
            }
            stdout = sliced
        } else {
            stdout = result.stdout
        }
        return await Self.parseOffMain(stdout)
    }

    /// `maxOutputBytes`, when non-nil, bounds the underlying `git diff`
    /// subprocess's captured stdout the same way
    /// `GitService+RemoteChanges.diff` bounds its own diff calls — see
    /// `Process.runCapped`'s doc comment. Left `nil` (the default) for the
    /// native desktop `DiffTabView` caller: `ParsedDiff` carries no
    /// truncation state and the desktop UI applies no truncation notice, so
    /// silently capping there would present a partial diff as complete with
    /// no indication anything was cut. Only the remote request path (this
    /// method's OTHER caller, `GitService+RemoteChanges.diff`'s nil-ref
    /// fallback) passes a byte cap, because ITS caller
    /// (`RemoteWorktreeFileAccess.truncateHunks`) already knows how to cap
    /// and report truncation on the wire.
    public func diffAgainstHEAD(
        worktreePath: URL, file: String, originalPath: String? = nil, maxOutputBytes: Int? = nil
    ) async throws -> ParsedDiff {
        let head = try await hasHead(worktreePath: worktreePath)
        if !head {
            let fileURL = worktreePath.appendingPathComponent(file)
            // `FileManager.fileExists` only ever sees this Mac's local
            // filesystem. For an SSH-backed worktree there is nothing local
            // at `fileURL.path` to find — the check always reports "missing"
            // regardless of the file's real state on the remote host, so
            // every staged/untracked file's diff on an unborn remote branch
            // silently came back empty. Route the existence check through
            // the remote host when one is registered for this worktree;
            // `.missing` is the only outcome treated as absent (mirrors
            // `WorktreeService`'s use of the same primitive) so a transient
            // "unknown" result doesn't itself suppress a real diff — the
            // `--no-index` invocation below is still the actual source of
            // truth and fails harmlessly if the file truly isn't there.
            let exists: Bool
            if worktreePath.isRemoteAlasPath, let host = RemoteHostRegistry.shared.host(forPath: worktreePath.path) {
                exists = await RemoteFileAccess.existence(host: host, path: fileURL.path) != .missing
            } else {
                exists = FileManager.default.fileExists(atPath: fileURL.path)
            }
            guard exists else {
                return ParsedDiff(hunks: [])
            }
            let noIndexArgs = ["diff", "--no-color", "--no-index", "--", "/dev/null", file]
            if let maxOutputBytes {
                let result = try await Process.gitCapped(noIndexArgs, cwd: worktreePath, maxOutputBytes: maxOutputBytes)
                // Same reasoning as the tracked-file branch below: a fatal
                // exit (e.g. an SSH connection dropping) must propagate
                // rather than parse whatever (usually empty) stdout came
                // back as a successful, blank diff.
                guard result.stdoutTruncated || result.exitCode <= 1 else {
                    throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
                }
                return await Self.parseOffMain(result.stdout)
            }
            let result = try await Process.git(noIndexArgs, cwd: worktreePath)
            guard result.exitCode <= 1 else { return ParsedDiff(hunks: []) }
            return await Self.parseOffMain(result.stdout)
        }

        let headPath = originalPath?.isEmpty == false ? originalPath! : file
        let headBlob = try await Process.gitData(
            ["show", "HEAD:\(headPath)"],
            cwd: worktreePath
        )
        if headBlob.exitCode != 0 {
            let noIndexArgs = ["diff", "--no-color", "--no-index", "--", "/dev/null", file]
            if let maxOutputBytes {
                let result = try await Process.gitCapped(noIndexArgs, cwd: worktreePath, maxOutputBytes: maxOutputBytes)
                // Same reasoning as the tracked-file branch below: a fatal
                // exit (e.g. an SSH connection dropping) must propagate
                // rather than parse whatever (usually empty) stdout came
                // back as a successful, blank diff.
                guard result.stdoutTruncated || result.exitCode <= 1 else {
                    throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
                }
                return await Self.parseOffMain(result.stdout)
            }
            let result = try await Process.git(noIndexArgs, cwd: worktreePath)
            guard result.exitCode <= 1 else { return ParsedDiff(hunks: []) }
            return await Self.parseOffMain(result.stdout)
        }

        var args = ["diff", "--no-color", "-M", "-C"]
        args.append("HEAD")
        args.append("--")
        args.append(file)
        if let originalPath, !originalPath.isEmpty {
            args.append(originalPath)
        }
        if let maxOutputBytes {
            let result = try await Process.gitCapped(args, cwd: worktreePath, maxOutputBytes: maxOutputBytes)
            // Same reasoning as the two capped branches above: a fatal exit
            // (e.g. an SSH connection dropping) must propagate rather than
            // parse whatever (usually empty) stdout came back as a
            // successful, blank diff. `remoteFileDiff` — reachable here
            // through the nil-comparison-ref fallback at the top of this
            // function — maps a thrown error to `.gitFailed`; a size-capped
            // exit is NOT fatal (`exitCode` is meaningless there), so it
            // takes the same path as an ordinary successful diff.
            guard result.stdoutTruncated || result.exitCode <= 1 else {
                throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
            }
            return await Self.parseOffMain(result.stdout)
        }
        let result = try await Process.git(args, cwd: worktreePath)
        return await Self.parseOffMain(result.stdout)
    }

    public func contextSnapshot(worktreePath: URL, file: String, staged: Bool, originalPath: String? = nil) async throws -> DiffReviewFileContextSnapshot {
        let oldPath = originalPath?.isEmpty == false ? originalPath! : file
        let old: DiffReviewFileContextLines
        let new: DiffReviewFileContextLines

        if staged {
            if try await hasHead(worktreePath: worktreePath) {
                old = try await blobLinesOrUnavailable(worktreePath: worktreePath, ref: "HEAD", path: oldPath)
            } else {
                old = .available([])
            }
            new = try await blobLinesOrUnavailable(worktreePath: worktreePath, ref: ":", path: file)
        } else {
            old = try await blobLinesOrUnavailable(worktreePath: worktreePath, ref: ":", path: oldPath)
            new = try await worktreeLinesOrUnavailable(worktreePath: worktreePath, path: file)
        }

        return DiffReviewFileContextSnapshot(old: old, new: new)
    }

    public func commitContextSnapshot(worktreePath: URL, sha: String, file: String, originalPath: String? = nil) async throws -> DiffReviewFileContextSnapshot {
        let oldPath = originalPath?.isEmpty == false ? originalPath! : file
        let parentSha = try await firstParentOrEmptyTree(worktreePath: worktreePath, sha: sha)
        let old = try await blobLinesOrUnavailable(worktreePath: worktreePath, ref: parentSha, path: oldPath)
        let new = try await blobLinesOrUnavailable(worktreePath: worktreePath, ref: sha, path: file)
        return DiffReviewFileContextSnapshot(old: old, new: new)
    }

    public func refContextSnapshot(worktreePath: URL, baseRef: String, headRef: String, file: String, originalPath: String? = nil, useMergeBase: Bool = true) async throws -> DiffReviewFileContextSnapshot {
        let oldPath = originalPath?.isEmpty == false ? originalPath! : file
        let oldRef = useMergeBase
            ? try await mergeBase(worktreePath: worktreePath, baseRef: baseRef, headRef: headRef)
            : baseRef
        let old = try await blobLinesOrUnavailable(worktreePath: worktreePath, ref: oldRef, path: oldPath)
        let new = try await blobLinesOrUnavailable(worktreePath: worktreePath, ref: headRef, path: file)
        return DiffReviewFileContextSnapshot(old: old, new: new)
    }

    /// Resolves the left tree for a two-dot range base. The base is constructed
    /// as "<sha>^"; for a root commit that parent does not exist, so fall back to
    /// the canonical empty tree (matching diff(worktreePath:sha:file:)).
    ///
    /// The empty-tree fallback is limited to the *proven* root-commit case: the
    /// commit itself must resolve and have no parents. Any other resolution
    /// failure (a stale or invalid base) is thrown, so we never silently diff
    /// against the empty tree and report every file in `head` as newly added.
    public func resolveTwoDotLeftTree(worktreePath: URL, base: String) async throws -> String {
        let result = try await Process.git(["rev-parse", "--verify", "--quiet", base], cwd: worktreePath)
        let resolved = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode == 0, !resolved.isEmpty { return resolved }

        // `base` did not resolve. Only treat it as the empty tree when it is a
        // genuine root-commit parent ("<root>^"): the commit-ish must resolve
        // and report no parents. Otherwise the base is stale/invalid — throw.
        if base.hasSuffix("^") {
            let commitish = String(base.dropLast())
            let parents = try await Process.git(["rev-list", "--parents", "-n", "1", commitish], cwd: worktreePath)
            let tokens = parents.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: " ", omittingEmptySubsequences: true)
            if parents.exitCode == 0, tokens.count == 1 {
                return "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
            }
        }

        throw NSError(
            domain: "GitService.resolveTwoDotLeftTree",
            code: Int(result.exitCode),
            userInfo: [NSLocalizedDescriptionKey: "Could not resolve range base \"\(base)\": \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"]
        )
    }

    private func mergeBase(worktreePath: URL, baseRef: String, headRef: String) async throws -> String {
        let result = try await Process.git(["merge-base", baseRef, headRef], cwd: worktreePath)
        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitCode == 0, !stdout.isEmpty else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = detail.isEmpty
                ? "Unable to resolve merge base for \(baseRef) and \(headRef)."
                : detail
            throw ProcessError.nonZeroExit(result.exitCode, message)
        }
        return stdout
    }

    /// Resolves the trees compared by a range. Keeping this in one place
    /// prevents changed-file listing, text diffs, and image diffs from
    /// disagreeing about the left side of two-dot and three-dot ranges.
    public func resolvedRangeTrees(
        worktreePath: URL,
        base: String,
        head: String,
        threeDot: Bool
    ) async throws -> (before: String, after: String) {
        let before = threeDot
            ? try await mergeBase(worktreePath: worktreePath, baseRef: base, headRef: head)
            : try await resolveTwoDotLeftTree(worktreePath: worktreePath, base: base)
        let result = try await Process.git(["rev-parse", "--verify", "--quiet", head], cwd: worktreePath)
        let after = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitCode == 0, !after.isEmpty else {
            throw NSError(
                domain: "GitService.resolvedRangeTrees",
                code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: "Could not resolve range head \"\(head)\": \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"]
            )
        }
        return (before, after)
    }

    func firstParentOrEmptyTree(worktreePath: URL, sha: String) async throws -> String {
        let parentsResult = try await Process.git(
            ["rev-list", "--parents", "-n", "1", sha],
            cwd: worktreePath
        )
        guard parentsResult.exitCode == 0 else {
            throw NSError(
                domain: "GitService.commitContextSnapshot(sha:file:)",
                code: Int(parentsResult.exitCode),
                userInfo: [NSLocalizedDescriptionKey: parentsResult.stderr]
            )
        }
        let parts = parentsResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", omittingEmptySubsequences: true)
        if parts.count > 1 {
            return String(parts[1])
        }
        return "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    }

    private func blobLinesOrUnavailable(worktreePath: URL, ref: String, path: String) async throws -> DiffReviewFileContextLines {
        let blobSpec = ref == ":" ? ":\(path)" : "\(ref):\(path)"
        let result = try await Process.gitData(["show", blobSpec], cwd: worktreePath)
        guard result.exitCode == 0 else {
            return .unavailable
        }
        return Self.contextLinesOrUnavailable(from: result.stdout)
    }

    private func worktreeLinesOrUnavailable(worktreePath: URL, path: String) async throws -> DiffReviewFileContextLines {
        if worktreePath.isRemoteAlasPath { return .unavailable }
        let url = worktreePath.appendingPathComponent(path)
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
            return .available([destination])
        }
        do {
            let data = try Data(contentsOf: url)
            return Self.contextLinesOrUnavailable(from: data)
        } catch {
            return .unavailable
        }
    }

    private static func contextLinesOrUnavailable(from data: Data) -> DiffReviewFileContextLines {
        guard !data.contains(0),
              let text = String(data: data, encoding: .utf8) else {
            return .unavailable
        }
        return .available(splitContextLines(text))
    }

    private static func splitContextLines(_ text: String) -> [String] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    /// Parses diff stdout on a detached executor so callers awaited from the
    /// MainActor (SwiftUI `.task`) don't resume on main for tens of thousands
    /// of lines of synchronous string work — that's the freeze users see on
    /// large generated files / lockfiles even though the pane shows a loader.
    private static func parseOffMain(_ stdout: String) async -> ParsedDiff {
        await Task.detached(priority: .userInitiated) {
            DiffParser.parse(stdout)
        }.value
    }

    public func diff(worktreePath: URL, sha: String, file: String, originalPath: String? = nil) async throws -> ParsedDiff {
        try await diff(worktreePath: worktreePath, sha: sha, file: file,
                       originalPath: originalPath, maxOutputBytes: .max)
    }

    public func diff(worktreePath: URL, sha: String, file: String, originalPath: String?, maxOutputBytes: Int) async throws -> ParsedDiff {
        // Detect initial commit (no parent) so we can fall back to the empty
        // tree, mirroring the technique used in commitDetails. Empirically,
        // `<sha>^!` fails for parentless commits because `<sha>^` doesn't
        // resolve, and `git show --root` would emit a header we don't want
        // to feed to DiffParser. Use the explicit two-tree form against the
        // canonical empty-tree SHA so DiffParser sees a clean diff body.
        //
        // For merge commits, diff against the first parent — same first-
        // parent rule as commitDetails. `<sha>^1..<sha>` is the natural
        // range expression for this; equivalently `<sha>^1 <sha>` as the
        // two-tree form. We use the two-tree form for consistency.
        let parentsResult = try await Process.git(
            ["rev-list", "--parents", "-n", "1", sha],
            cwd: worktreePath
        )
        guard parentsResult.exitCode == 0 else {
            throw NSError(
                domain: "GitService.diff(sha:file:)",
                code: Int(parentsResult.exitCode),
                userInfo: [NSLocalizedDescriptionKey: parentsResult.stderr]
            )
        }
        let parts = parentsResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", omittingEmptySubsequences: true)
        let parentSha: String
        if parts.count > 1 {
            parentSha = String(parts[1])     // first parent
        } else {
            parentSha = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"   // canonical empty tree
        }

        // Always enable rename/copy detection so the diff header reflects
        // the same classification the file list shows, and ALWAYS include
        // the old path in the pathspec when one was provided — empirically
        // `git diff -M -C <parent> <sha> -- <new>` strips the copy header
        // and renders a copy as a full new-file addition, so we need both
        // paths in the pathspec to keep the "copy from old" header. The
        // resulting multi-file diff (for copies, since the source still
        // exists with its own modifications) is then sliced down to just
        // the requested file's section before handing it to DiffParser.
        // See commitDetails for the rationale on -c core.quotePath=false.
        var args: [String] = ["--literal-pathspecs", "-c", "core.quotePath=false",
                              "diff", "--no-color", "-M", "-C", parentSha, sha, "--", file]
        if maxOutputBytes != .max {
            // Bounded peer reads only inspect blobs, without invoking drivers.
            args.insert(contentsOf: ["--no-ext-diff", "--no-textconv"], at: 4)
        }
        if let originalPath { args.append(originalPath) }
        let result = try await Process.gitCapped(args, cwd: worktreePath, maxOutputBytes: maxOutputBytes)
        guard result.stdoutTruncated || result.exitCode == 0 else {
            throw NSError(
                domain: "GitService.diff(sha:file:)",
                code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: result.stderr]
            )
        }
        let stdout = Self.sliceDiffForFile(result.stdout, file: file)
        guard !(result.stdoutTruncated && stdout.isEmpty) else {
            throw ProcessError.nonZeroExit(
                result.exitCode,
                "diff for \(file) exceeded the size cap before its section was captured")
        }
        return await Task.detached(priority: .userInitiated) {
            DiffParser.parse(stdout)
        }.value
    }

    /// Per-file diff for a commit range. Two-dot (`threeDot == false`) diffs
    /// `base` against `head`; three-dot diffs the merge-base of `base`/`head`
    /// against `head`. Mirrors `diff(worktreePath:sha:file:)`: the multi-file
    /// output (copies) is sliced down to the requested file before parsing.
    public func rangeDiff(worktreePath: URL, base: String, head: String, threeDot: Bool, file: String, originalPath: String? = nil) async throws -> ParsedDiff {
        let revisions = try await resolvedRangeTrees(
            worktreePath: worktreePath,
            base: base,
            head: head,
            threeDot: threeDot
        )
        return try await rangeDiff(
            worktreePath: worktreePath,
            revisions: revisions,
            file: file,
            originalPath: originalPath
        )
    }

    public func rangeDiff(
        worktreePath: URL,
        revisions: (before: String, after: String),
        file: String,
        originalPath: String? = nil
    ) async throws -> ParsedDiff {
        try await rangeDiff(worktreePath: worktreePath, revisions: revisions, file: file,
                            originalPath: originalPath, maxOutputBytes: .max)
    }

    /// A bounded read, as `diff(worktreePath:sha:file:originalPath:maxOutputBytes:)`.
    public func rangeDiff(
        worktreePath: URL,
        revisions: (before: String, after: String),
        file: String,
        originalPath: String?,
        maxOutputBytes: Int
    ) async throws -> ParsedDiff {
        var args: [String] = ["-c", "core.quotePath=false",
                              "diff", "--no-color", "-M", "-C", revisions.before, revisions.after, "--", file]
        if maxOutputBytes != .max {
            // Bounded peer reads take paths literally and only inspect blobs, without invoking drivers.
            args.insert("--literal-pathspecs", at: 0)
            args.insert(contentsOf: ["--no-ext-diff", "--no-textconv"], at: 4)
        }
        if let originalPath { args.append(originalPath) }
        let result = try await Process.gitCapped(args, cwd: worktreePath, maxOutputBytes: maxOutputBytes)
        guard result.stdoutTruncated || result.exitCode == 0 else {
            throw NSError(
                domain: "GitService.rangeDiff",
                code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: result.stderr]
            )
        }
        let stdout = Self.sliceDiffForFile(result.stdout, file: file)
        guard !(result.stdoutTruncated && stdout.isEmpty) else {
            throw ProcessError.nonZeroExit(
                result.exitCode,
                "diff for \(file) exceeded the size cap before its section was captured")
        }
        return await Task.detached(priority: .userInitiated) {
            DiffParser.parse(stdout)
        }.value
    }

    /// Given a multi-file `git diff` output and a target path, return only
    /// the slice of lines belonging to the section whose new-side path
    /// matches `file`. Sections start with `diff --git a/X b/Y`. When the
    /// target file is not present in any section, returns the empty string
    /// (DiffParser yields zero hunks). When the diff has a single section
    /// (the common non-copy case) the whole output passes through.
    public static func sliceDiffForFile(_ raw: String, file: String) -> String {
        let lines = raw.components(separatedBy: "\n")
        let bMarker = "b/\(file)"
        // Git quotes AND escapes the whole `b/<path>` header token (wrapping
        // it in `"..."`) when the path contains a byte that always needs
        // escaping — a tab, newline, double quote, or backslash — REGARDLESS
        // of `core.quotePath` (that setting only suppresses quoting for
        // non-ASCII bytes; every caller of this function already passes
        // `-c core.quotePath=false`, which covers that case, but not this
        // one). Without also matching that quoted form, a renamed/copied
        // destination containing one of those bytes would never match any
        // section here, silently returning an empty diff despite real hunks.
        let quotedBMarker = Self.gitEscapedPathIfNeeded(file).map { "\"b/\($0)\"" }
        var sections: [(matches: Bool, lines: [String])] = []
        var current: (matches: Bool, lines: [String])? = nil
        for line in lines {
            if line.hasPrefix("diff --git ") {
                if let c = current { sections.append(c) }
                let matches = line.hasSuffix(" " + bMarker)
                    || quotedBMarker.map { line.hasSuffix(" " + $0) } == true
                current = (matches: matches, lines: [line])
            } else if current != nil {
                current!.lines.append(line)
            }
        }
        if let c = current { sections.append(c) }
        let kept = sections.first(where: { $0.matches })?.lines ?? []
        return kept.joined(separator: "\n")
    }

    /// Mirrors the ESCAPING half of git's `quote_c_style` (not the
    /// surrounding `"..."` wrapping, which the caller adds) for the bytes
    /// that always trigger quoting regardless of `core.quotePath`: double
    /// quote, backslash, and control characters. `core.quotePath=false`
    /// only suppresses quoting for non-ASCII bytes — irrelevant here, since
    /// this only handles the bytes that setting does NOT affect. Returns
    /// nil when `path` contains none of those bytes (git leaves such names
    /// completely unquoted, matching `sliceDiffForFile`'s plain match).
    public static func gitEscapedPathIfNeeded(_ path: String) -> String? {
        var needsQuoting = false
        var bytes: [UInt8] = []
        for byte in path.utf8 {
            switch byte {
            case 0x22:   // "
                bytes += Array("\\\"".utf8)
                needsQuoting = true
            case 0x5C:   // \
                bytes += Array("\\\\".utf8)
                needsQuoting = true
            case 0x07:
                bytes += Array("\\a".utf8)
                needsQuoting = true
            case 0x08:
                bytes += Array("\\b".utf8)
                needsQuoting = true
            case 0x0C:
                bytes += Array("\\f".utf8)
                needsQuoting = true
            case 0x0A:
                bytes += Array("\\n".utf8)
                needsQuoting = true
            case 0x0D:
                bytes += Array("\\r".utf8)
                needsQuoting = true
            case 0x09:
                bytes += Array("\\t".utf8)
                needsQuoting = true
            case 0x0B:
                bytes += Array("\\v".utf8)
                needsQuoting = true
            case 0x00...0x06, 0x0E...0x1F, 0x7F:
                bytes += Array(String(format: "\\%03o", byte).utf8)
                needsQuoting = true
            default:
                bytes.append(byte)
            }
        }
        guard needsQuoting else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func fileTree(worktreePath: URL, statusEntries: [ChangedFile]) async throws -> [FileTreeNode] {
        let visiblePaths = try await gitVisibleFilePaths(worktreePath: worktreePath)
        var paths = Set(visiblePaths)
        var badges: [String: String] = [:]
        var visibility: [String: FileVisibility] = [:]
        var directories = Set<String>()
        var lazyDirectories = Set<String>()

        for entry in statusEntries {
            badges[entry.path] = entry.status
            if entry.status == "A" {
                visibility[entry.path] = .untracked
            }
        }

        if !worktreePath.isRemoteAlasPath {
            do {
            let rootEntries = try FileManager.default.contentsOfDirectory(
                at: worktreePath,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: []
            )
            let excludedSources = try await excludedSourcePaths(worktreePath: worktreePath)
            let candidateRootEntries = rootEntries.compactMap { url -> RootIgnoreCandidate? in
                let rel = url.lastPathComponent
                guard rel != ".git", !paths.contains(rel) else { return nil }
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                return RootIgnoreCandidate(path: rel, isDirectory: isDirectory)
            }
            let rootVisibility = try await ignoredOrExcludedVisibility(
                candidates: candidateRootEntries,
                worktreePath: worktreePath,
                excludedSourcePaths: excludedSources
            )

            for candidate in candidateRootEntries {
                let rel = candidate.path
                guard let kind = rootVisibility[rel] else { continue }
                visibility[rel] = kind
                if candidate.isDirectory {
                    directories.insert(rel)
                    guard !hasVisibleDescendant(of: rel, in: paths) else { continue }
                    lazyDirectories.insert(rel)
                }
                paths.insert(rel)
            }

            // Non-lazy ignored/excluded directories still have tracked
            // descendants in `paths`.  The tree builder only knows a
            // node's visibility from the dict, so intermediate sub-
            // directory segments (e.g. ".build/nested") that aren't in
            // the dict default to .tracked, causing a brief visual
            // flicker when the tree refreshes.  Propagate the root
            // visibility to those intermediate directory segments.
            for candidate in candidateRootEntries where candidate.isDirectory {
                let rel = candidate.path
                guard let kind = rootVisibility[rel],
                      !lazyDirectories.contains(rel) else { continue }
                let prefix = rel + "/"
                for p in paths where p.hasPrefix(prefix) {
                    let parts = p.dropFirst(prefix.count).split(separator: "/")
                    guard parts.count > 1 else { continue }
                    var current = rel
                    for part in parts.dropLast() {
                        current += "/" + String(part)
                        if visibility[current] == nil {
                            visibility[current] = kind
                        }
                    }
                }
            }
            } catch {
                // Git-visible paths are still useful if the best-effort all-files
                // root scan or ignore classification fails.
                Self.logger.error("file tree root scan failed for \(worktreePath.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        let submodules = (try? await submodulePaths(worktreePath: worktreePath)) ?? []

        return FileTreeBuilder.build(
            paths: Array(paths),
            badges: badges,
            visibility: visibility,
            directories: directories,
            lazyDirectories: lazyDirectories,
            submodules: submodules
        )
    }

    public func submodulePaths(worktreePath: URL) async throws -> Set<String> {
        let result = try await Process.git(["ls-files", "--stage", "-z"], cwd: worktreePath)
        guard result.exitCode == 0 else { return [] }
        var paths = Set<String>()
        // With -z the format is: "<mode> <sha> <stage>\t<path>\0 ..."
        // — lines separated by \0 so paths with spaces are verbatim.
        let entries = result.stdout.split(separator: "\0", omittingEmptySubsequences: true)
        for entry in entries {
            guard let tab = entry.firstIndex(of: "\t") else { continue }
            let meta = String(entry[..<tab])
            let path = String(entry[entry.index(after: tab)...])
            let parts = meta.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 3, parts[0] == "160000" else { continue }
            paths.insert(path)
        }
        return paths
    }

    /// `badges` maps a worktree-relative path to its status letter (e.g.
    /// `"M"`, `"A"`, `"D"`), mirroring what `fileTree`'s ROOT listing already
    /// receives from `status(worktreePath:)`. Defaults to `[:]`; callers that
    /// want directory expansion badges to match the root listing should pass a
    /// real map.
    public func fileTreeChildren(worktreePath: URL, path: String, badges: [String: String] = [:]) async throws -> [FileTreeNode] {
        if worktreePath.isRemoteAlasPath {
            let prefix = path.isEmpty ? "" : path + "/"
            var paths = try await gitVisibleFilePaths(worktreePath: worktreePath)
                .filter { path.isEmpty || $0.hasPrefix(prefix) }
            // Snapshot before the remote-listing loop below starts appending
            // newly discovered (untracked/ignored) entries to `paths`, so
            // descendant lookups only ever see paths git already knows about.
            let gitVisiblePaths = Set(paths)
            var directories = Set<String>()
            for candidate in paths {
                let components = candidate.split(separator: "/")
                guard components.count > 1 else { continue }
                for index in 1 ..< components.count {
                    directories.insert(components.prefix(index).joined(separator: "/"))
                }
            }
            // Entries the remote directory listing surfaces that git itself
            // doesn't already know about (untracked, and — unlike
            // `gitVisibleFilePaths`, which excludes them — gitignored) need
            // the same ignore/exclude classification the local branch below
            // applies, so `.ignored`/`.excluded` names (e.g. `node_modules`,
            // `.env`) get filtered out at the wire boundary
            // (`AppState.remoteFileNodes`) instead of leaking their names to
            // the client.
            var ignoreCandidates: [RootIgnoreCandidate] = []
            if let host = RemoteHostRegistry.shared.host(forPath: worktreePath.path) {
                let directory = path.isEmpty ? worktreePath.path : worktreePath.appendingPathComponent(path).path
                for entry in try await RemoteFileStats.directoryEntries(host: host, worktreeRoot: worktreePath.path, path: directory)
                    where entry.name != ".git" {
                    let fullPath = path.isEmpty ? entry.name : path + "/" + entry.name
                    if entry.isDirectory { directories.insert(fullPath) }
                    if !paths.contains(fullPath) {
                        paths.append(fullPath)
                        if shouldClassifyRemotelyDiscoveredEntry(
                            fullPath: fullPath,
                            isDirectory: entry.isDirectory,
                            gitVisiblePaths: gitVisiblePaths
                        ) {
                            ignoreCandidates.append(RootIgnoreCandidate(path: fullPath, isDirectory: entry.isDirectory))
                        }
                    }
                }
            }
            var visibility: [String: FileVisibility] = [:]
            if !ignoreCandidates.isEmpty {
                let excludedSources = try await excludedSourcePaths(worktreePath: worktreePath)
                visibility = try await ignoredOrExcludedVisibility(
                    candidates: ignoreCandidates,
                    worktreePath: worktreePath,
                    excludedSourcePaths: excludedSources
                )
            }
            return Self.remoteChildNodes(
                of: path,
                paths: paths,
                directories: directories,
                badges: badges,
                visibility: visibility,
                submodules: (try? await submodulePaths(worktreePath: worktreePath)) ?? []
            )
        }
        let directory = worktreePath.appendingPathComponent(path)
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: []
        )

        var childPaths: [String] = []
        var directories = Set<String>()
        var lazyDirectories = Set<String>()
        var candidates: [RootIgnoreCandidate] = []

        for url in urls where url.lastPathComponent != ".git" {
            let rel = path.isEmpty ? url.lastPathComponent : "\(path)/\(url.lastPathComponent)"
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            childPaths.append(rel)
            candidates.append(RootIgnoreCandidate(path: rel, isDirectory: isDirectory))
            if isDirectory {
                directories.insert(rel)
                lazyDirectories.insert(rel)
            }
        }

        let excludedSources = try await excludedSourcePaths(worktreePath: worktreePath)
        let visiblePaths = Set(try await gitVisibleFilePaths(worktreePath: worktreePath))
        var visibility: [String: FileVisibility] = [:]
        let ignoredCandidates = candidates.filter { candidate in
            if visiblePaths.contains(candidate.path) {
                visibility[candidate.path] = .tracked
                return false
            }
            return true
        }
        let ignoredVisibility = try await ignoredOrExcludedVisibility(
            candidates: ignoredCandidates,
            worktreePath: worktreePath,
            excludedSourcePaths: excludedSources
        )
        visibility.merge(ignoredVisibility) { current, _ in current }
        for path in childPaths where visibility[path] == nil {
            visibility[path] = .tracked
        }

        let submodules = (try? await submodulePaths(worktreePath: worktreePath)) ?? []

        let built = FileTreeBuilder.build(
            paths: childPaths,
            badges: badges,
            visibility: visibility,
            directories: directories,
            lazyDirectories: lazyDirectories,
            submodules: submodules
        )
        guard !path.isEmpty else { return built }
        return Self.findFileTreeNode(path: path, in: built)?.children ?? []
    }

    /// One level of the remote Files tree: builds `paths` and returns the
    /// children of `path`, with every directory below it left lazy. `path`
    /// and its ancestors must stay eager: a lazy ancestor drops its subtree,
    /// so a nested folder would come back empty and never expand.
    public static func remoteChildNodes(
        of path: String,
        paths: [String],
        directories: Set<String>,
        badges: [String: String],
        visibility: [String: FileVisibility],
        submodules: Set<String>
    ) -> [FileTreeNode] {
        let lazyDirectories = path.isEmpty
            ? directories
            : directories.filter { $0 != path && !path.hasPrefix($0 + "/") }
        let built = FileTreeBuilder.build(
            paths: paths,
            badges: badges,
            visibility: visibility,
            directories: directories,
            lazyDirectories: lazyDirectories,
            submodules: submodules
        )
        guard !path.isEmpty else { return built }
        return findFileTreeNode(path: path, in: built)?.children ?? []
    }

    /// Files-tab listing for folder projects, which have no git: one directory
    /// level from the filesystem, every subdirectory loaded lazily on expand.
    public func plainDirectoryChildren(worktreePath: URL, path: String) async throws -> [FileTreeNode] {
        let directory = path.isEmpty ? worktreePath : worktreePath.appendingPathComponent(path)
        let entries: [(name: String, isDirectory: Bool)]
        if let host = RemoteHostRegistry.shared.host(forPath: worktreePath.path) {
            entries = try await RemoteFileStats.directoryEntries(
                host: host, worktreeRoot: worktreePath.path, path: directory.path)
        } else {
            entries = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: []
            ).map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) }
        }
        let prefix = path.isEmpty ? "" : path + "/"
        let paths = entries.map { prefix + $0.name }
        let directories = Set(entries.filter(\.isDirectory).map { prefix + $0.name })
        let built = FileTreeBuilder.build(
            paths: paths, badges: [:], directories: directories, lazyDirectories: directories)
        return path.isEmpty ? built : Self.findFileTreeNode(path: path, in: built)?.children ?? []
    }

    private static func findFileTreeNode(path: String, in nodes: [FileTreeNode]) -> FileTreeNode? {
        for node in nodes {
            if node.path == path {
                return node
            }
            if let children = node.children,
               let found = findFileTreeNode(path: path, in: children) {
                return found
            }
        }
        return nil
    }

    private func gitVisibleFilePaths(worktreePath: URL) async throws -> [String] {
        // `-c core.quotePath=false` plus `-z` keep non-ASCII (and
        // tab/newline-containing) filenames intact instead of git's default
        // octal-escaped, quoted rendering — mirrors `changedFilesAgainstRef`,
        // which needed the same fix for the Changes tab. This feeds the
        // root Files tree, so a quoted name here would show the wrong
        // (escaped) filename and fail to resolve when selected.
        let result = try await Process.git(
            ["-c", "core.quotePath=false", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            cwd: worktreePath
        )
        // A transport failure on an SSH worktree (disconnected helper, etc.)
        // produces a nonzero exit with empty stdout — parsing that as "zero
        // files" would make a real failure look like a successful, empty
        // repository instead of propagating as `.gitFailed`.
        guard result.exitCode == 0 else {
            throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
        }
        return result.stdout
            .components(separatedBy: "\0")
            .filter { !$0.isEmpty }
    }

    /// Whether `path` (worktree-relative) is covered by gitignore rules,
    /// including local excludes (`.git/info/exclude`, `core.excludesFile`).
    /// Used to reject reading or diffing a single path the client already
    /// knows about, mirroring the visibility filter that already keeps such
    /// paths out of the file tree entirely.
    ///
    /// Deliberately does NOT pass `--no-index`: that flag makes git ignore
    /// the index entirely, which would report a force-added tracked file
    /// (`git add -f`) matching a `.gitignore` pattern as "ignored" even
    /// though it's correctly shown as tracked in the Files/Changes tabs.
    /// Without the flag, git consults the index first, so a tracked path
    /// always reports as not ignored while a genuinely untracked, gitignored
    /// path still reports as ignored.
    ///
    /// `comparisonRef`, when given, exempts a path that existed there even
    /// if it's since been deleted (staged or committed): a deleted file is
    /// no longer in the CURRENT index, so without this exemption
    /// `check-ignore` falls back to matching purely by name and reports a
    /// legitimately-tracked-at-`comparisonRef`, since-deleted file as
    /// "ignored" whenever its name happens to match a `.gitignore` pattern
    /// — blocking its otherwise-correct deletion diff. Mirrors the
    /// force-added-tracked-file exemption above, extended to a ref instead
    /// of just the current index.
    public func isPathIgnored(worktreePath: URL, path: String, comparisonRef: String? = nil) async throws -> Bool {
        // `./` keeps a leading `:` a name: as pathspec magic (`:/x`, `:(top)x`)
        // it would check a different path than the one asked about.
        let result = try await Process.git(
            ["check-ignore", "-q", "--", path.hasPrefix("/") ? path : "./" + path],
            cwd: worktreePath
        )
        switch result.exitCode {
        case 0: break
        case 1: return false
        default: throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
        }
        if let comparisonRef, !comparisonRef.isEmpty {
            let existedAtRef = try await Process.git(
                ["cat-file", "-e", "\(comparisonRef):\(path)"], cwd: worktreePath)
            if existedAtRef.exitCode == 0 {
                return false
            }
        }
        return true
    }

    private struct RootIgnoreCandidate {
        let path: String
        let isDirectory: Bool

        public init(path: String, isDirectory: Bool) {
            self.path = path
            self.isDirectory = isDirectory
        }
    }

    private func ignoredOrExcludedVisibility(
        candidates: [RootIgnoreCandidate],
        worktreePath: URL,
        excludedSourcePaths: Set<String>
    ) async throws -> [String: FileVisibility] {
        guard !candidates.isEmpty else { return [:] }

        var queriedPathToRoot: [String: String] = [:]
        var inputPaths: [String] = []
        for candidate in candidates {
            inputPaths.append(candidate.path)
            queriedPathToRoot[candidate.path] = candidate.path
            if candidate.isDirectory {
                let directoryPath = "\(candidate.path)/"
                inputPaths.append(directoryPath)
                queriedPathToRoot[directoryPath] = candidate.path
            }
        }

        let result = try await Process.git(
            ["check-ignore", "--stdin", "--no-index", "-v", "-z"],
            cwd: worktreePath,
            stdin: inputPaths.joined(separator: "\0") + "\0"
        )
        // `check-ignore` exits 1 when NONE of the input paths matched an
        // ignore pattern — a legitimate, common result (an empty visibility
        // map is exactly right here), not a failure. Only >= 2 is fatal (a
        // dropped SSH connection, an invalid invocation): conflating that
        // with "nothing is ignored" would let every candidate default to
        // `.tracked` visibility and serialize names (e.g. `.env`) that
        // should have been hidden, or fail the whole request outright.
        guard result.exitCode <= 1 else {
            throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
        }

        var visibility: [String: FileVisibility] = [:]
        for entry in checkIgnoreMatches(result.stdout) {
            guard let root = queriedPathToRoot[entry.path] else { continue }
            guard !entry.pattern.hasPrefix("!") else { continue }
            let source = normalizedPath(entry.source, relativeTo: worktreePath)
            visibility[root] = excludedSourcePaths.contains(source) ? .excluded : .ignored
        }
        return visibility
    }

    private struct CheckIgnoreMatch {
        let source: String
        let pattern: String
        let path: String

        public init(source: String, pattern: String, path: String) {
            self.source = source
            self.pattern = pattern
            self.path = path
        }
    }

    private func checkIgnoreMatches(_ output: String) -> [CheckIgnoreMatch] {
        let fields = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var matches: [CheckIgnoreMatch] = []
        var index = 0
        while index + 3 < fields.count {
            matches.append(CheckIgnoreMatch(source: fields[index], pattern: fields[index + 2], path: fields[index + 3]))
            index += 4
        }
        return matches
    }

    private func hasVisibleDescendant(of root: String, in paths: Set<String>) -> Bool {
        let prefix = "\(root)/"
        return paths.contains { $0.hasPrefix(prefix) }
    }

    /// Whether an entry discovered only by listing the remote filesystem
    /// (i.e. not already known to git) should be run through
    /// `ignoredOrExcludedVisibility`.
    ///
    /// A directory that matches a `.gitignore` pattern can still contain a
    /// tracked, force-added (`git add -f`) descendant. Unlike the local/eager
    /// file tree — where `FileTreeNode.children` is a real nested array the
    /// native UI recurses into even when the parent is `.ignored` — the
    /// remote wire protocol's `RemoteFileNode` has no `children` field:
    /// directory contents are fetched lazily, one flat `listFiles` request
    /// per directory the client expands. If this directory is classified
    /// `.ignored`/`.excluded`, `AppState.remoteFileNodes` drops it from its
    /// PARENT's listing entirely, and the client can never issue the
    /// `listFiles` request that would reveal the tracked descendant — there
    /// is no way to "promote" that descendant up to reappear elsewhere.
    /// Skipping classification here instead lets the directory default to
    /// `.tracked` visibility (`FileTreeBuilder`'s default for any path with
    /// no explicit entry), keeping it expandable.
    public func shouldClassifyRemotelyDiscoveredEntry(
        fullPath: String,
        isDirectory: Bool,
        gitVisiblePaths: Set<String>
    ) -> Bool {
        !(isDirectory && hasVisibleDescendant(of: fullPath, in: gitVisiblePaths))
    }

    private func excludedSourcePaths(worktreePath: URL) async throws -> Set<String> {
        var paths: Set<String> = []

        let infoExclude = try await Process.git(
            ["rev-parse", "--git-path", "info/exclude"],
            cwd: worktreePath
        )
        if infoExclude.exitCode == 0 {
            let path = infoExclude.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty {
                paths.insert(normalizedPath(path, relativeTo: worktreePath))
            }
        }

        let result = try await Process.git(
            ["config", "--path", "--get", "core.excludesfile"],
            cwd: worktreePath
        )
        if result.exitCode == 0 {
            let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty {
                paths.insert(normalizedPath(path, relativeTo: worktreePath))
            }
        }
        if let defaultGlobalExcludes = defaultGlobalExcludesPath() {
            paths.insert(normalizedPath(defaultGlobalExcludes, relativeTo: worktreePath))
        }

        return paths
    }

    private func defaultGlobalExcludesPath() -> String? {
        if let xdgConfigHome = getenv("XDG_CONFIG_HOME").flatMap({ String(validatingCString: $0) }),
           !xdgConfigHome.isEmpty {
            return URL(fileURLWithPath: xdgConfigHome)
                .appendingPathComponent("git")
                .appendingPathComponent("ignore")
                .path
        }
        guard let home = getenv("HOME").flatMap({ String(validatingCString: $0) }),
              !home.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: home)
            .appendingPathComponent(".config")
            .appendingPathComponent("git")
            .appendingPathComponent("ignore")
            .path
    }

    private func normalizedPath(_ path: String, relativeTo base: URL) -> String {
        let url = path.hasPrefix("/")
            ? URL(fileURLWithPath: path)
            : base.appendingPathComponent(path)
        return url.standardizedFileURL.path
    }
}

extension GitService {
    public func commitDetails(at worktree: URL, sha: String) async throws -> CommitDetails {
        // Header line: <H>\u{1f}<h>\u{1f}<an>\u{1f}<ae>\u{1f}<aI>\u{1f}<P>\u{1f}<s>
        // Body follows on a new line after the RS sentinel \u{1e}.
        // Use the RS as an unambiguous separator since the body may contain blank lines.
        let format = "%H%x1f%h%x1f%an%x1f%ae%x1f%aI%x1f%P%x1f%s%n%x1e%n%b"
        let header = try await Process.git(
            ["show", "--no-patch", "--pretty=tformat:\(format)", sha],
            cwd: worktree
        )
        guard header.exitCode == 0 else {
            throw NSError(domain: "GitService.commitDetails", code: Int(header.exitCode),
                          userInfo: [NSLocalizedDescriptionKey: header.stderr])
        }

        let raw = header.stdout
        let parts = raw.components(separatedBy: "\n\u{1e}\n")
        let headerLine = parts.first ?? ""
        let body = (parts.count > 1 ? parts[1] : "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let fields = headerLine.split(separator: "\u{1f}", omittingEmptySubsequences: false)
        guard fields.count == 7 else {
            throw NSError(domain: "GitService.commitDetails", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "malformed git show output: \(fields.count) fields"])
        }
        let fullSha = String(fields[0])
        let shortSha = String(fields[1])
        let author = String(fields[2])
        let authorEmail = String(fields[3])
        let dateStr = String(fields[4])
        let parentsField = String(fields[5])
        let rawSubject = String(fields[6])

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let date = isoFormatter.date(from: dateStr) ?? Date(timeIntervalSince1970: 0)
        let (tag, subject) = CommitInfo.parseConventional(subject: rawSubject)

        let parents = parentsField
            .split(separator: " ")
            .map(String.init)

        // Files: two separate diff-tree calls.
        // Use the explicit two-tree form (<left> <right>) instead of the
        // single-sha form so that:
        //   • Merge commits: compare first parent vs. the merge commit.
        //     The single-sha form suppresses output for merges without -m.
        //   • Initial commits: compare the canonical empty-tree SHA vs. the
        //     commit. The --root flag only works with the single-sha form and
        //     is not needed here.
        // --numstat and --name-status are mutually exclusive when combined in a
        // single invocation, so we run them separately and merge the results.
        let emptyTreeSha = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
        let leftTree = parents.isEmpty ? emptyTreeSha : "\(sha)^1"
        let files = try await changedFiles(worktree: worktree, leftTree: leftTree, rightTree: sha)

        let info = CommitInfo(
            sha: fullSha,
            shortSha: shortSha,
            author: author,
            authorInitials: CommitInfo.initials(for: author),
            date: date,
            subject: subject,
            rawSubject: rawSubject,
            body: body,
            conventionalTag: tag,
            filesChanged: files.count,
            insertions: files.reduce(0) { $0 + $1.add },
            deletions: files.reduce(0) { $0 + $1.del }
        )

        return CommitDetails(
            info: info,
            body: body,
            authorEmail: authorEmail,
            parents: parents,
            files: files
        )
    }

    /// Lists changed files between two trees using the two diff-tree passes
    /// (numstat + name-status) merged into ordered `CommitChangedFile`s. Shared
    /// by `commitDetails` and `rangeChangedFiles`.
    private func changedFiles(worktree: URL, leftTree: String, rightTree: String) async throws -> [CommitChangedFile] {
        async let numstatResult = Process.git(
            ["-c", "core.quotePath=false",
             "diff-tree", "--no-commit-id", "-r", "-M", "-C", "--no-color", "--numstat", "-z", leftTree, rightTree],
            cwd: worktree
        )
        async let nameStatusResult = Process.git(
            ["-c", "core.quotePath=false",
             "diff-tree", "--no-commit-id", "-r", "-M", "-C", "--no-color", "--name-status", "-z", leftTree, rightTree],
            cwd: worktree
        )
        let numstatOut = try await numstatResult
        let nameStatusOut = try await nameStatusResult

        guard numstatOut.exitCode == 0 else {
            throw NSError(domain: "GitService.changedFiles", code: Int(numstatOut.exitCode),
                          userInfo: [NSLocalizedDescriptionKey: numstatOut.stderr])
        }
        guard nameStatusOut.exitCode == 0 else {
            throw NSError(domain: "GitService.changedFiles", code: Int(nameStatusOut.exitCode),
                          userInfo: [NSLocalizedDescriptionKey: nameStatusOut.stderr])
        }

        let counts = Self.parseNumstatZOutput(numstatOut.stdout)
        let entries = Self.parseNameStatusZOutput(nameStatusOut.stdout)
        return entries.ordered.map { path in
            CommitChangedFile(
                path: path,
                originalPath: entries.original[path],
                status: entries.status[path] ?? "M",
                add: counts.add[path] ?? 0,
                del: counts.del[path] ?? 0
            )
        }
    }

    /// Lists changed files for a commit range. Two-dot (`threeDot == false`)
    /// compares `base` directly against `head`; three-dot uses the merge-base of
    /// `base` and `head` as the left tree (branch-comparison semantics).
    public func rangeChangedFiles(at worktree: URL, base: String, head: String, threeDot: Bool) async throws -> [CommitChangedFile] {
        let revisions = try await resolvedRangeTrees(
            worktreePath: worktree,
            base: base,
            head: head,
            threeDot: threeDot
        )
        return try await changedFiles(worktree: worktree, leftTree: revisions.before, rightTree: revisions.after)
    }

    /// Returns the list of staged (index vs HEAD) changed files in the same
    /// `[CommitChangedFile]` shape that `commitDetails` produces.
    ///
    /// - Probes `hasHead` first; on an unborn branch (no HEAD) it diffs the
    ///   index against the canonical empty-tree SHA so the initial-commit
    ///   workflow works correctly.
    /// - Runs `--name-status -z` and `--numstat -z` in parallel, then merges.
    /// - Unparseable lines are logged and skipped rather than throwing.
    public func stagedChangedFiles(at worktreePath: URL) async throws -> [CommitChangedFile] {
        let head = try await hasHead(worktreePath: worktreePath)
        // Against the empty tree when no HEAD exists (unborn branch).
        let baseArgs: [String] = head
            ? ["-c", "core.quotePath=false", "diff", "--cached", "HEAD"]
            : ["-c", "core.quotePath=false", "diff", "--cached",
               "4b825dc642cb6eb9a060e54bf8d69288fbee4904"]

        async let nameStatusResult = Process.git(
            baseArgs + ["--name-status", "-z"],
            cwd: worktreePath
        )
        async let numstatResult = Process.git(
            baseArgs + ["--numstat", "-z"],
            cwd: worktreePath
        )
        let nameStatus = try await nameStatusResult
        let numstat   = try await numstatResult

        guard nameStatus.exitCode == 0 else {
            throw NSError(
                domain: "GitService.stagedChangedFiles",
                code: Int(nameStatus.exitCode),
                userInfo: [NSLocalizedDescriptionKey: nameStatus.stderr]
            )
        }
        guard numstat.exitCode == 0 else {
            throw NSError(
                domain: "GitService.stagedChangedFiles",
                code: Int(numstat.exitCode),
                userInfo: [NSLocalizedDescriptionKey: numstat.stderr]
            )
        }

        let (addByPath, delByPath) = Self.parseNumstatZOutput(numstat.stdout)
        let (statusByPath, originalByPath, ordered) = Self.parseNameStatusZOutput(nameStatus.stdout)

        return ordered.map { path in
            CommitChangedFile(
                path: path,
                originalPath: originalByPath[path],
                status: statusByPath[path] ?? "M",
                add: addByPath[path] ?? 0,
                del: delByPath[path] ?? 0
            )
        }
    }

    /// Parses the NUL-separated token stream produced by `git diff ...
    /// --numstat -z` (with `-c core.quotePath=false` so non-ASCII paths
    /// aren't octal-escaped), returning per-path added/deleted line counts.
    ///
    /// Format per entry (NUL-separated fields within each record):
    ///   "<add>\t<del>\t<path>\0"   (ordinary files)
    ///   "<add>\t<del>\t\0<oldPath>\0<newPath>\0"  (renames/copies)
    /// The -z flag separates records with NUL; this splits on NUL and then
    /// handles the tab-delimited first element per record.
    ///
    /// Extracted from `stagedChangedFiles` so the remote-changes surface
    /// (`GitService+RemoteChanges.swift`) can reuse the same
    /// already-hardened parsing instead of duplicating it.
    public static func parseNumstatZOutput(_ stdout: String) -> (add: [String: Int], del: [String: Int]) {
        var addByPath: [String: Int] = [:]
        var delByPath: [String: Int] = [:]

        // With -z the stream is NUL-terminated. Split and process tokens.
        let tokens = stdout.components(separatedBy: "\0").filter { !$0.isEmpty }
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            // Split on the first two tabs only so paths containing tab
            // characters survive intact. Format is `<adds>\t<dels>\t<path>`;
            // the trailing path field may itself contain tabs.
            let parts = token.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3 else { i += 1
            continue }
            let addStr = parts[0]
            let delStr = parts[1]
            let pathField = parts[2]

            let newPath: String
            if pathField.isEmpty {
                // Rename/copy: next two tokens are old and new path.
                guard i + 2 < tokens.count else { i += 1
                continue }
                // i+1 = old path, i+2 = new path
                newPath = tokens[i + 2]
                i += 3
            } else {
                newPath = pathField
                i += 1
            }
            addByPath[newPath] = (addStr == "-") ? 0 : (Int(addStr) ?? 0)
            delByPath[newPath] = (delStr == "-") ? 0 : (Int(delStr) ?? 0)
        }
        return (addByPath, delByPath)
    }

    /// Parses the NUL-separated token stream produced by `git diff ...
    /// --name-status -z` (with `-c core.quotePath=false`), returning
    /// per-path status letters, rename/copy source paths, and first-seen
    /// path order.
    ///
    /// Format: "<status>\0<path>\0"  (ordinary)
    ///         "<status>\0<oldPath>\0<newPath>\0"  (R/C)
    ///
    /// Extracted from `stagedChangedFiles` so the remote-changes surface
    /// (`GitService+RemoteChanges.swift`) can reuse the same
    /// already-hardened parsing instead of duplicating it.
    public static func parseNameStatusZOutput(
        _ stdout: String
    ) -> (status: [String: String], original: [String: String], ordered: [String]) {
        var statusByPath: [String: String] = [:]
        var originalByPath: [String: String] = [:]
        var ordered: [String] = []
        var orderedSet: Set<String> = []

        let tokens = stdout.components(separatedBy: "\0").filter { !$0.isEmpty }
        var i = 0
        while i < tokens.count {
            let statusField = tokens[i]
            guard !statusField.isEmpty else { i += 1
            continue }
            let statusLetter = String(statusField.prefix(1))
            if statusLetter == "R" || statusLetter == "C" {
                guard i + 2 < tokens.count else { i += 1
                continue }
                let oldPath = tokens[i + 1]
                let newPath = tokens[i + 2]
                statusByPath[newPath] = statusLetter
                originalByPath[newPath] = oldPath
                if orderedSet.insert(newPath).inserted { ordered.append(newPath) }
                i += 3
            } else {
                guard i + 1 < tokens.count else { i += 1
                continue }
                let path = tokens[i + 1]
                statusByPath[path] = statusLetter
                if orderedSet.insert(path).inserted { ordered.append(path) }
                i += 2
            }
        }
        return (statusByPath, originalByPath, ordered)
    }
}

extension GitService {
    /// How `commitsAhead` chooses the ref it compares `HEAD` against.
    /// - `upstreamThenBase`: use the branch's own upstream `@{u}` when it
    ///   resolves, otherwise the base branch (origin-qualified, then local).
    /// - `baseOriginFirst`: never use `@{u}`; prefer `origin/<base>`, then
    ///   local `<base>`. Rebase-stable ("Auto").
    /// - `baseLocalFirst`: never use `@{u}`; prefer local `<base>`, then
    ///   `origin/<base>` ("Manual").
    public enum BaseResolution: Equatable, Sendable {
        case upstreamThenBase
        case baseOriginFirst
        case baseLocalFirst
    }

    /// Commits on the current branch but not on a comparison ref, using a
    /// 2-step cascade to pick the ref:
    ///   1. `@{u}..HEAD` if an upstream tracking branch is configured.
    ///   2. `<baseBranch>..HEAD` if `baseBranch` is supplied and resolves
    ///      locally (covers fresh branches with no remote upstream).
    ///   3. Returns `([], nil)` when neither resolves — detached HEAD,
    ///      orphan branches, etc.
    ///
    /// One `git log` invocation parses subject + author + ISO date +
    /// per-commit numstat in a single pass to avoid N round-trips.
    public func commitsAhead(
        at worktree: URL,
        baseBranch: String? = nil,
        resolution: BaseResolution = .upstreamThenBase
    ) async throws -> (commits: [CommitInfo], comparisonRef: String?) {
        // Step 1: Resolve upstream first. `--symbolic-full-name @{u}` returns
        // `refs/remotes/origin/main`; `--abbrev-ref @{u}` returns
        // `origin/main`. Use the abbreviated form for display.
        var upstreamName: String? = nil
        if resolution == .upstreamThenBase {
            let up = try await Process.git(
                ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
                cwd: worktree
            )
            if up.exitCode == 0 {
                let candidate = up.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && candidate != "@{u}" {
                    upstreamName = candidate
                }
            }
        }

        // Step 2: If no upstream ref was chosen, resolve the base branch.
        // Slash-named bases are ambiguous, so always resolve local first for
        // them; simple names follow the requested preference.
        func refExists(_ ref: String) async throws -> Bool {
            let r = try await Process.git(["show-ref", "--verify", "--quiet", ref], cwd: worktree)
            return r.exitCode == 0
        }
        var baseName: String? = nil
        if upstreamName == nil, let base = baseBranch, !base.isEmpty {
            if base.contains("/") {
                // Auto prefers the canonical remote ref even for slash-named
                // bases (e.g. `release/1.0`), so a stale local branch of the
                // same name doesn't reintroduce rebase instability. Other
                // resolutions keep the local-first behavior for ambiguous
                // slash names.
                if resolution == .baseOriginFirst, try await refExists("refs/remotes/origin/\(base)") {
                    baseName = "origin/\(base)"
                } else if try await refExists("refs/heads/\(base)") {
                    baseName = base
                } else if try await refExists("refs/remotes/\(base)") {
                    baseName = base
                }
            }
            if baseName == nil {
                let localExists = try await refExists("refs/heads/\(base)")
                let originExists = try await refExists("refs/remotes/origin/\(base)")
                switch resolution {
                case .baseLocalFirst:
                    if localExists { baseName = base }
                    else if originExists { baseName = "origin/\(base)" }
                case .baseOriginFirst, .upstreamThenBase:
                    if originExists { baseName = "origin/\(base)" }
                    else if localExists { baseName = base }
                }
            }
        }

        // Step 3: If neither resolves, bail out.
        guard let comparisonRef = upstreamName ?? baseName else {
            return ([], nil)
        }

        // %x1f = ASCII 0x1f (unit separator), %x1e = 0x1e (record
        // separator), %x1d = 0x1d (group separator). Avoids collisions with
        // most message text while keeping the body separate from numstat rows.
        //
        // Place %x1e at the START of each commit's format line (using
        // tformat: so git appends a LF after each record). Splitting on
        // \x1e then yields one empty leading piece followed by one piece
        // per commit, each containing:
        //   <sha>\x1f<short>\x1f<author-name>\x1f<author-iso-date>\x1f<subject>\x1f<body>\x1d
        //   \n                        ← blank separator between header and numstat
        //   <numstat lines: "A\tD\tpath" each>
        let format = "%x1e%H%x1f%h%x1f%an%x1f%aI%x1f%s%x1f%b%x1d"
        let log = try await Process.git(
            ["log", "\(comparisonRef)..HEAD", "--pretty=tformat:\(format)", "--numstat"],
            cwd: worktree
        )
        guard log.exitCode == 0 else {
            return ([], comparisonRef)
        }

        let records = log.stdout
            .split(separator: "\u{1e}", omittingEmptySubsequences: true)
            .map { String($0) }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        var commits: [CommitInfo] = []
        for record in records {
            let trimmed = record.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let sections = trimmed.split(separator: "\u{1d}", maxSplits: 1, omittingEmptySubsequences: false)
            guard let headerLine = sections.first else { continue }
            let numstatText = sections.count > 1 ? String(sections[1]) : ""
            let lines = numstatText.split(separator: "\n", omittingEmptySubsequences: false)
            let fields = headerLine.split(separator: "\u{1f}", maxSplits: 5, omittingEmptySubsequences: false)
            guard fields.count == 6 else { continue }
            let sha = String(fields[0])
            let short = String(fields[1])
            let author = String(fields[2])
            let dateStr = String(fields[3])
            let rawSubject = String(fields[4])
            let body = String(fields[5]).trimmingCharacters(in: .whitespacesAndNewlines)
            let date = isoFormatter.date(from: dateStr) ?? Date(timeIntervalSince1970: 0)
            let (tag, subject) = CommitInfo.parseConventional(subject: rawSubject)

            // Numstat lines: tab-separated "adds\tdels\tpath". For
            // binary files git emits "-" for adds/dels; we count those
            // files but treat their numbers as 0.
            var filesChanged = 0
            var adds = 0
            var dels = 0
            for line in lines.dropFirst() {
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                if trimmedLine.isEmpty { continue }
                let parts = trimmedLine.split(separator: "\t", omittingEmptySubsequences: false)
                guard parts.count >= 3 else { continue }
                filesChanged += 1
                if let a = Int(parts[0]) { adds += a }
                if let d = Int(parts[1]) { dels += d }
            }

            commits.append(CommitInfo(
                sha: sha,
                shortSha: short,
                author: author,
                authorInitials: CommitInfo.initials(for: author),
                date: date,
                subject: subject,
                rawSubject: rawSubject,
                body: body,
                conventionalTag: tag,
                filesChanged: filesChanged,
                insertions: adds,
                deletions: dels
            ))
        }

        return (commits, comparisonRef)
    }

    /// Older history for the "Load older" affordance in the right sidebar.
    /// Returns up to `count` commits reachable from `beforeSha^`, following
    /// only the first parent so merge-side ancestry doesn't drown the list.
    /// Same record format as `commitsAhead`, so callers can reuse the same
    /// `CommitInfo` shape and the divider/dimming lives in the view layer.
    public func commitsOlder(worktreePath: URL, beforeSha: String, count: Int) async throws -> [CommitInfo] {
        try await loggedCommits(["\(beforeSha)^", "-n", String(count), "--first-parent"], at: worktreePath)
    }

    /// Up to `count` commits from `sha` itself back, following first parents.
    public func commitsFrom(worktreePath: URL, sha: String, count: Int) async throws -> [CommitInfo] {
        try await loggedCommits([sha, "-n", String(count), "--first-parent"], at: worktreePath)
    }

    /// Up to `count` of the commits `comparisonRef..HEAD` lists, after the first `skip`, in the order
    /// `commitsAhead` lists them, merges' second parents included.
    public func commitsAhead(worktreePath: URL, comparisonRef: String, skip: Int, count: Int) async throws -> [CommitInfo] {
        try await loggedCommits(
            ["\(comparisonRef)..HEAD", "--skip", String(max(skip, 0)), "-n", String(count)], at: worktreePath)
    }

    /// The commits `git log` lists for `selection`, each with its numstat totals.
    private func loggedCommits(_ selection: [String], at worktreePath: URL) async throws -> [CommitInfo] {
        let format = "%x1e%H%x1f%h%x1f%an%x1f%aI%x1f%s%x1f%b%x1d"
        let log = try await Process.git(
            ["log"] + selection + ["--pretty=tformat:\(format)", "--numstat"],
            cwd: worktreePath
        )
        guard log.exitCode == 0 else {
            throw NSError(
                domain: "GitService.commitsOlder",
                code: Int(log.exitCode),
                userInfo: [NSLocalizedDescriptionKey: log.stderr.isEmpty ? "git log failed" : log.stderr]
            )
        }

        let records = log.stdout
            .split(separator: "\u{1e}", omittingEmptySubsequences: true)
            .map { String($0) }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        var commits: [CommitInfo] = []
        for record in records {
            let trimmed = record.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let sections = trimmed.split(separator: "\u{1d}", maxSplits: 1, omittingEmptySubsequences: false)
            guard let headerLine = sections.first else { continue }
            let numstatText = sections.count > 1 ? String(sections[1]) : ""
            let lines = numstatText.split(separator: "\n", omittingEmptySubsequences: false)
            let fields = headerLine.split(separator: "\u{1f}", maxSplits: 5, omittingEmptySubsequences: false)
            guard fields.count == 6 else { continue }
            let sha = String(fields[0])
            let short = String(fields[1])
            let author = String(fields[2])
            let dateStr = String(fields[3])
            let rawSubject = String(fields[4])
            let body = String(fields[5]).trimmingCharacters(in: .whitespacesAndNewlines)
            let date = isoFormatter.date(from: dateStr) ?? Date(timeIntervalSince1970: 0)
            let (tag, subject) = CommitInfo.parseConventional(subject: rawSubject)

            var filesChanged = 0
            var adds = 0
            var dels = 0
            for line in lines.dropFirst() {
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                if trimmedLine.isEmpty { continue }
                let parts = trimmedLine.split(separator: "\t", omittingEmptySubsequences: false)
                guard parts.count >= 3 else { continue }
                filesChanged += 1
                if let a = Int(parts[0]) { adds += a }
                if let d = Int(parts[1]) { dels += d }
            }

            commits.append(CommitInfo(
                sha: sha,
                shortSha: short,
                author: author,
                authorInitials: CommitInfo.initials(for: author),
                date: date,
                subject: subject,
                rawSubject: rawSubject,
                body: body,
                conventionalTag: tag,
                filesChanged: filesChanged,
                insertions: adds,
                deletions: dels
            ))
        }
        return commits
    }

    public func fileHistory(worktreePath: URL, relativePath: String, limit: Int = 200) async throws -> [CommitInfo] {
        let boundedLimit = max(1, limit)
        let format = "%x1e%H%x1f%h%x1f%an%x1f%aI%x1f%s"
        let log = try await Process.git(
            ["log", "--follow", "-n", String(boundedLimit),
             "--pretty=tformat:\(format)", "--numstat", "--", relativePath],
            cwd: worktreePath
        )
        guard log.exitCode == 0 else {
            throw NSError(
                domain: "GitService.fileHistory",
                code: Int(log.exitCode),
                userInfo: [NSLocalizedDescriptionKey: log.stderr.isEmpty ? "git log failed" : log.stderr]
            )
        }
        return Self.parseFileHistoryCommitInfoRecords(log.stdout)
    }

    /// Up to `limit + 1` of `fileHistory`'s commits, so a caller can tell the
    /// list was cut, each with the file's path in that commit, which differs
    /// before a rename. `relativePath` is a literal path, never a pathspec.
    public func fileHistoryWithPaths(
        worktreePath: URL, relativePath: String, limit: Int
    ) async throws -> [(commit: CommitInfo, path: String)] {
        let format = "%x1e%H%x1f%h%x1f%an%x1f%aI%x1f%s"
        // `-z` leaves paths unquoted and gives a rename as `adds\tdels\t`, `old`, `new`.
        let log = try await Process.git(
            ["log", "--follow", "-z", "-n", String(max(1, limit) + 1),
             "--pretty=tformat:\(format)", "--numstat", "--", ":(literal)\(relativePath)"],
            cwd: worktreePath
        )
        guard log.exitCode == 0 else {
            throw NSError(
                domain: "GitService.fileHistory",
                code: Int(log.exitCode),
                userInfo: [NSLocalizedDescriptionKey: log.stderr.isEmpty ? "git log failed" : log.stderr]
            )
        }
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        // A commit with no numstat line keeps the path of the commit after it.
        var path = relativePath
        var entries: [(commit: CommitInfo, path: String)] = []
        for record in log.stdout.split(separator: "\u{1e}") {
            var tokens = record.split(separator: "\0", omittingEmptySubsequences: false)[...]
            guard let header = tokens.popFirst() else { continue }
            let fields = header.split(separator: "\u{1f}", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5 else { continue }
            var adds = 0, dels = 0, filesChanged = 0
            while let token = tokens.popFirst() {
                // The first numstat line follows the header's newline.
                let parts = (token.first == "\n" ? token.dropFirst() : token)
                    .split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3 else { continue }
                filesChanged += 1
                adds += Int(parts[0]) ?? 0
                dels += Int(parts[1]) ?? 0
                if !parts[2].isEmpty {
                    path = String(parts[2])
                } else if tokens.count >= 2 {
                    tokens.removeFirst()
                    path = String(tokens.removeFirst())
                }
            }
            let author = String(fields[2])
            let (tag, subject) = CommitInfo.parseConventional(subject: String(fields[4]))
            entries.append((CommitInfo(
                sha: String(fields[0]),
                shortSha: String(fields[1]),
                author: author,
                authorInitials: CommitInfo.initials(for: author),
                date: isoFormatter.date(from: String(fields[3])) ?? Date(timeIntervalSince1970: 0),
                subject: subject,
                rawSubject: String(fields[4]),
                conventionalTag: tag,
                filesChanged: filesChanged,
                insertions: adds,
                deletions: dels
            ), path))
        }
        return entries
    }

    private static func parseFileHistoryCommitInfoRecords(_ stdout: String) -> [CommitInfo] {
        let records = stdout
            .split(separator: "\u{1e}", omittingEmptySubsequences: true)
            .map { String($0) }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        var commits: [CommitInfo] = []
        for record in records {
            let trimmed = record.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
            guard let headerLine = lines.first else { continue }
            let fields = headerLine.split(separator: "\u{1f}", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5 else { continue }
            let sha = String(fields[0])
            let short = String(fields[1])
            let author = String(fields[2])
            let dateStr = String(fields[3])
            let rawSubject = String(fields[4])
            let date = isoFormatter.date(from: dateStr) ?? Date(timeIntervalSince1970: 0)
            let (tag, subject) = CommitInfo.parseConventional(subject: rawSubject)

            var filesChanged = 0
            var adds = 0
            var dels = 0
            for line in lines.dropFirst() {
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                if trimmedLine.isEmpty { continue }
                let parts = trimmedLine.split(separator: "\t", omittingEmptySubsequences: false)
                guard parts.count >= 3 else { continue }
                filesChanged += 1
                if let a = Int(parts[0]) { adds += a }
                if let d = Int(parts[1]) { dels += d }
            }

            commits.append(CommitInfo(
                sha: sha,
                shortSha: short,
                author: author,
                authorInitials: CommitInfo.initials(for: author),
                date: date,
                subject: subject,
                conventionalTag: tag,
                filesChanged: filesChanged,
                insertions: adds,
                deletions: dels
            ))
        }
        return commits
    }
}

extension GitService {
    /// One probe of HEAD's behind-count against an arbitrary ref. Used both
    /// for "behind base" (origin/main) and "behind upstream" (origin/<branch>).
    public struct BehindStatus: Equatable, Sendable {
        public let ref: String      // e.g. "origin/main" or "origin/my-feature"
        public let sha: String      // SHA of ref at probe time
        public let count: Int       // git rev-list --count HEAD..<ref>
        public let probedAt: Date

        public init(ref: String, sha: String, count: Int, probedAt: Date) {
            self.ref = ref
            self.sha = sha
            self.count = count
            self.probedAt = probedAt
        }
    }

    /// Errors emitted by `behindStatus`. Either git invocation can fail
    /// (e.g. ref disappeared between resolution and the probe).
    public enum BehindStatusError: Error, Equatable, Sendable {
        case revParseFailed(stderr: String)
        case revListFailed(stderr: String)
    }

    /// Reads the current branch name for a worktree. Returns empty string
    /// when HEAD is detached or the branch is unborn (no commits yet).
    public func currentBranch(worktreePath: URL) async throws -> String {
        let result = try await Process.git(
            ["symbolic-ref", "--short", "-q", "HEAD"],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else { return "" }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the current HEAD SHA for the worktree.
    public func revParseHEAD(worktreePath: URL) async throws -> String {
        let result = try await Process.git(
            ["rev-parse", "HEAD"],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else {
            throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the full SHA of the current HEAD commit for the given worktree.
    public func headSHA(at worktree: URL) async throws -> String {
        let result = try await Process.git(["rev-parse", "HEAD"], cwd: worktree)
        guard result.exitCode == 0 else {
            throw NSError(domain: "GitService.headSHA", code: Int(result.exitCode),
                          userInfo: [NSLocalizedDescriptionKey: result.stderr])
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves an arbitrary revision (branch name, ref, or SHA) to its commit
    /// SHA. Used to pin a branch-comparison base to an immutable revision so a
    /// stored review keeps the same merge base even if the branch advances.
    public func resolveRevision(at worktree: URL, ref: String) async throws -> String {
        let result = try await Process.git(["rev-parse", "--verify", "\(ref)^{commit}"], cwd: worktree)
        let resolved = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitCode == 0, !resolved.isEmpty else {
            throw NSError(domain: "GitService.resolveRevision", code: Int(result.exitCode),
                          userInfo: [NSLocalizedDescriptionKey: result.stderr])
        }
        return resolved
    }

    /// Resolves the base ref to compare against for a given worktree.
    /// Returns nil when neither `origin/<base>`, `refs/remotes/<base>`, nor local `<base>` exists.
    /// `remote == nil` means "no fetch path; use the local ref as-is".
    public func resolveBaseRef(
        worktreePath: URL,
        baseBranch: String,
        preferLocal: Bool = false
    ) async throws -> (remote: String?, baseRef: String, fetchBranch: String?)? {
        guard !baseBranch.isEmpty else { return nil }

        if baseBranch.contains("/") {
            let localCheck = try await Process.git(
                ["show-ref", "--verify", "--quiet", "refs/heads/\(baseBranch)"],
                cwd: worktreePath
            )
            if localCheck.exitCode == 0 {
                return (remote: nil, baseRef: baseBranch, fetchBranch: nil)
            }

            let directRef = "refs/remotes/\(baseBranch)"
            let directCheck = try await Process.git(
                ["show-ref", "--verify", "--quiet", directRef],
                cwd: worktreePath
            )
            if directCheck.exitCode == 0 {
                let remoteBranch = try await splitRemoteQualifiedRef(baseBranch, worktreePath: worktreePath)
                return (remote: remoteBranch.remote, baseRef: baseBranch, fetchBranch: remoteBranch.branch)
            }
        }

        if preferLocal {
            let localCheck = try await Process.git(
                ["show-ref", "--verify", "--quiet", "refs/heads/\(baseBranch)"],
                cwd: worktreePath
            )
            if localCheck.exitCode == 0 {
                return (remote: nil, baseRef: baseBranch, fetchBranch: nil)
            }
        }

        // Prefer origin/<base> for configured defaults.
        let originRef = "refs/remotes/origin/\(baseBranch)"
        let originCheck = try await Process.git(
            ["show-ref", "--verify", "--quiet", originRef],
            cwd: worktreePath
        )
        if originCheck.exitCode == 0 {
            return (remote: "origin", baseRef: "origin/\(baseBranch)", fetchBranch: baseBranch)
        }

        if !preferLocal {
            let localCheck = try await Process.git(
                ["show-ref", "--verify", "--quiet", "refs/heads/\(baseBranch)"],
                cwd: worktreePath
            )
            if localCheck.exitCode == 0 {
                return (remote: nil, baseRef: baseBranch, fetchBranch: nil)
            }
        }

        return nil
    }

    private func splitRemoteQualifiedRef(_ ref: String, worktreePath: URL) async throws -> (remote: String?, branch: String?) {
        let remotesResult = try await Process.git(["remote"], cwd: worktreePath)
        if remotesResult.exitCode == 0 {
            let remotes = remotesResult.stdout
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if let remote = remotes
                .filter({ ref.hasPrefix($0 + "/") })
                .max(by: { $0.count < $1.count }) {
                return (remote: remote, branch: String(ref.dropFirst(remote.count + 1)))
            }
        }

        let parts = ref.split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return (remote: nil, branch: nil) }
        return (remote: String(parts[0]), branch: String(parts[1]))
    }

    /// Resolves the upstream tracking ref (e.g. `origin/my-feature`) of the
    /// current branch, or nil when none is configured. Used to detect when
    /// the local HEAD is behind a ref that someone else (or another machine)
    /// pushed to.
    public func resolveUpstreamRef(worktreePath: URL) async throws -> (remote: String, ref: String)? {
        let result = try await Process.git(
            ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else { return nil }
        let name = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "@{u}" else { return nil }
        // `name` is "<remote>/<branch>". Both segments may contain slashes
        // (`foo/bar` is a valid remote name, `release/v1` is a valid branch
        // name), so we can't split on the first slash. Match against the
        // configured remotes and pick the longest one that prefixes `name`.
        let remotesResult = try await Process.git(["remote"], cwd: worktreePath)
        guard remotesResult.exitCode == 0 else { return nil }
        let remotes = remotesResult.stdout
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let remote = remotes
            .filter({ name.hasPrefix($0 + "/") })
            .max(by: { $0.count < $1.count })
        else { return nil }
        return (remote: remote, ref: name)
    }

    /// Counts commits unique to HEAD and its configured upstream. This only
    /// reads the current remote-tracking ref; callers that need a network
    /// refresh should fetch before invoking it.
    public func upstreamDivergence(worktreePath: URL) async throws -> UpstreamDivergence? {
        guard let upstream = try await resolveUpstreamRef(worktreePath: worktreePath) else {
            return nil
        }
        let result = try await Process.git(
            ["rev-list", "--left-right", "--count", "HEAD...\(upstream.ref)"],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else {
            throw ProcessError.nonZeroExit(result.exitCode, result.stderr)
        }
        let counts = result.stdout.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard counts.count == 2,
              let ahead = Int(counts[0]),
              let behind = Int(counts[1])
        else {
            throw ProcessError.nonZeroExit(result.exitCode, "Unexpected upstream divergence output: \(result.stdout)")
        }
        return UpstreamDivergence(upstreamRef: upstream.ref, ahead: ahead, behind: behind)
    }

    /// Computes behind-count of HEAD relative to `ref`, plus the resolved
    /// SHA of `ref`. `probedAt` is stamped to `Date()` at call time.
    /// Throws `BehindStatusError` when either git invocation exits non-zero;
    /// callers catch and treat as a transient probe failure.
    public func behindStatus(
        worktreePath: URL,
        ref: String
    ) async throws -> BehindStatus {
        let shaResult = try await Process.git(
            ["rev-parse", ref],
            cwd: worktreePath
        )
        guard shaResult.exitCode == 0 else {
            throw BehindStatusError.revParseFailed(stderr: shaResult.stderr)
        }
        let sha = shaResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let countResult = try await Process.git(
            ["rev-list", "--count", "HEAD..\(ref)"],
            cwd: worktreePath
        )
        guard countResult.exitCode == 0,
              let behind = Int(countResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            throw BehindStatusError.revListFailed(stderr: countResult.stderr)
        }

        return BehindStatus(
            ref: ref,
            sha: sha,
            count: behind,
            probedAt: Date()
        )
    }

    /// Runs `git fetch <remote> <branch>` and returns the completion time.
    /// Throws if the subprocess exits non-zero so callers can log.
    @discardableResult
    public func fetchRef(
        worktreePath: URL,
        remote: String,
        branch: String,
        timeout: TimeInterval = Process.defaultTimeout
    ) async throws -> Date {
        let result = try await Process.git(
            ["fetch", remote, branch],
            cwd: worktreePath,
            timeout: timeout
        )
        guard result.exitCode == 0 else {
            throw NSError(
                domain: "GitService.fetchRef",
                code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: result.stderr]
            )
        }
        return Date()
    }

    /// The commits among `shas` (all reachable from `head`) whose change
    /// `upstream` already has: reachable from it, or matched by a
    /// patch-equivalent commit on it, as the squash merge of a one-commit
    /// request is. `git cherry` semantics, the same test `git rebase` uses to
    /// drop a commit.
    public func commitsAlreadyIn(
        upstream: String,
        head: String = "HEAD",
        shas: [String],
        worktreePath: URL
    ) async throws -> (reachable: Set<String>, patchEquivalent: Set<String>) {
        let result = try await Process.git(["cherry", upstream, head], cwd: worktreePath)
        guard result.exitCode == 0 else {
            throw ProcessError.nonZeroExit(result.exitCode, result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var reachable = Set(shas.filter { !$0.isEmpty })
        var patchEquivalent = Set<String>()
        for line in result.stdout.split(separator: "\n") {
            let oid = line.dropFirst(2)
            guard let sha = reachable.first(where: { oid.hasPrefix($0) }) else { continue }
            reachable.remove(sha)
            if line.hasPrefix("- ") { patchEquivalent.insert(sha) }
        }
        return (reachable, patchEquivalent)
    }

    /// Returns the remote and branch to fetch if `ref` is a remote-tracking
    /// ref (e.g. `origin/main`). Returns `nil` for local refs, SHAs, or
    /// anything without a known `<remote>/` prefix.
    public func remoteForFetch(worktreePath: URL, ref: String) async throws -> (remote: String, branch: String)? {
        guard ref.contains("/") else { return nil }
        // Guard against local branches whose name happens to match a remote
        // prefix (e.g. a local branch literally named "origin/main").
        let localCheck = try await Process.git(
            ["show-ref", "--verify", "--quiet", "refs/heads/\(ref)"],
            cwd: worktreePath
        )
        if localCheck.exitCode == 0 { return nil }
        let remotesResult = try await Process.git(["remote"], cwd: worktreePath)
        guard remotesResult.exitCode == 0 else { return nil }
        let remotes = remotesResult.stdout
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let remote = remotes
            .filter({ ref.hasPrefix($0 + "/") })
            .max(by: { $0.count < $1.count })
        else { return nil }
        let branch = String(ref.dropFirst(remote.count + 1))
        return (remote, branch)
    }
}

extension GitService {
    /// Detects an in-progress merge / rebase / cherry-pick by inspecting
    /// .git marker files. Returns nil when the worktree is idle.
    public func mergeState(worktreePath: URL) async throws -> MergeOperation? {
        let gitDir = try await self.gitDir(worktreePath: worktreePath)

        // Rebase first — both `MERGE_HEAD` and `rebase-merge` can coexist
        // briefly during a `rebase -m`. Rebase is the more specific signal.
        let rebaseMergeDir = gitDir.appendingPathComponent("rebase-merge")
        if FileManager.default.fileExists(atPath: rebaseMergeDir.path) {
            let plan = try await Self.readRebasePlan(
                gitDir: gitDir,
                rebaseMergeDir: rebaseMergeDir,
                worktreePath: worktreePath
            )
            return .rebase(plan: plan)
        }

        // .git/rebase-apply is also used by `git am`, which writes an
        // `applying` sentinel instead of `rebasing`. Treat only the
        // rebase-shaped case as an in-progress rebase; an `am` conflict is
        // out of scope for this UI (driving `rebase --continue` against an
        // am state would error).
        let rebaseApplyDir = gitDir.appendingPathComponent("rebase-apply")
        let rebasingSentinel = rebaseApplyDir.appendingPathComponent("rebasing")
        if FileManager.default.fileExists(atPath: rebaseApplyDir.path),
           FileManager.default.fileExists(atPath: rebasingSentinel.path) {
            let plan = try await Self.readRebaseApplyPlan(rebaseApplyDir: rebaseApplyDir)
            return .rebase(plan: plan)
        }

        let cherryHead = gitDir.appendingPathComponent("CHERRY_PICK_HEAD")
        if FileManager.default.fileExists(atPath: cherryHead.path) {
            let sha = (try? String(contentsOf: cherryHead, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let summary = (try? await Process.git(
                ["log", "-1", "--pretty=%s", sha],
                cwd: worktreePath
            ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? sha
            return .cherryPick(sha: sha, summary: summary)
        }

        let revertHead = gitDir.appendingPathComponent("REVERT_HEAD")
        if FileManager.default.fileExists(atPath: revertHead.path) {
            let sha = (try? String(contentsOf: revertHead, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let summary = (try? await Process.git(
                ["log", "-1", "--pretty=%s", sha],
                cwd: worktreePath
            ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? sha
            return .revert(sha: sha, summary: summary)
        }

        let mergeHead = gitDir.appendingPathComponent("MERGE_HEAD")
        if FileManager.default.fileExists(atPath: mergeHead.path) {
            // Try to read MERGE_MSG for the source-branch name (`merge branch 'X'`).
            let mergeMsg = gitDir.appendingPathComponent("MERGE_MSG")
            let msg = (try? String(contentsOf: mergeMsg, encoding: .utf8)) ?? ""
            let source = Self.parseMergeMsgBranch(msg)
            return .merge(sourceBranch: source)
        }
        return nil
    }

    /// Resolves the absolute `.git` directory for the given worktree
    /// (handles linked worktrees, where `.git` is a file pointing into a
    /// subdir of the main repo).
    private func gitDir(worktreePath: URL) async throws -> URL {
        let result = try await Process.git(
            ["rev-parse", "--absolute-git-dir"],
            cwd: worktreePath
        )
        let raw = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitCode == 0, !raw.isEmpty else {
            throw OperationError.gitFailed(command: "rev-parse --absolute-git-dir", stderr: result.stderr)
        }
        return URL(fileURLWithPath: RemotePath.virtualizing(raw, like: worktreePath.path))
    }

    /// MERGE_MSG looks like:
    ///   Merge branch 'feature/x'
    /// or:
    ///   Merge branch 'feature/x' into main
    /// We only need the first quoted token.
    public static func parseMergeMsgBranch(_ msg: String) -> String? {
        guard let openQuote = msg.firstIndex(of: "'") else { return nil }
        let after = msg.index(after: openQuote)
        guard let closeQuote = msg[after...].firstIndex(of: "'") else { return nil }
        return String(msg[after ..< closeQuote])
    }

    /// Reads `rebase-merge/git-rebase-todo` (pending) plus `done` (already
    /// applied) and `msgnum`/`end` (1-indexed current commit) to build a
    /// RebasePlan with `done` / `current` / `pending` state per commit.
    private static func readRebasePlan(
        gitDir: URL,
        rebaseMergeDir: URL,
        worktreePath: URL
    ) async throws -> RebasePlan {
        func read(_ name: String) -> String? {
            try? String(
                contentsOf: rebaseMergeDir.appendingPathComponent(name),
                encoding: .utf8
            )
        }
        let todo = read("git-rebase-todo") ?? ""
        let done = read("done") ?? ""
        let ontoRef = read("onto")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let headName = read("head-name")?.trimmingCharacters(in: .whitespacesAndNewlines)

        func parseLines(_ raw: String) -> [(String, String)] {
            // Lines look like: "pick abcd123 commit subject"
            raw.split(separator: "\n", omittingEmptySubsequences: true).compactMap { l in
                let line = l.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
                let parts = line.split(
                    separator: " ",
                    maxSplits: 2,
                    omittingEmptySubsequences: true
                )
                guard parts.count >= 3 else { return nil }
                return (String(parts[1]), String(parts[2]))
            }
        }

        let doneCommits = parseLines(done)
        let todoCommits = parseLines(todo)

        // `done` includes the *currently-conflicting* commit as its last
        // entry. Mark it as .current; everything before is .done; todo is .pending.
        var commits: [RebasePlanCommit] = []
        if doneCommits.count >= 1 {
            for (sha, summary) in doneCommits.dropLast() {
                commits.append(RebasePlanCommit(sha: sha, summary: summary, state: .done))
            }
            let last = doneCommits.last!
            commits.append(RebasePlanCommit(sha: last.0, summary: last.1, state: .current))
        }
        for (sha, summary) in todoCommits {
            commits.append(RebasePlanCommit(sha: sha, summary: summary, state: .pending))
        }

        let onto = ontoRef
        let source = headName.flatMap { ref -> String in
            ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        }

        return RebasePlan(ontoBranch: onto, sourceBranch: source, commits: commits)
    }

    /// Builds a RebasePlan from a `.git/rebase-apply` directory (apply-backend rebase).
    /// Layout: `next` (current 1-based index), `last` (total), `0001`..`NNNN` (patch files),
    /// `head-name` (source branch ref), `onto` (target SHA).
    private static func readRebaseApplyPlan(rebaseApplyDir: URL) async throws -> RebasePlan {
        func readFile(_ name: String) -> String? {
            try? String(
                contentsOf: rebaseApplyDir.appendingPathComponent(name),
                encoding: .utf8
            )
        }

        let nextInt = readFile("next").flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let lastInt = readFile("last").flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let ontoRef = readFile("onto")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let headName = readFile("head-name")?.trimmingCharacters(in: .whitespacesAndNewlines)

        let source = headName.flatMap { ref -> String in
            ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        }

        var commits: [RebasePlanCommit] = []
        // Guard the range: a missing or unparsable `last` would make
        // `1...lastInt` trap (Range requires lowerBound <= upperBound).
        // Return an empty plan in that case so the OperationCard still
        // surfaces with Continue/Abort, just without a per-commit list.
        guard lastInt >= 1 else {
            return RebasePlan(ontoBranch: ontoRef, sourceBranch: source, commits: [])
        }
        for i in 1...lastInt {
            let patchName = String(format: "%04d", i)
            var summary = "commit \(i)"
            if let patchContent = readFile(patchName) {
                for line in patchContent.split(separator: "\n", omittingEmptySubsequences: false) {
                    let lineStr = String(line)
                    if lineStr.hasPrefix("Subject: ") {
                        summary = String(lineStr.dropFirst("Subject: ".count)).trimmingCharacters(in: .whitespaces)
                        break
                    }
                }
            }
            let state: RebasePlanCommit.State
            if i < nextInt {
                state = .done
            } else if i == nextInt {
                state = .current
            } else {
                state = .pending
            }
            commits.append(RebasePlanCommit(sha: "patch-\(i)", summary: summary, state: state))
        }

        return RebasePlan(ontoBranch: ontoRef, sourceBranch: source, commits: commits)
    }
}

extension GitService {
    /// Reads BASE / LOCAL / REMOTE for a conflicted file from index stages.
    /// Stage indexes: 1 = common ancestor (base), 2 = ours (HEAD), 3 = theirs (incoming).
    /// Returns nil for sides that don't exist (e.g., `bothAdded` has no base).
    public func conflictedFile(worktreePath: URL, relativePath: String) async throws -> ConflictedFile {
        // Determine the conflict kind from current status (cheaper than
        // calling status() and filtering — but this is what status() does
        // anyway, so we just reuse it).
        let allChanges = try await status(worktreePath: worktreePath)
        guard let entry = allChanges.first(where: {
            $0.path == relativePath && $0.conflict != nil
        }), let kind = entry.conflict else {
            throw ConflictedFileError.notConflicted(path: relativePath)
        }

        let base = try await readStageOrNil(worktreePath: worktreePath, stage: 1, path: relativePath)
        let local = try await readStageOrNil(worktreePath: worktreePath, stage: 2, path: relativePath)
        let remote = try await readStageOrNil(worktreePath: worktreePath, stage: 3, path: relativePath)

        let absolute = worktreePath.appendingPathComponent(relativePath)
        let mergedData = (try? Data(contentsOf: absolute)) ?? Data()
        let isBinary = Self.looksBinary(mergedData)
        let merged = isBinary ? "" : (String(data: mergedData, encoding: .utf8) ?? "")

        return ConflictedFile(
            relativePath: relativePath,
            kind: kind,
            base: base,
            local: local,
            remote: remote,
            merged: merged,
            isBinary: isBinary
        )
    }

    /// `git show :N:path` returns the blob at index stage N. Returns nil
    /// when the stage doesn't exist (git exits non-zero in that case).
    private func readStageOrNil(worktreePath: URL, stage: Int, path: String) async throws -> String? {
        let result = try await Process.git(
            ["show", ":\(stage):\(path)"],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else { return nil }
        return result.stdout
    }

    /// Same heuristic git uses: a NUL byte in the first 8KB → binary.
    public static func looksBinary(_ data: Data) -> Bool {
        let probe = data.prefix(8192)
        return probe.contains(0x00)
    }
}

extension GitService {
    /// Runs `git merge <branch>` with the zdiff3 conflict style so the
    /// on-disk merged file includes the BASE section inline. Returns:
    ///   - .clean   on a fast-forward or no-conflict merge
    ///   - .conflict(files)   when the working tree is left in conflict
    ///   - .error(message)    for any other non-zero exit
    public func merge(worktreePath: URL, branch: String) async throws -> MergeResult {
        let result = try await Process.git(
            ["-c", "merge.conflictStyle=zdiff3", "merge", branch, "--no-edit"],
            cwd: worktreePath
        )
        return try await classifyOperationResult(
            worktreePath: worktreePath,
            exitCode: result.exitCode,
            stderr: result.stderr
        )
    }

    /// After running any conflict-producing operation, check the worktree
    /// state and classify. Used by merge, rebase, cherry-pick, continue.
    public func classifyOperationResult(worktreePath: URL, exitCode: Int32, stderr: String) async throws -> MergeResult {
        if exitCode == 0 {
            return .clean
        }
        let changes = try await status(worktreePath: worktreePath)
        let conflicted = changes.filter { $0.conflict != nil }
        if !conflicted.isEmpty {
            return .conflict(files: conflicted)
        }
        let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .error(message: msg.isEmpty ? "Operation failed with exit code \(exitCode)" : msg)
    }
}

extension GitService {
    public func rebase(worktreePath: URL, onto: String) async throws -> MergeResult {
        let result = try await Process.git(
            ["-c", "merge.conflictStyle=zdiff3", "rebase", onto],
            cwd: worktreePath
        )
        return try await classifyOperationResult(
            worktreePath: worktreePath,
            exitCode: result.exitCode,
            stderr: result.stderr
        )
    }

    public func cherryPick(worktreePath: URL, sha: String) async throws -> MergeResult {
        let parents = try await parentCount(worktreePath: worktreePath, sha: sha)
        var args: [String] = ["-c", "merge.conflictStyle=zdiff3", "cherry-pick"]
        if parents >= 2 {
            // Merge commit: pick changes relative to the first parent (mainline).
            // Selecting a different mainline is a follow-up if needed.
            args.append(contentsOf: ["-m", "1"])
        }
        args.append(sha)
        let result = try await Process.git(args, cwd: worktreePath)
        return try await classifyOperationResult(
            worktreePath: worktreePath,
            exitCode: result.exitCode,
            stderr: result.stderr
        )
    }

    public func revert(worktreePath: URL, sha: String) async throws -> MergeResult {
        let parents = try await parentCount(worktreePath: worktreePath, sha: sha)
        var args: [String] = ["-c", "merge.conflictStyle=zdiff3", "revert", "--no-edit"]
        if parents >= 2 {
            args.append(contentsOf: ["-m", "1"])
        }
        args.append(sha)
        let result = try await Process.git(args, cwd: worktreePath)
        return try await classifyOperationResult(
            worktreePath: worktreePath,
            exitCode: result.exitCode,
            stderr: result.stderr
        )
    }

    /// Number of parent commits for `sha`. Returns 1 for a normal commit, 2+ for a merge.
    private func parentCount(worktreePath: URL, sha: String) async throws -> Int {
        let result = try await Process.git(
            ["rev-list", "--parents", "-n", "1", sha],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else { return 1 }  // be lenient — let cherry-pick surface the real error
        // Output: "<sha> <parent1> <parent2> ..."
        let parts = result.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", omittingEmptySubsequences: true)
        // parents = parts.count - 1 (the first token is the commit itself)
        return max(parts.count - 1, 0)
    }
}

extension GitService {
    /// Resolves a delete-side conflict by removing the file from worktree + index.
    /// Used for `bothDeleted` / `deletedByUs` / `deletedByThem` resolutions
    /// where "keep it deleted" is the user's intent.
    public func keepDeleted(worktreePath: URL, relativePath: String) async throws {
        let result = try await Process.git(["rm", "--", relativePath], cwd: worktreePath)
        guard result.exitCode == 0 else {
            throw OperationError.gitFailed(command: "rm", stderr: result.stderr)
        }
    }
}

public enum ConflictedFileError: LocalizedError, Sendable {
    case notConflicted(path: String)

    public var errorDescription: String? {
        switch self {
        case .notConflicted(let path):
            return "File '\(path)' is not in a conflicted state."
        }
    }
}

extension GitService {
    /// Resolves a conflict by accepting LOCAL/HEAD content (`git checkout --ours <path>`).
    /// Caller is responsible for staging via `markResolved` afterwards.
    public func useOurs(worktreePath: URL, relativePath: String) async throws {
        let result = try await Process.git(
            ["checkout", "--ours", "--", relativePath],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else {
            throw OperationError.gitFailed(command: "checkout --ours", stderr: result.stderr)
        }
    }

    /// Resolves a conflict by accepting REMOTE/incoming content (`git checkout --theirs <path>`).
    public func useTheirs(worktreePath: URL, relativePath: String) async throws {
        let result = try await Process.git(
            ["checkout", "--theirs", "--", relativePath],
            cwd: worktreePath
        )
        guard result.exitCode == 0 else {
            throw OperationError.gitFailed(command: "checkout --theirs", stderr: result.stderr)
        }
    }

    /// Stages a file (`git add <path>`). Used after the user marks a
    /// conflict resolution complete.
    public func markResolved(worktreePath: URL, relativePath: String) async throws {
        let result = try await Process.git(["add", "--", relativePath], cwd: worktreePath)
        guard result.exitCode == 0 else {
            throw OperationError.gitFailed(
                command: "add",
                stderr: result.stderr
            )
        }
    }

    /// `git merge --continue` / `git rebase --continue` / `git cherry-pick --continue`,
    /// chosen by the operation kind. Returns the same MergeResult shape as
    /// the initiating call — a rebase Continue may produce a new conflict
    /// on the next commit.
    public func continueOperation(worktreePath: URL, op: MergeOperation) async throws -> MergeResult {
        let subcommand: String
        switch op {
        case .merge:      subcommand = "merge"
        case .rebase:     subcommand = "rebase"
        case .cherryPick: subcommand = "cherry-pick"
        case .revert:     subcommand = "revert"
        }
        let result = try await Process.git(
            ["-c", "merge.conflictStyle=zdiff3", "-c", "core.editor=true", subcommand, "--continue"],
            cwd: worktreePath
        )
        return try await classifyOperationResult(
            worktreePath: worktreePath,
            exitCode: result.exitCode,
            stderr: result.stderr
        )
    }

    /// `git <op> --abort`. Restores the worktree and clears in-progress state.
    public func abortOperation(worktreePath: URL, op: MergeOperation) async throws {
        let subcommand: String
        switch op {
        case .merge:      subcommand = "merge"
        case .rebase:     subcommand = "rebase"
        case .cherryPick: subcommand = "cherry-pick"
        case .revert:     subcommand = "revert"
        }
        let result = try await Process.git([subcommand, "--abort"], cwd: worktreePath)
        guard result.exitCode == 0 else {
            throw OperationError.gitFailed(command: "\(subcommand) --abort", stderr: result.stderr)
        }
    }

    /// `git rebase --skip` / `git cherry-pick --skip`. Throws for `.merge`
    /// (merge has no --skip).
    public func skipOperation(worktreePath: URL, op: MergeOperation) async throws -> MergeResult {
        let subcommand: String
        switch op {
        case .rebase:     subcommand = "rebase"
        case .cherryPick: subcommand = "cherry-pick"
        case .revert:     subcommand = "revert"
        case .merge:      throw OperationError.skipNotSupported
        }
        let result = try await Process.git(
            ["-c", "merge.conflictStyle=zdiff3", "-c", "core.editor=true", subcommand, "--skip"],
            cwd: worktreePath
        )
        return try await classifyOperationResult(
            worktreePath: worktreePath,
            exitCode: result.exitCode,
            stderr: result.stderr
        )
    }
}

public enum OperationError: LocalizedError, Sendable {
    case gitFailed(command: String, stderr: String)
    case skipNotSupported

    public var errorDescription: String? {
        switch self {
        case .gitFailed(let cmd, let stderr):
            let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return msg.isEmpty ? "git \(cmd) failed" : msg
        case .skipNotSupported:
            return "Skip is not supported for a merge."
        }
    }
}
