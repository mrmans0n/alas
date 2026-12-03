import Foundation
import Testing
import AlasCore
@testable import AlasIntegrations

/// Each git-backed target against a real repository: the reviewer's diff
/// lists the files the tab's loader lists, under the tab's namespaces.
struct CodeReviewSubjectResolverTests {
    private let resolver = CodeReviewSubjectResolver()

    private func repo() async throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-subject-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try await GitTemplate.repository(at: repo)
        return repo
    }

    @discardableResult
    private func git(_ args: [String], in repo: URL) async throws -> String {
        let result = try await Process.git(["-c", "user.name=Test", "-c", "user.email=test@example.com"] + args, cwd: repo)
        try GitService.assertSuccess(result, op: args[0])
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ text: String, to path: String, in repo: URL) throws {
        let url = repo.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// One unstaged edit, one staged new file, one untracked file.
    private func localChangesRepo() async throws -> URL {
        let repo = try await repo()
        try write("#!/bin/sh\necho changed\n", to: ".alas/scripts/hello.sh", in: repo)
        try write("staged\n", to: "staged.txt", in: repo)
        try await git(["add", "staged.txt"], in: repo)
        try write("untracked\n", to: "untracked.txt", in: repo)
        return repo
    }

    @Test(arguments: [
        (ReviewDraftLocalChangesScope.all, ["staged:staged.txt", "unstaged:.alas/scripts/hello.sh", "unstaged:untracked.txt"]),
        (.unstaged, ["unstaged:.alas/scripts/hello.sh", "unstaged:untracked.txt"]),
        (.staged, ["staged:staged.txt"]),
    ])
    func localChangesMatchTheTabsFiles(scope: ReviewDraftLocalChangesScope, expected: [String]) async throws {
        let repo = try await localChangesRepo()
        let target = ReviewSessionTarget.localChanges(worktreeID: "wt", repositoryPath: repo, scope: scope)

        let subject = try await resolver.resolve(target, worktreePath: repo)

        // "<namespace>:<path>", the draft comment file id a finding on each file gets.
        let filed = subject.diff.files.map { file in
            let finding = CodeReviewFinding(path: file.path, anchor: .file, body: "", section: file.section)
            return "\(subject.namespace.namespace(for: finding)):\(file.path)"
        }
        #expect(filed == expected)
        #expect(subject.code == (scope == .staged ? .index : .workingTree))
    }

    @Test func allKeepsAStagedChangeTheWorkingTreeUndid() async throws {
        // The tab shows it in both sections; one HEAD-to-working-tree diff would be empty.
        let repo = try await repo()
        let original = try String(contentsOf: repo.appendingPathComponent(".alas/scripts/hello.sh"), encoding: .utf8)
        try write("#!/bin/sh\necho staged\n", to: ".alas/scripts/hello.sh", in: repo)
        try await git(["add", "."], in: repo)
        try write(original, to: ".alas/scripts/hello.sh", in: repo)
        let target = ReviewSessionTarget.localChanges(worktreeID: "wt", repositoryPath: repo, scope: .all)

        let subject = try await resolver.resolve(target, worktreePath: repo)

        #expect(subject.diff.files.map { "\($0.section ?? ""):\($0.path)" } == ["staged:.alas/scripts/hello.sh", "unstaged:.alas/scripts/hello.sh"])
    }

    @Test func workingTreeRevisionMovesWithAnEdit() async throws {
        let repo = try await localChangesRepo()
        let target = ReviewSessionTarget.localChanges(worktreeID: "wt", repositoryPath: repo, scope: .all)
        let before = try await resolver.revision(of: target, worktreePath: repo)
        #expect(try await resolver.revision(of: target, worktreePath: repo) == before)

        try write("edited again\n", to: "untracked.txt", in: repo)

        #expect(try await resolver.revision(of: target, worktreePath: repo) != before)
    }

    @Test func commitRangeAndBranchListTheLoadersFiles() async throws {
        let repo = try await repo()
        let base = try await git(["rev-parse", "HEAD"], in: repo)
        try await git(["switch", "-q", "-c", "feature"], in: repo)
        try write("one\n", to: "one.txt", in: repo)
        try await git(["add", "."], in: repo)
        try await git(["commit", "-q", "-m", "one"], in: repo)
        let first = try await git(["rev-parse", "HEAD"], in: repo)
        try write("two\n", to: "two.txt", in: repo)
        try await git(["add", "."], in: repo)
        try await git(["commit", "-q", "-m", "two"], in: repo)
        let head = try await git(["rev-parse", "HEAD"], in: repo)

        let cases: [(ReviewSessionTarget, String, String, Bool, String, CodeReviewSubject.Code)] = [
            (.commit(worktreeID: "wt", repositoryPath: repo, sha: first, title: "one"), "\(first)^", first, false, "commit", .commit(first)),
            (.commitRange(worktreeID: "wt", repositoryPath: repo, base: base, head: head), base, head, false, "range", .commit(head)),
            // The checked-out branch still reads its commit: uncommitted edits aren't in the diff.
            (.branch(worktreeID: "wt", repositoryPath: repo, base: "main", head: "feature"), "main", "feature", true, "range", .commit(head)),
        ]
        for (target, loaderBase, loaderHead, threeDot, namespace, code) in cases {
            let subject = try await resolver.resolve(target, worktreePath: repo)
            let loaderFiles = try await GitService().rangeChangedFiles(at: repo, base: loaderBase, head: loaderHead, threeDot: threeDot)
            #expect(subject.diff.files.map(\.path).sorted() == loaderFiles.map(\.path).sorted())
            #expect(subject.namespace == .fixed(namespace))
            #expect(subject.code == code)
        }
    }

    @Test func branchRevisionMovesWhenTheBaseMovesUnderAnUnchangedHead() async throws {
        // A feature commit landing on the base shrinks the diff the tab shows.
        let repo = try await repo()
        try await git(["switch", "-q", "-c", "feature"], in: repo)
        try write("one\n", to: "one.txt", in: repo)
        try await git(["add", "."], in: repo)
        try await git(["commit", "-q", "-m", "one"], in: repo)
        let first = try await git(["rev-parse", "HEAD"], in: repo)
        try write("two\n", to: "two.txt", in: repo)
        try await git(["add", "."], in: repo)
        try await git(["commit", "-q", "-m", "two"], in: repo)
        let target = ReviewSessionTarget.branch(worktreeID: "wt", repositoryPath: repo, base: "main", head: "feature")
        let before = try await resolver.revision(of: target, worktreePath: repo)

        try await git(["branch", "-f", "main", first], in: repo)

        #expect(try await resolver.revision(of: target, worktreePath: repo) != before)
    }

    @Test func aDraftPullRequestRefusesAHeadItDoesNotShow() async throws {
        // The draft reads HEAD; reviewing another branch would file findings on the wrong change.
        let repo = try await repo()
        try await git(["switch", "-q", "-c", "feature"], in: repo)
        try write("one\n", to: "one.txt", in: repo)
        try await git(["add", "."], in: repo)
        try await git(["commit", "-q", "-m", "one"], in: repo)
        let sha = try await git(["rev-parse", "HEAD"], in: repo)
        let target = ReviewSessionTarget.draftReviewRequest(
            worktreeID: "wt", repositoryPath: repo, provider: .github, repositorySlug: "o/r", base: "main", head: "feature", headSHA: sha
        )
        _ = try await resolver.resolve(target, worktreePath: repo)

        try await git(["switch", "-q", "main"], in: repo)

        await #expect(throws: CodeReviewSubjectError.self) { try await resolver.resolve(target, worktreePath: repo) }
    }
}
