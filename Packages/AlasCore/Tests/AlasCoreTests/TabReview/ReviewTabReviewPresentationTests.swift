import Foundation
import Testing
import AlasCore
@testable import AlasIntegrations

struct ReviewTabReviewPresentationTests {
    private let round = ReviewTabReviewRound(
        number: 2, revision: "a1b2c3d4e5", verdict: .requestChanges, reviewerLabel: "Codex", reviewedAt: Date(timeIntervalSince1970: 0)
    )

    @Test(arguments: [
        (nil as String?, "reviewed a1b2c3d · round 2"),
        ("a1b2c3d4e5", "reviewed a1b2c3d · round 2"),
        ("e4f5a6b7c8", "reviewed a1b2c3d · now e4f5a6b · round 2"),
        ("a1b2c3d4e5@f00", "reviewed a1b2c3d · base moved · round 2"),
    ])
    func metaPrefix(current: String?, expected: String) {
        #expect(ReviewTabReviewPresentation.metaPrefix(round: round, currentRevision: current) == expected)
    }

    @Test(arguments: [
        (ReviewTabReviewPhase.reviewing(startedAt: Date(timeIntervalSince1970: 0)), "reviewer-1" as String?,
         ShipReviewLine(tone: .running, text: "Codex is reviewing 12 files…", actions: [.openSession, .stop])),
        (.reviewing(startedAt: Date(timeIntervalSince1970: 0)), nil,
         ShipReviewLine(tone: .running, text: "Codex is reviewing 12 files…", actions: [.stop])),
        (.stopped(.failed("Codex can't run read-only")), nil,
         ShipReviewLine(tone: .stopped, text: "Review didn't finish: Codex can't run read-only", actions: [.retry])),
        (.stopped(.instructionsUnreadable(".alas/code-review.md: bad")), nil,
         ShipReviewLine(tone: .stopped, text: "Couldn't read .alas/code-review.md: bad", actions: [.retry])),
        (.stopped(.interrupted), nil, ShipReviewLine(tone: .stopped, text: "Alas quit during the review", actions: [.retry])),
    ])
    func statusLine(phase: ReviewTabReviewPhase, reviewerSessionID: String?, expected: ShipReviewLine) {
        var record = ReviewTabReviewRecord(sessionID: ReviewSessionID(rawValue: "r"), worktreeID: "wt", now: Date(timeIntervalSince1970: 0))
        record.phase = phase
        record.reviewerSessionID = reviewerSessionID
        #expect(ReviewTabReviewPresentation.line(record, reviewerName: "Codex", fileCount: 12) == expected)
    }

    @Test(arguments: [
        (CodeReviewSubject.Code.worktree(headSHA: "h"), true, false, CodeReviewPlacement.worktree),
        (.worktree(headSHA: "h"), false, false, .checkout(sha: "h")),
        (.worktree(headSHA: "h"), false, true, .refused),
        (.workingTree, true, true, .worktree),
        (.workingTree, false, false, .checkoutOfWorkingTree),
        (.workingTree, false, true, .refused),
        (.commit("c"), true, false, .checkout(sha: "c")),
        (.commit("c"), true, true, .worktree),
        (.commit("c"), false, true, .refused),
        // Staged content: even an enforced agent must not read the working tree locally.
        (.index, true, false, .checkoutOfIndex),
        (.index, true, true, .worktree),
        (.index, false, true, .refused),
    ])
    func placement(code: CodeReviewSubject.Code, enforced: Bool, remote: Bool, expected: CodeReviewPlacement) {
        #expect(CodeReviewPlacement.decide(code, enforcesReadOnly: enforced, isRemote: remote) == expected)
    }
}
