import Foundation
import Testing
import AlasCore
@testable import AlasIntegrations

private let t0 = Date(timeIntervalSince1970: 1_000)
private let fileURL = URL(fileURLWithPath: "/memory/tab-reviews.json")
private let sessionID = ReviewSessionID(rawValue: "review-1")
private let target = ReviewSessionTarget.localChanges(worktreeID: "wt-1", repositoryPath: URL(fileURLWithPath: "/tmp/wt-1"), scope: .all)

private let diff = """
    diff --git a/Sources/A.swift b/Sources/A.swift
    --- a/Sources/A.swift
    +++ b/Sources/A.swift
    @@ -1,1 +1,2 @@
     let a = 1
    +let b = 2
    """
private let approve = #"{"verdict": "approve", "summary": "Looks right.", "findings": [], "resolved": []}"#
private let oneFinding = #"""
    {"verdict": "request_changes", "summary": "One bug.",
     "findings": [{"path": "Sources/A.swift", "line": 2, "body": "b is never read."}], "resolved": []}
    """#

/// Effects that record every call and answer from what the test set.
@MainActor
private final class FakeEffects {
    var session: ReviewSessionRecord? = ReviewSessionRecord(id: sessionID, target: target, createdAt: t0, updatedAt: t0)
    var comments: [ReviewDraftComment] = []
    var revision = "rev-1"
    /// The reviewer's final messages, in order; approve once they run out.
    var replies: [String] = []
    var turnFailure: String?
    var duringRun: (() -> Void)?

    var runs: [ReviewTabReviewer.Run] = []
    var filings: [ReviewTabReviewer.Filing] = []
    var discarded: [String] = []
    var removedCheckouts: [ReviewSessionID] = []

    func effects() -> ReviewTabReviewer.Effects {
        ReviewTabReviewer.Effects(
            context: { _ in ReviewTabReviewer.Context(worktreePath: URL(fileURLWithPath: "/tmp/wt-1"), isRemote: false, projectSettings: nil) },
            settings: { CodeReviewSettings() },
            agentLabel: { $0.agentID == "codex" ? "Codex" : nil },
            reviewSession: { _ in self.session },
            comments: { _ in self.comments },
            subject: { _, _ in
                CodeReviewSubject(
                    diff: CodeReviewDiff(rawDiff: diff), revision: self.revision, description: "Uncommitted changes (all).",
                    code: .workingTree, namespace: .fixed("unstaged")
                )
            },
            revision: { _, _ in self.revision },
            instructions: { _, _ in CodeReviewInstructions() },
            runReviewer: { run in
                self.runs.append(run)
                run.sessionStarted("reviewer-\(self.runs.count)")
                self.duringRun?()
                if let reason = self.turnFailure { return .failed(sessionID: "reviewer-\(self.runs.count)", reason: reason) }
                let reply = self.replies.isEmpty ? approve : self.replies.removeFirst()
                return .finished(sessionID: "reviewer-\(self.runs.count)", finalText: reply)
            },
            discardReviewer: { _, id in self.discarded.append(id) },
            removeCheckout: { self.removedCheckouts.append($0) },
            file: { self.filings.append($0) }
        )
    }
}

@MainActor
struct ReviewTabReviewerTests {
    private func makeReviewer(_ fake: FakeEffects, store: MemoryStore = MemoryStore()) -> ReviewTabReviewer {
        let reviewer = ReviewTabReviewer(store: store, fileURL: fileURL, now: { t0 })
        reviewer.effects = fake.effects()
        return reviewer
    }

    private func agentComment(_ id: String, state: ReviewDraftCommentState) -> ReviewDraftComment {
        ReviewDraftComment(
            id: id, sessionID: target.draftSessionID, fileID: DiffReviewFileID(namespace: "unstaged", path: "Sources/A.swift"),
            path: "Sources/A.swift", anchor: .line(side: .new, startLine: 2, endLine: nil, selectedText: nil),
            bodyMarkdown: "finding \(id)", state: state, createdAt: t0, updatedAt: t0, author: .agent(name: "Codex")
        )
    }

    @Test func aRoundFilesFindingsRecordsTheRevisionAndEndsItsReviewer() async {
        let fake = FakeEffects()
        fake.replies = [oneFinding]
        let reviewer = makeReviewer(fake)

        reviewer.review(sessionID, worktreeID: "wt-1", fallbackAgentID: "codex")
        await reviewer.settle()

        #expect(fake.filings.map(\.findingIDs.count) == [1])
        #expect(fake.filings.first?.namespace == .fixed("unstaged"))
        let record = reviewer.record(for: sessionID)
        #expect(record?.phase == .idle)
        #expect(record?.rounds.map(\.revision) == ["rev-1"])
        #expect(record?.rounds.map(\.verdict) == [.requestChanges])
        #expect(fake.runs.first?.reviewer == ResolvedReviewer(agentID: "codex", modelID: nil))
        // Nothing outlives the round: no idle reviewer process, no scratch checkout.
        #expect(record?.reviewerSessionID == nil)
        #expect(fake.discarded == ["reviewer-1"])
        #expect(fake.removedCheckouts == [sessionID])
    }

    @Test func retryRunsWithTheReviewerTheStoppedRoundResolved() async {
        let fake = FakeEffects()
        fake.turnFailure = "Codex couldn't start: offline"
        let reviewer = makeReviewer(fake)
        reviewer.review(sessionID, worktreeID: "wt-1", fallbackAgentID: "codex")
        await reviewer.settle()
        fake.turnFailure = nil

        reviewer.retry(sessionID)
        await reviewer.settle()

        #expect(fake.runs.map(\.reviewer.agentID) == ["codex", "codex"])
        #expect(reviewer.record(for: sessionID)?.rounds.count == 1)
    }

    @Test func startLeavesARoundStartedBeforeItRunning() async {
        let fake = FakeEffects()
        let reviewer = makeReviewer(fake)

        reviewer.review(sessionID, worktreeID: "wt-1", fallbackAgentID: "codex")
        reviewer.start()
        await reviewer.settle()

        #expect(reviewer.record(for: sessionID)?.phase == .idle)
        #expect(reviewer.record(for: sessionID)?.rounds.count == 1)
    }

    @Test func theNextRoundCarriesOpenAndDismissedAgentFindingsButNotTheUsers() async {
        let fake = FakeEffects()
        var mine = agentComment("mine", state: .active)
        mine.author = .user
        fake.comments = [agentComment("open", state: .active), agentComment("gone", state: .dismissed), mine]
        let reviewer = makeReviewer(fake)

        reviewer.review(sessionID, worktreeID: "wt-1", fallbackAgentID: "codex")
        await reviewer.settle()

        let prompt = fake.runs.first?.prompt ?? ""
        #expect(prompt.contains("- [open] Sources/A.swift:2 finding open"))
        #expect(prompt.contains("## Dismissed findings"))
        #expect(prompt.contains("- Sources/A.swift:2 finding gone"))
        #expect(!prompt.contains("finding mine"))
        #expect(prompt.contains("Uncommitted changes (all). Round 1."))
    }

    @Test func cancelDuringARunIgnoresItsResultAndDiscardsTheReviewer() async {
        let fake = FakeEffects()
        let reviewer = makeReviewer(fake)
        fake.duringRun = { reviewer.cancel(sessionID) }

        reviewer.review(sessionID, worktreeID: "wt-1", fallbackAgentID: "codex")
        await reviewer.settle()

        #expect(fake.filings.isEmpty)
        #expect(reviewer.record(for: sessionID)?.phase == .idle)
        #expect(reviewer.record(for: sessionID)?.rounds.isEmpty == true)
        // Cancel discards the reviewer, and the returning turn may discard it again; discarding is idempotent.
        #expect(Set(fake.discarded) == ["reviewer-1"])
    }

    @Test func aFailedTurnStopsWithItsReasonAndDropsTheCheckout() async {
        let fake = FakeEffects()
        fake.turnFailure = "Codex can't run read-only"
        let reviewer = makeReviewer(fake)

        reviewer.review(sessionID, worktreeID: "wt-1", fallbackAgentID: "codex")
        await reviewer.settle()

        #expect(reviewer.record(for: sessionID)?.phase == .stopped(.failed("Codex can't run read-only")))
        #expect(fake.removedCheckouts == [sessionID])
    }

    @Test func startStopsARunAlasQuitDuring() async throws {
        let store = MemoryStore()
        var running = ReviewTabReviewRecord(sessionID: sessionID, worktreeID: "wt-1", now: t0)
        running.phase = .reviewing(startedAt: t0)
        running.reviewerSessionID = "reviewer-before-quit"
        try store.write(ReviewTabReviewsFile(records: [running]), to: fileURL)
        let fake = FakeEffects()
        let reviewer = makeReviewer(fake, store: store)

        reviewer.start()
        await reviewer.settle()

        #expect(reviewer.record(for: sessionID)?.phase == .stopped(.interrupted))
        #expect(reviewer.record(for: sessionID)?.reviewerSessionID == nil)
        #expect(fake.runs.isEmpty)
    }

    @Test func startDropsARecordWhoseReviewSessionIsGone() throws {
        let store = MemoryStore()
        try store.write(ReviewTabReviewsFile(records: [ReviewTabReviewRecord(sessionID: sessionID, worktreeID: "wt-1", now: t0)]), to: fileURL)
        let fake = FakeEffects()
        fake.session = nil
        let reviewer = makeReviewer(fake, store: store)

        reviewer.start()

        #expect(reviewer.record(for: sessionID) == nil)
        #expect(try store.readIfExists(ReviewTabReviewsFile.self, from: fileURL)?.records.isEmpty == true)
    }
}
