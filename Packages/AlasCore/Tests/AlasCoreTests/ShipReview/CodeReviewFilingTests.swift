import Foundation
import Testing
import AlasCore
@testable import AlasIntegrations

private let t0 = Date(timeIntervalSince1970: 1_000)

struct CodeReviewFilingTests {
    private struct Fixture {
        let drafts: ReviewDraftCommentStore
        let sessions: ReviewSessionStore
        let session: ReviewSessionRecord
    }

    private func fixture(status: ReviewSessionStatus = .active) throws -> Fixture {
        let store = MemoryStore()
        let drafts = ReviewDraftCommentStore(store: store, url: URL(fileURLWithPath: "/memory/drafts.json"))
        let sessions = ReviewSessionStore(store: store, url: URL(fileURLWithPath: "/memory/sessions.json"))
        let target = ReviewSessionTarget.localChanges(worktreeID: "wt-1", repositoryPath: URL(fileURLWithPath: "/tmp/wt-1"), scope: .all)
        let session = ReviewSessionRecord(id: target.id, target: target, status: status, createdAt: t0, updatedAt: t0)
        try sessions.save(session)
        return Fixture(drafts: drafts, sessions: sessions, session: session)
    }

    private func comment(_ id: String, author: ReviewDraftCommentAuthor, in session: ReviewSessionRecord) -> ReviewDraftComment {
        ReviewDraftComment(
            id: id, sessionID: session.target.draftSessionID,
            fileID: DiffReviewFileID(namespace: "unstaged", path: "Sources/A.swift"), path: "Sources/A.swift",
            anchor: .line(side: .new, startLine: 2, endLine: nil, selectedText: nil), bodyMarkdown: id,
            state: .active, createdAt: t0, updatedAt: t0, author: author
        )
    }

    @Test func cleanResultResolvesAgentFindingsOnly() throws {
        let f = try fixture()
        try f.drafts.save(comment("agent-1", author: .agent(name: "Codex"), in: f.session))
        try f.drafts.save(comment("mine", author: .user, in: f.session))
        let approve = CodeReviewResult(verdict: .approve, summary: "Looks good.", findings: [], resolvedIDs: [])

        try CodeReviewFiling.file(
            approve, findingIDs: [], reviewerLabel: "Codex", into: f.session, namespace: .fixed("unstaged"),
            earlierSessions: [f.session], marksReviewed: false, drafts: f.drafts, sessions: f.sessions, now: t0
        )

        let states = Dictionary(uniqueKeysWithValues: try f.drafts.load(sessionID: f.session.target.draftSessionID).map { ($0.id, $0.state) })
        #expect(states == ["agent-1": .resolved, "mine": .active])
    }

    @Test func tabFilingKeepsTheSessionStatusAndFilesUnderTheTargetsNamespace() throws {
        let f = try fixture(status: .sent)
        let finding = CodeReviewFinding(path: "new.txt", anchor: .line(start: 1, end: 1), body: "Typo.")
        // `approve` with a finding is clean, so earlier findings resolve, but this round's must stay open.
        let result = CodeReviewResult(verdict: .approve, summary: "One nit.", findings: [finding], resolvedIDs: [])

        let filed = try CodeReviewFiling.file(
            result, findingIDs: ["f1"], reviewerLabel: "Codex · gpt-5.2", into: f.session,
            namespace: .localChanges(unstagedPaths: ["new.txt"]), earlierSessions: [f.session], marksReviewed: false,
            drafts: f.drafts, sessions: f.sessions, now: t0
        )

        #expect(filed.status == .sent)
        #expect(try f.sessions.load(id: f.session.id)?.verdict == ReviewSessionVerdict(verdict: .approve, summary: "One nit.", reviewedAt: t0))
        let filedComment = try #require(f.drafts.load(sessionID: f.session.target.draftSessionID).first { $0.id == "f1" })
        #expect(filedComment.state == .active)
        #expect(filedComment.fileID == DiffReviewFileID(namespace: "unstaged", path: "new.txt"))
        #expect(filedComment.effectiveAuthor == .agent(name: "Codex · gpt-5.2"))
    }

    @Test(arguments: [("a.txt", "unstaged"), ("b.txt", "staged")])
    func localChangesNamespaceFollowsTheUnstagedPaths(path: String, expected: String) {
        #expect(CodeReviewFileNamespace.localChanges(unstagedPaths: ["a.txt"]).namespace(for: path) == expected)
    }
}
