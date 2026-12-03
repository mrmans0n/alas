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
        (ReviewDraftLocalChangesScope.all, [".alas/scripts/hello.sh": "unstaged", "staged.txt": "staged", "untracked.txt": "unstaged"]),
        (.unstaged, [".alas/scripts/hello.sh": "unstaged", "untracked.txt": "unstaged"]),
        (.staged, ["staged.txt": "staged"]),
    ])
    func localChangesMatchTheTabsFiles(scope: ReviewDraftLocalChangesScope, expected: [String: String]) async throws {
        let repo = try await localChangesRepo()
        let target = ReviewSessionTarget.localChanges(worktreeID: "wt", repositoryPath: repo, scope: scope)

        let subject = try await resolver.resolve(target, worktreePath: repo)

        let paths = CodeReviewDiff(rawDiff: subject.rawDiff).files.map(\.path)
        #expect(Dictionary(uniqueKeysWithValues: paths.map { ($0, subject.namespace.namespace(for: $0)) }) == expected)
        #expect(subject.code == .workingTree)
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
            (.branch(worktreeID: "wt", repositoryPath: repo, base: "main", head: "feature"), "main", "feature", true, "range", .worktree(headSHA: head)),
        ]
        for (target, loaderBase, loaderHead, threeDot, namespace, code) in cases {
            let subject = try await resolver.resolve(target, worktreePath: repo)
            let loaderFiles = try await GitService().rangeChangedFiles(at: repo, base: loaderBase, head: loaderHead, threeDot: threeDot)
            #expect(CodeReviewDiff(rawDiff: subject.rawDiff).files.map(\.path).sorted() == loaderFiles.map(\.path).sorted())
            #expect(subject.namespace == .fixed(namespace))
            #expect(subject.code == code)
        }
    }
}
