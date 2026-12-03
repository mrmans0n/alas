# Agent review from a review tab: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A review tab runs a one-shot agent review of whatever it shows, using Ship's reviewer settings, prompt, reviewer turn and filing, and files the findings as agent comments with a verdict in the tab's own session.

**Architecture:** A new `ReviewTabReviewer` in `AlasIntegrations` owns one record per review session and runs rounds: resolve a `CodeReviewSubject` (diff, revision, namespace, where the code lives) from the tab's target, build the prompt with the generalized `CodeReviewPromptBuilder`, run a reviewer turn through a helper shared with Ship, parse with `CodeReviewResultParser`, and file through a `CodeReviewFiling` helper shared with Ship. The app adds a header split button, a status line, a generalized verdict banner and a publish decision default.

**Tech stack:** Swift 5.9+, SwiftUI (app only), Swift Testing, SwiftPM package `Packages/AlasCore`, xcodegen.

**Spec:** `docs/superpowers/specs/2026-12-03-review-tab-agent-review-design.md`. Read it before starting; this plan argues from it.

## Global constraints

- Code under `Packages/AlasCore` must not import SwiftUI, AppKit, WebKit, GhosttyKit, MLX, `TreeSitterPack` or `FffC`. Anything the app or tests use from the package is `public`.
- Tests use Swift Testing (`import Testing`). No fixed `Task.sleep`; await `settle()` or poll with a deadline. A `.timeLimit` is `.minutes(5)` only. No `.serialized` or `@MainActor` on a suite without a stated reason (core reviewer suites are `@MainActor` because the reviewers are, as `ShipReviewerTests` is).
- Git in tests is real. Build repositories from `GitTemplate` (`Packages/AlasCore/Tests/AlasCoreTests/TestSupport/GitTemplate.swift`), never `git init` per test.
- UI strings are verbatim from the spec: "Review with <reviewer>", "Stop", "Open session", "Retry", "<Reviewer> is reviewing N files…", "Review didn't finish: <reason>", "Couldn't read <file>", "Alas quit during the review", "Review again", "Open reviewer session", "reviewed a1b2c3d · now e4f5a6b · round 2", "Project default: …", "Settings default: …", "3 from Codex · 1 from you".
- Reviewer session parent id for tab reviews: `review-tab:<ReviewSessionID.rawValue>`. Reviewer session title: `Review`.
- Scratch checkout directory names for Ship keys must not change (hash input `"<worktreeID>\0<sessionID>"`).
- Conventional Commit titles, no agent attribution anywhere.
- New files under `Alas/` or `AlasTests/` need `xcodegen` and a commit of the regenerated `Alas.xcodeproj`. `project.yml` itself does not change.
- Core tests: `swift test --package-path Packages/AlasCore --filter '<Suites>'`; check the `Test run with N tests in M suites` line, since a filter that matches nothing passes.
- App tests: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/<Suite> test`.

## Review focus

1. **Local changes edited while a review runs.** The result is filed against the revision the reviewer read; the banner must read "reviewed X · now Y" rather than pretend it covers the edit. Pinned by `ReviewTabReviewPresentationTests.metaPrefix` and `CodeReviewSubjectResolverTests.workingTreeRevisionMovesWithAnEdit` (Tasks 5 and 4).
2. **A clean result next to the user's own comments.** "Approve" resolves earlier agent findings; it must never resolve a comment the user wrote. Pinned by `CodeReviewFilingTests.cleanResultResolvesAgentFindingsOnly` (Task 3).
3. **Reopening "Review local changes" after a tab review.** It must return to the same session with its findings. `findActive` skips `.reviewed` sessions, so tab filing must keep the status. Pinned by `CodeReviewFilingTests.tabFilingKeepsTheSessionStatus` (Task 3).
4. **Untracked files in local changes.** They are in the tab and must be in the reviewer's diff, anchored under the `unstaged` namespace so they land inline. Pinned by `CodeReviewSubjectResolverTests.localChangesMatchTheTabsFiles` (Task 4).
5. **Ship's startup prune while a tab review runs.** The prune must keep tab checkouts. Pinned by `ReviewScratchCheckoutTests.pruneKeepsShipAndTabCheckoutsItIsGiven` (Task 2) and the wiring in Task 6.

---

### Task 1: Prompt builder for both purposes

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/CodeReviewPromptBuilder.swift`
- Modify: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/ShipReviewer.swift` (the `CodeReviewPromptBuilder.build` call in `prepareRound`, around line 868)
- Modify: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/CodeReviewInstructions.swift` (receives `unreadableDescription`)
- Test: `Packages/AlasCore/Tests/AlasCoreTests/ShipReview/CodeReviewTextTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct CodeReviewPromptInput: Equatable, Sendable {
      public enum Purpose: Equatable, Sendable { case beforePush, review }
      public var globalPrompt: String
      public var instructions: CodeReviewInstructions
      public var purpose: Purpose
      public var subject: String
      public var diff: CodeReviewDiff
      public var earlierFindings: [CodeReviewEarlierFinding]
      public var dismissedFindings: [CodeReviewEarlierFinding]
      public var workingDirectoryDiffers: Bool
      public static let diffCap = 200_000
      public init(globalPrompt: String, instructions: CodeReviewInstructions, purpose: Purpose, subject: String,
                  diff: CodeReviewDiff, earlierFindings: [CodeReviewEarlierFinding],
                  dismissedFindings: [CodeReviewEarlierFinding] = [], workingDirectoryDiffers: Bool = false)
  }
  extension CodeReviewInstructionsResolver {
      /// "<file>: <detail>", read after "Couldn't read ".
      public static func unreadableDescription(_ error: Error) -> String
  }
  ```

- [ ] **Step 1: Update the existing prompt tests to the new input and add the new ones**

In `CodeReviewTextTests.swift`, every `CodeReviewPromptBuilder.build(.init(... branch: "feat", base: "main", headSHA: "abc1234def", round: 1, maxRounds: 3, ...))` becomes `.init(globalPrompt: ..., instructions: ..., purpose: .beforePush, subject: "Branch feat → main, head abc1234, round 1 of 3.", diff: ..., earlierFindings: ...)`. Keep every existing expectation: Ship's text must not change.

Add these tests to the same suite:

```swift
@Test func reviewPurposeAsksForFixesBeforeMergingNotPushing() {
    let prompt = CodeReviewPromptBuilder.build(.init(
        globalPrompt: "", instructions: .init(), purpose: .review,
        subject: "Commit abc1234. Round 1.", diff: CodeReviewDiff(rawDiff: Self.twoFileDiff), earlierFindings: []
    ))
    #expect(prompt.contains("## What to review\n\nCommit abc1234. Round 1."))
    #expect(prompt.contains("must be fixed before this change merges"))
    #expect(!prompt.contains("before pushing"))
}

@Test func dismissedFindingsAreListedApartFromEarlierOnes() throws {
    let dismissed = CodeReviewEarlierFinding(id: "d1", path: "Sources/A.swift", line: 4, body: "Rename this.", replies: [])
    let open = CodeReviewEarlierFinding(id: "o1", path: "Sources/B.swift", line: nil, body: "Missing test.", replies: [])
    let prompt = CodeReviewPromptBuilder.build(.init(
        globalPrompt: "", instructions: .init(), purpose: .review, subject: "Commit abc1234. Round 2.",
        diff: CodeReviewDiff(rawDiff: Self.twoFileDiff), earlierFindings: [open], dismissedFindings: [dismissed]
    ))
    let dismissedSection = try #require(prompt.range(of: "## Dismissed findings"))
    #expect(prompt[dismissedSection.lowerBound...].contains("The author dismissed these. Don't report them again.\n- Sources/A.swift:4 Rename this."))
    #expect(!prompt.contains("[d1]"))
    #expect(prompt.contains("- [o1] Sources/B.swift Missing test."))
}

@Test(arguments: [true, false])
func workingDirectoryNoteOnlyWhenItDiffers(differs: Bool) {
    let prompt = CodeReviewPromptBuilder.build(.init(
        globalPrompt: "", instructions: .init(), purpose: .review, subject: "Commit abc1234. Round 1.",
        diff: CodeReviewDiff(rawDiff: Self.twoFileDiff), earlierFindings: [], workingDirectoryDiffers: differs
    ))
    #expect(prompt.contains("The files in your working directory are not at the reviewed revision") == differs)
}
```

`Self.twoFileDiff` is the suite's existing `String` fixture.

- [ ] **Step 2: Run the suite and see it fail to compile**

Run: `swift test --package-path Packages/AlasCore --filter CodeReviewTextTests`
Expected: build failure, since `CodeReviewPromptInput` has no `purpose` or `subject`.

- [ ] **Step 3: Generalize `CodeReviewPromptInput` and `build`**

Replace the `CodeReviewPromptInput` struct with the interface above. Doc comments: `subject` is "The line under \"What to review\""; `dismissedFindings` is "Findings the author dismissed in earlier rounds"; `workingDirectoryDiffers` is "The reviewer's working directory is not at the reviewed revision (an SSH worktree reviewing a commit)".

In `build`:

```swift
sections.append("## What to review\n\n\(input.subject)")

// "## Earlier findings" block unchanged.

if !input.dismissedFindings.isEmpty {
    var lines = ["## Dismissed findings", "", "The author dismissed these. Don't report them again."]
    for finding in input.dismissedFindings {
        let location = finding.line.map { "\(finding.path):\($0)" } ?? finding.path
        lines.append("- \(location) \(finding.body)")
    }
    sections.append(lines.joined(separator: "\n"))
}

var rules = "## Rules\n\nYou are reviewing, not editing. Don't modify files, run commands, or call Alas tools. You may read files in the worktree for context."
if input.workingDirectoryDiffers {
    rules += " The files in your working directory are not at the reviewed revision: judge the change from the diff, and expect files you read to differ."
}
sections.append(rules)

// "## Diff" unchanged.

sections.append("## Output\n\n" + outputFormat(input.purpose))
```

Turn `outputFormat` into a function:

```swift
private static func outputFormat(_ purpose: CodeReviewPromptInput.Purpose) -> String {
    let fence = ShepherdPromptBuilder.fence(for: outputSchema)
    let blocking = switch purpose {
    case .beforePush: "before pushing"
    case .review: "before this change merges"
    }
    return """
        End your reply with exactly one JSON block in this shape and nothing after it:
        \(fence)json
        \(outputSchema)
        \(fence)
        Use "approve" when nothing needs fixing, "request_changes" when any finding must be fixed \(blocking), and "comment" for optional suggestions only.
        """
}
```

- [ ] **Step 4: Move the unreadable-instructions wording out of `ShipReviewer`**

Cut `ShipReviewer.unreadableInstructions(_:)` (around line 887) and add it to `CodeReviewInstructions.swift`:

```swift
extension CodeReviewInstructionsResolver {
    /// "<file>: <detail>" for a rules-style read error, so the stop reads
    /// "Couldn't read .alas/code-review.md: <detail>".
    public static func unreadableDescription(_ error: Error) -> String {
        guard let readError = error as? ShepherdRulesReadError else {
            return "the review instructions: \(error.localizedDescription)"
        }
        let file = readError.file.contains("/") ? readError.file : ".alas/\(readError.file)"
        let detail = readError.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? file : "\(file): \(detail)"
    }
}
```

In `ShipReviewer.prepareRound`, replace `Self.unreadableInstructions(error)` with `CodeReviewInstructionsResolver.unreadableDescription(error)`. If `ShepherdRulesReadError` is not visible from `CodeReviewInstructions.swift`'s imports, add the import its declaring module needs (it is in `AlasIntegrations` already if `ShipReviewer.swift` compiles with it).

- [ ] **Step 5: Update Ship's call**

In `ShipReviewer.prepareRound`, the build call becomes:

```swift
let prompt = CodeReviewPromptBuilder.build(CodeReviewPromptInput(
    globalPrompt: effects.settings().review.prompt,
    instructions: instructions,
    purpose: .beforePush,
    subject: "Branch \(context.branch) → \(base), head \(String(headSHA.prefix(7))), round \(round) of \(record.maxRounds).",
    diff: diff,
    earlierFindings: earlierFindings
))
```

This is the exact text line 78 produced before.

- [ ] **Step 6: Run the prompt and Ship suites**

Run: `swift test --package-path Packages/AlasCore --filter 'CodeReviewTextTests|ShipReviewerTests'`
Expected: PASS, and the summary line names both suites.

- [ ] **Step 7: Commit**

`refactor(review): build code review prompts for a purpose and subject`

---

### Task 2: Shared turn outcome and checkout keys

**Files:**
- Create: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/CodeReviewTurn.swift`
- Modify: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/ReviewScratchCheckout.swift`
- Modify: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/ShipReviewer.swift` (delete the nested `ReviewerOutcome`; `Effects.runReviewer` returns `CodeReviewTurnOutcome`)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/AlasCoreContext.swift:86` (rename `shipReviewCheckouts` to `reviewCheckouts`)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/Shepherd/AlasCoreContext+ShipReview.swift` (callers at lines 96, 99, 228, 239)
- Test: `Packages/AlasCore/Tests/AlasCoreTests/ShipReview/ReviewScratchCheckoutTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum CodeReviewTurnOutcome: Equatable, Sendable {
      case finished(sessionID: String, finalText: String)
      case failed(sessionID: String?, reason: String)
      public var sessionID: String? { get }
  }
  public enum ReviewCheckoutKey: Hashable, Sendable {
      case ship(ShipReviewID)
      case tab(ReviewSessionID)
  }
  // ReviewScratchCheckouts, every ShipReviewID parameter becomes ReviewCheckoutKey:
  public func directory(for key: ReviewCheckoutKey) -> URL
  public func prepare(_ key: ReviewCheckoutKey, repository: URL, sha: String) async throws -> URL
  public func remove(_ key: ReviewCheckoutKey) async
  public func pruneLeftovers(keeping live: Set<ReviewCheckoutKey>) async
  ```

- [ ] **Step 1: Update the checkout tests and add the two-key test**

In `ReviewScratchCheckoutTests.swift`, change `private let id = ShipReviewID(...)` to `private let id = ReviewCheckoutKey.ship(ShipReviewID(worktreeID: "wt-1", sessionID: "s1"))` and the orphan to `ReviewCheckoutKey.ship(ShipReviewID(worktreeID: "wt-1", sessionID: "gone"))`. Add:

```swift
@Test func pruneKeepsShipAndTabCheckoutsItIsGiven() async throws {
    let (repo, checkouts, shas) = try await fixture()
    let tab = ReviewCheckoutKey.tab(ReviewSessionID(rawValue: "review-1"))
    let ship = try await checkouts.prepare(id, repository: repo, sha: shas[0])
    let tabbed = try await checkouts.prepare(tab, repository: repo, sha: shas[1])

    await checkouts.pruneLeftovers(keeping: [id, tab])

    #expect(ship != tabbed)
    #expect(FileManager.default.fileExists(atPath: ship.path))
    #expect(FileManager.default.fileExists(atPath: tabbed.path))
}

@Test func aShipCheckoutKeepsTheDirectoryNameItHadBeforeTabReviews() {
    let checkouts = ReviewScratchCheckouts(root: URL(fileURLWithPath: "/tmp/checkouts"))
    // SHA256("wt-1\0s1"), first 8 bytes: the name ship checkouts already use on disk.
    #expect(checkouts.directory(for: id).lastPathComponent == "4cd9a2c95c0f8b35")
}
```

- [ ] **Step 2: Know where the pinned name comes from**

`4cd9a2c95c0f8b35` is the first 8 bytes of SHA256 of `wt-1\0s1`, the input today's `directory(for:)` hashes:

```bash
printf 'wt-1\0s1' | shasum -a 256 | cut -c1-16
```

If the new `directory(for:)` ever changes the `.ship` input, this test fails and every existing ship checkout would be orphaned and pruned.

- [ ] **Step 3: Run the tests and see them fail to compile**

Run: `swift test --package-path Packages/AlasCore --filter ReviewScratchCheckoutTests`
Expected: build failure on `ReviewCheckoutKey`.

- [ ] **Step 4: Add `CodeReviewTurn.swift`**

```swift
import Foundation
import AlasModel

/// How a reviewer turn ended. `reason` reads after "Review didn't finish: ".
public enum CodeReviewTurnOutcome: Equatable, Sendable {
    case finished(sessionID: String, finalText: String)
    case failed(sessionID: String?, reason: String)

    public var sessionID: String? {
        switch self {
        case let .finished(sessionID, _): sessionID
        case let .failed(sessionID, _): sessionID
        }
    }
}

/// Whose throwaway checkout a reviewer runs in.
public enum ReviewCheckoutKey: Hashable, Sendable {
    case ship(ShipReviewID)
    case tab(ReviewSessionID)
}
```

Delete `ShipReviewer.ReviewerOutcome` (lines 134-146) and change `Effects.runReviewer` and its init parameter to `@MainActor (ReviewerRun) async -> CodeReviewTurnOutcome`. Search for `ReviewerOutcome` in `Packages/` and replace each use with `CodeReviewTurnOutcome` (`AlasCoreContext+ShipReview.swift:228` is the only one outside `ShipReviewer.swift`; tests return `.finished(...)` literals and need no change).

- [ ] **Step 5: Re-key `ReviewScratchCheckouts`**

Replace `ShipReviewID` with `ReviewCheckoutKey` in `tails`, `directory(for:)`, `prepare`, `remove`, `pruneLeftovers` and `serialized`. Update the type's doc comment from "One detached linked worktree per ship review" to "One detached linked worktree per ship review or review tab". `directory(for:)` becomes:

```swift
/// Where `key`'s checkout lives: a stable name per owner.
public func directory(for key: ReviewCheckoutKey) -> URL {
    let input = switch key {
    // Unchanged from before tab reviews, so existing ship checkouts keep their names.
    case let .ship(id): "\(id.worktreeID)\u{0}\(id.sessionID)"
    case let .tab(id): "tab\u{0}\(id.rawValue)"
    }
    let digest = SHA256.hash(data: Data(input.utf8))
    let name = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    return root.appendingPathComponent(name, isDirectory: true)
}
```

- [ ] **Step 6: Rename the core property and update Ship's callers**

`AlasCoreContext.swift:86`: `@ObservationIgnored let reviewCheckouts = ReviewScratchCheckouts()`. In `AlasCoreContext+ShipReview.swift`:
- `removeReviewCheckout: { [weak self] id in await self?.reviewCheckouts.remove(.ship(id)) }`
- `pruneReviewCheckouts: { [weak self] live in await self?.reviewCheckouts.pruneLeftovers(keeping: Set(live.map(ReviewCheckoutKey.ship))) }` (Task 6 adds the tab keys)
- `runShipReviewer`: `reviewCheckouts.prepare(.ship(run.id), repository: …, sha: run.headSHA)` and the return type `CodeReviewTurnOutcome`.

- [ ] **Step 7: Run the checkout and Ship suites**

Run: `swift test --package-path Packages/AlasCore --filter 'ReviewScratchCheckoutTests|ShipReviewerTests'`
Expected: PASS.

- [ ] **Step 8: Commit**

`refactor(review): key review checkouts by owner and share the turn outcome`

---

### Task 3: Shared filing that keeps the user's comments

**Files:**
- Create: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/CodeReviewFiling.swift`
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/Shepherd/AlasCoreContext+ShipReview.swift` (`fileShipReviewRound`, lines 304-355)
- Test: `Packages/AlasCore/Tests/AlasCoreTests/ShipReview/CodeReviewFilingTests.swift` (new suite for a new type)

**Interfaces:**
- Produces:
  ```swift
  public enum CodeReviewFileNamespace: Equatable, Sendable {
      case fixed(String)
      case localChanges(unstagedPaths: Set<String>)
      public func namespace(for path: String) -> String
  }
  public enum CodeReviewFiling {
      @discardableResult
      public static func file(
          _ result: CodeReviewResult, findingIDs: [String], reviewerLabel: String,
          into session: ReviewSessionRecord, namespace: CodeReviewFileNamespace,
          earlierSessions: [ReviewSessionRecord], marksReviewed: Bool,
          drafts: ReviewDraftCommentStore, sessions: ReviewSessionStore, now: Date
      ) throws -> ReviewSessionRecord
  }
  ```

- [ ] **Step 1: Write the failing tests**

```swift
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
        // `approve` with a finding: clean, so earlier findings resolve, but this round's must stay open.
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
```

If `ReviewSessionRecord`'s or `ReviewDraftComment`'s initializer labels differ from the ones above, follow the declarations at `AlasModel/Model/ReviewSessionModels.swift:500` and `AlasFeatures/Center/ReviewWorkspace/ReviewDraftModels.swift:109`.

- [ ] **Step 2: Run and see it fail to compile**

Run: `swift test --package-path Packages/AlasCore --filter CodeReviewFilingTests`
Expected: build failure on `CodeReviewFiling`.

- [ ] **Step 3: Implement `CodeReviewFiling.swift`**

```swift
import Foundation
import AlasModel
import AlasFeatures

/// The draft comment namespace a finding files under, so it lands on the
/// file the tab loaded: draft comments are placed by exact `fileID`.
public enum CodeReviewFileNamespace: Equatable, Sendable {
    case fixed(String)
    /// Local changes "all": "unstaged" for a path with unstaged or untracked
    /// changes, else "staged".
    case localChanges(unstagedPaths: Set<String>)

    public func namespace(for path: String) -> String {
        switch self {
        case let .fixed(namespace): namespace
        case let .localChanges(unstaged): unstaged.contains(path) ? "unstaged" : "staged"
        }
    }
}

/// Files a reviewer's result in a review session: Ship's rounds and review tabs.
public enum CodeReviewFiling {
    /// Resolves the earlier agent findings the result reports fixed (all of
    /// them on a clean result), saves its findings as active comments authored
    /// by the reviewer, and stores the verdict. The user's own comments are
    /// never resolved. `marksReviewed` is Ship's: a tab's session keeps its
    /// status, because `findActive` skips reviewed sessions.
    @discardableResult
    public static func file(
        _ result: CodeReviewResult,
        findingIDs: [String],
        reviewerLabel: String,
        into session: ReviewSessionRecord,
        namespace: CodeReviewFileNamespace,
        earlierSessions: [ReviewSessionRecord],
        marksReviewed: Bool,
        drafts: ReviewDraftCommentStore,
        sessions: ReviewSessionStore,
        now: Date
    ) throws -> ReviewSessionRecord {
        let reviewer = ReviewDraftCommentAuthor.agent(name: reviewerLabel)
        // Earlier findings first, so a clean result can't resolve the findings this round files.
        let fixed = Set(result.resolvedIDs)
        for earlier in earlierSessions {
            for var comment in try drafts.load(sessionID: earlier.target.draftSessionID)
            where comment.isActive && comment.effectiveAuthor.isAgent && (result.isClean || fixed.contains(comment.id)) {
                comment.state = .resolved
                comment.resolvedBy = reviewer
                comment.updatedAt = now
                try drafts.save(comment)
            }
        }
        for (commentID, finding) in zip(findingIDs, result.findings) {
            let anchor: ReviewDraftCommentAnchor = switch finding.anchor {
            case let .line(start, end): .line(side: .new, startLine: start, endLine: end == start ? nil : end, selectedText: nil)
            case .file: .file
            }
            try drafts.save(ReviewDraftComment(
                id: commentID,
                sessionID: session.target.draftSessionID,
                fileID: DiffReviewFileID(namespace: namespace.namespace(for: finding.path), path: finding.path),
                path: finding.path,
                anchor: anchor,
                bodyMarkdown: finding.body,
                state: .active,
                createdAt: now,
                updatedAt: now,
                author: reviewer
            ))
        }
        var filed = session
        if marksReviewed {
            filed = session.markedReviewed(verdict: result.verdict, summary: result.summary, now: now)
        } else {
            filed.verdict = ReviewSessionVerdict(verdict: result.verdict, summary: result.summary, reviewedAt: now)
            filed.updatedAt = now
        }
        try sessions.save(filed)
        return filed
    }
}
```

- [ ] **Step 4: Make Ship file through it**

In `fileShipReviewRound`, keep the `ReviewSessionLauncher.openOrFocus` block that produces `saved`, then replace everything from `let now = Date()` to before `reviewCommentsDidChange()` with:

```swift
let earlier = filing.earlierRoundSessionIDs.compactMap { try? reviewSessions.load(id: $0) }
let filed = try CodeReviewFiling.file(
    filing.result, findingIDs: filing.findingIDs, reviewerLabel: filing.reviewerLabel,
    into: saved, namespace: .fixed("range"), earlierSessions: earlier, marksReviewed: true,
    drafts: reviewDrafts, sessions: reviewSessions, now: Date()
)
reviewCommentsDidChange()
return filed.id
```

- [ ] **Step 5: Run the filing and Ship suites**

Run: `swift test --package-path Packages/AlasCore --filter 'CodeReviewFilingTests|ShipReviewerTests|StackShepherdTests'`
Expected: PASS.

- [ ] **Step 6: Commit**

`refactor(review): share review filing and never resolve the user's comments`

---

### Task 4: `CodeReviewSubject` and its resolver

**Files:**
- Create: `Packages/AlasCore/Sources/AlasIntegrations/TabReview/CodeReviewSubject.swift`
- Create: `Packages/AlasCore/Sources/AlasIntegrations/TabReview/CodeReviewSubjectResolver.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/TabReview/CodeReviewSubjectResolverTests.swift`

**Interfaces:**
- Consumes: `CodeReviewFileNamespace` (Task 3), `GitService.resolvedRangeTrees(worktreePath:base:head:threeDot:)`, `GitService.workingTreeSnapshot(worktreePath:)`, `GitService.reviewRequestDraftContext(worktreePath:baseRef:)`, `GitService.hasHead(worktreePath:)`, `CodeHostProviderRegistry.provider(for:)`, `CodeHostProvider.reviewRequest(remote:number:cwd:)`, `CodeHostProvider.reviewDiff(remote:request:cwd:)`, `ReviewSessionTarget.providerRemote`, `ShipReviewGit.live.headSHA`.
- Produces:
  ```swift
  public struct CodeReviewSubject: Equatable, Sendable {
      public enum Code: Equatable, Sendable {
          case worktree(headSHA: String)
          case workingTree
          case commit(String)
      }
      public var rawDiff: String
      public var revision: String
      public var description: String
      public var code: Code
      public var namespace: CodeReviewFileNamespace
  }
  public struct CodeReviewSubjectError: LocalizedError, Equatable, Sendable {
      public let errorDescription: String?
      public init(_ message: String)
  }
  public struct CodeReviewSubjectResolver: Sendable {
      public static let untrackedFileLimit = 200
      public init(git: GitService = GitService(), providers: CodeHostProviderRegistry = .live())
      public func resolve(_ target: ReviewSessionTarget, worktreePath: URL) async throws -> CodeReviewSubject
      /// The revision alone: no provider diff and no fetch for a request.
      public func revision(of target: ReviewSessionTarget, worktreePath: URL) async throws -> String
  }
  ```

- [ ] **Step 1: Write the failing tests**

```swift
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
```

If `GitService.rangeChangedFiles` has a different label than `at:`, follow `AlasPlatform/Git/GitService.swift:1533`.

- [ ] **Step 2: Run and see it fail to compile**

Run: `swift test --package-path Packages/AlasCore --filter CodeReviewSubjectResolverTests`
Expected: build failure on `CodeReviewSubjectResolver`.

- [ ] **Step 3: Implement `CodeReviewSubject.swift`**

```swift
import Foundation

/// What a reviewer reads for a review tab's target.
public struct CodeReviewSubject: Equatable, Sendable {
    /// Where the reviewed code lives, which decides where the reviewer runs.
    public enum Code: Equatable, Sendable {
        /// The worktree's checked-out commit `headSHA`: a scratch checkout
        /// for an agent whose read-only mode Alas can't enforce.
        case worktree(headSHA: String)
        /// The working tree, uncommitted and untracked files included.
        case workingTree
        /// A commit the worktree is not at.
        case commit(String)
    }

    /// The unified diff the prompt carries and findings are checked against.
    public var rawDiff: String
    /// Compared with a later read to tell a stale result: a head SHA, a
    /// snapshot tree, or a hash of a working tree diff.
    public var revision: String
    /// The line under "What to review", without the round.
    public var description: String
    public var code: Code
    public var namespace: CodeReviewFileNamespace

    public init(rawDiff: String, revision: String, description: String, code: Code, namespace: CodeReviewFileNamespace) {
        self.rawDiff = rawDiff
        self.revision = revision
        self.description = description
        self.code = code
        self.namespace = namespace
    }
}

/// Why a subject couldn't be read; the message reads after "Review didn't finish: ".
public struct CodeReviewSubjectError: LocalizedError, Equatable, Sendable {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}
```

- [ ] **Step 4: Implement `CodeReviewSubjectResolver.swift`**

```swift
import Crypto
import Foundation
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
                rawDiff: try await treeDiff(trees.before, trees.after, in: path), revision: trees.after,
                description: "Commits \(base)..\(head), head \(Self.short(trees.after)).",
                code: .commit(trees.after), namespace: .fixed("range")
            )
        case let .branch(base, head):
            let trees = try await git.resolvedRangeTrees(worktreePath: path, base: base, head: head, threeDot: true)
            let worktreeHead = try? await ShipReviewGit.live.headSHA(path)
            return CodeReviewSubject(
                rawDiff: try await treeDiff(trees.before, trees.after, in: path), revision: trees.after,
                description: "Branch \(head) → \(base), head \(Self.short(trees.after)).",
                code: worktreeHead == trees.after ? .worktree(headSHA: trees.after) : .commit(trees.after),
                namespace: .fixed("range")
            )
        case let .branchWithLocalChanges(base):
            let current = try await git.workingTreeSnapshot(worktreePath: path)
            let left = try await git.resolvedRangeTrees(worktreePath: path, base: base, head: "HEAD", threeDot: true).before
            return CodeReviewSubject(
                rawDiff: try await treeDiff(left, current, in: path), revision: current,
                description: "The branch → \(base), uncommitted changes included.",
                code: .workingTree, namespace: .fixed("range")
            )
        case let .sinceSnapshot(tree):
            let current = try await git.workingTreeSnapshot(worktreePath: path)
            return CodeReviewSubject(
                rawDiff: try await treeDiff(tree, current, in: path), revision: current,
                description: "Changes to the working tree since an earlier snapshot.",
                code: .workingTree, namespace: .fixed("range")
            )
        case let .localChanges(scope):
            return try await localChanges(scope, in: path, description: "Uncommitted changes (\(scope.rawValue)).")
        case .draftCommit:
            return try await localChanges(.staged, in: path, description: "Staged changes for the next commit.")
        case let .draftReviewRequest(_, _, base, head, _):
            let context = try await git.reviewRequestDraftContext(worktreePath: path, baseRef: base)
            let headSHA: String
            if let sha = context.headSHA { headSHA = sha } else { headSHA = try await ShipReviewGit.live.headSHA(path) }
            return CodeReviewSubject(
                rawDiff: context.diff, revision: headSHA,
                description: "Branch \(head) → \(base), a pull request not opened yet, head \(Self.short(headSHA)).",
                code: .worktree(headSHA: headSHA), namespace: .fixed("draft-review-request")
            )
        case let .reviewRequest(kind, _, _, number, _):
            let (remote, provider) = try source(target, kind: kind)
            let request = try await provider.reviewRequest(remote: remote, number: number, cwd: path)
            guard let head = request.headSHA, !head.isEmpty else {
                throw CodeReviewSubjectError("the provider didn't report the head commit")
            }
            let diff = try await provider.reviewDiff(remote: remote, request: request, cwd: path)
            let ref = kind == .github ? "refs/pull/\(number)/head" : "refs/merge-requests/\(number)/head"
            let fetch = try await Process.git(
                ["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--refmap=", "--", remote.remoteName, ref],
                cwd: path, timeout: 120
            )
            guard fetch.exitCode == 0 else {
                throw CodeReviewSubjectError("couldn't fetch \(request.displayIdentity): \(fetch.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            return CodeReviewSubject(
                rawDiff: diff, revision: head,
                description: "\(request.displayIdentity): \(request.title), head \(Self.short(head)).",
                code: .commit(head), namespace: .fixed(kind == .github ? "github-pr" : "gitlab-mr")
            )
        }
    }

    public func revision(of target: ReviewSessionTarget, worktreePath path: URL) async throws -> String {
        guard case let .reviewRequest(kind, _, _, number, _) = target.payload else {
            return try await resolve(target, worktreePath: path).revision
        }
        let (remote, provider) = try source(target, kind: kind)
        let request = try await provider.reviewRequest(remote: remote, number: number, cwd: path)
        guard let head = request.headSHA, !head.isEmpty else {
            throw CodeReviewSubjectError("the provider didn't report the head commit")
        }
        return head
    }

    // MARK: - Targets

    private func commit(_ sha: String, in path: URL) async throws -> CodeReviewSubject {
        // `sha^` on a root commit resolves to the empty tree.
        let trees = try await git.resolvedRangeTrees(worktreePath: path, base: "\(sha)^", head: sha, threeDot: false)
        return CodeReviewSubject(
            rawDiff: try await treeDiff(trees.before, trees.after, in: path), revision: trees.after,
            description: "Commit \(Self.short(trees.after)).", code: .commit(trees.after), namespace: .fixed("commit")
        )
    }

    private func localChanges(_ scope: ReviewDraftLocalChangesScope, in path: URL, description: String) async throws -> CodeReviewSubject {
        let head = try await git.hasHead(worktreePath: path) ? "HEAD" : Self.emptyTree
        var diff: String
        var namespace: CodeReviewFileNamespace
        switch scope {
        case .staged:
            diff = try await output(["-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C", "--cached", head], in: path)
            namespace = .fixed("staged")
        case .unstaged:
            diff = try await output(["-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C"], in: path)
            namespace = .fixed("unstaged")
        case .all:
            diff = try await output(["-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C", head], in: path)
            let unstaged = try await output(["-c", "core.quotePath=false", "diff", "--name-only", "-z"], in: path)
            namespace = .localChanges(unstagedPaths: Set(unstaged.split(separator: "\0").map(String.init)))
        }
        if scope != .staged {
            let untracked = try await output(["-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard", "-z"], in: path)
                .split(separator: "\0").map(String.init)
            for file in untracked.prefix(Self.untrackedFileLimit) {
                diff += try await untrackedDiff(file, in: path)
            }
            if case let .localChanges(paths) = namespace {
                namespace = .localChanges(unstagedPaths: paths.union(untracked))
            }
        }
        return CodeReviewSubject(rawDiff: diff, revision: Self.hash(diff), description: description, code: .workingTree, namespace: namespace)
    }

    // MARK: - Git

    private func source(_ target: ReviewSessionTarget, kind: CodeHostKind) throws -> (CodeHostRemote, any CodeHostProvider) {
        guard let remote = target.providerRemote, let provider = providers.provider(for: kind) else {
            throw CodeReviewSubjectError("this review's \(kind.displayName) remote is unknown")
        }
        return (remote, provider)
    }

    /// `git diff -M -C <before> <after>`, as `treeDiffsByFile` runs it.
    private func treeDiff(_ before: String, _ after: String, in path: URL) async throws -> String {
        try await output(["-c", "core.quotePath=false", "diff", "--no-color", "-M", "-C", before, after], in: path)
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

    static func short(_ sha: String) -> String { String(sha.prefix(7)) }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
    }
}
```

Notes for the implementer:
- `untrackedDiff` passes `file` after `--`, and `Process.git` may prepend `--literal-pathspecs`; `--no-index` takes paths, not pathspecs, so that is harmless.
- If `GitService.hasHead` throws on an unborn branch rather than returning false, wrap it as `(try? await git.hasHead(worktreePath: path)) == true`.
- `reviewRequestDraftContext` lives in `AlasPlatform`; `workingTreeSnapshot` in `AlasFeatures/Checkpoints`. Both are imported above.

- [ ] **Step 5: Run the resolver suite**

Run: `swift test --package-path Packages/AlasCore --filter CodeReviewSubjectResolverTests`
Expected: PASS, 5 test cases counted (3 parameterized + 2).

- [ ] **Step 6: Commit**

`feat(review): resolve what a review tab's agent review reads`

---

### Task 5: `ReviewTabReviewer` and its presentation

**Files:**
- Create: `Packages/AlasCore/Sources/AlasIntegrations/TabReview/ReviewTabReviewModels.swift`
- Create: `Packages/AlasCore/Sources/AlasIntegrations/TabReview/ReviewTabReviewer.swift`
- Create: `Packages/AlasCore/Sources/AlasIntegrations/TabReview/ReviewTabReviewPresentation.swift`
- Create: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/CodeReviewPlacement.swift`
- Modify: `Packages/AlasCore/Sources/AlasIntegrations/ShipReview/ShipReviewPresentation.swift` (add `ShipReviewLineAction.stop`)
- Modify: `Packages/AlasCore/Sources/AlasModel/Persistence/Paths.swift` (add `tabReviewsFile` after `shipReviewsFile`, line 306)
- Test: `Packages/AlasCore/Tests/AlasCoreTests/TabReview/ReviewTabReviewerTests.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/TabReview/ReviewTabReviewPresentationTests.swift`

**Interfaces:**
- Consumes: `CodeReviewSubject`, `CodeReviewFileNamespace`, `CodeReviewTurnOutcome`, `CodeReviewPromptBuilder` (`purpose: .review`), `CodeReviewInstructionsResolver.unreadableDescription`, `ReviewerResolver.resolve(ship:project:global:ownerAgentID:)`.
- Produces:
  ```swift
  public enum ReviewTabReviewStop: Codable, Equatable, Sendable { case interrupted, failed(String), instructionsUnreadable(String) }
  public enum ReviewTabReviewPhase: Codable, Equatable, Sendable {
      case idle, reviewing(startedAt: Date), stopped(ReviewTabReviewStop)
      public var isReviewing: Bool { get }
  }
  public struct ReviewTabReviewRound: Codable, Equatable, Sendable {
      public var number: Int; public var revision: String; public var verdict: ReviewVerdict
      public var reviewerLabel: String; public var reviewedAt: Date
  }
  public struct ReviewTabReviewRecord: Codable, Equatable, Sendable {
      public let sessionID: ReviewSessionID; public let worktreeID: String
      public var reviewer: ReviewerChoice?; public var fallbackAgentID: String
      public var phase: ReviewTabReviewPhase; public var rounds: [ReviewTabReviewRound]
      public var reviewerSessionID: String?; public let createdAt: Date; public var updatedAt: Date
      public init(sessionID: ReviewSessionID, worktreeID: String, now: Date)
  }
  public struct ReviewTabReviewsFile: Codable, Equatable, Sendable
  @MainActor @Observable public final class ReviewTabReviewer {
      public struct Context, Run, Filing, Effects   // fields below
      public var effects: Effects?
      public private(set) var records: [ReviewSessionID: ReviewTabReviewRecord]
      public init(store: any PersistenceStoreProtocol, fileURL: URL = Paths.tabReviewsFile, now: @escaping @MainActor () -> Date = { Date() })
      public func record(for id: ReviewSessionID) -> ReviewTabReviewRecord?
      public var liveCheckoutKeys: Set<ReviewCheckoutKey> { get }
      public func start()
      public func stop()
      public func settle() async
      public func review(_ id: ReviewSessionID, worktreeID: String, fallbackAgentID: String)
      public func cancel(_ id: ReviewSessionID)
      public func setReviewer(_ choice: ReviewerChoice?, for id: ReviewSessionID, worktreeID: String)
      public func currentRevision(of target: ReviewSessionTarget) async -> String?
  }
  public enum CodeReviewPlacement: Equatable, Sendable {
      case worktree, checkout(sha: String), checkoutOfWorkingTree, refused
      public static func decide(_ code: CodeReviewSubject.Code, enforcesReadOnly: Bool, isRemote: Bool) -> CodeReviewPlacement
  }
  public enum ReviewTabReviewPresentation {
      public static func line(_ record: ReviewTabReviewRecord?, reviewerName: String, fileCount: Int?) -> ShipReviewLine?
      public static func stopMessage(_ stop: ReviewTabReviewStop) -> String
      public static func metaPrefix(round: ReviewTabReviewRound, currentRevision: String?) -> String
      public static func isStale(_ record: ReviewTabReviewRecord?, currentRevision: String?) -> Bool
  }
  // Paths
  public static var tabReviewsFile: URL   // appSupportRoot/"tab-reviews.json"
  // ShipReviewLineAction gains `case stop`
  ```

- [ ] **Step 1: Write the presentation and placement tests**

`ReviewTabReviewPresentationTests.swift`:

```swift
import Foundation
import Testing
import AlasCore
@testable import AlasIntegrations

struct ReviewTabReviewPresentationTests {
    private let round = ReviewTabReviewRound(number: 2, revision: "a1b2c3d4e5", verdict: .requestChanges, reviewerLabel: "Codex", reviewedAt: Date(timeIntervalSince1970: 0))

    @Test(arguments: [
        (nil as String?, "reviewed a1b2c3d · round 2"),
        ("a1b2c3d4e5", "reviewed a1b2c3d · round 2"),
        ("e4f5a6b7c8", "reviewed a1b2c3d · now e4f5a6b · round 2"),
    ])
    func metaPrefix(current: String?, expected: String) {
        #expect(ReviewTabReviewPresentation.metaPrefix(round: round, currentRevision: current) == expected)
    }

    @Test(arguments: [
        (ReviewTabReviewPhase.reviewing(startedAt: Date(timeIntervalSince1970: 0)), ShipReviewLine(tone: .running, text: "Codex is reviewing 12 files…", actions: [.openSession, .stop])),
        (.stopped(.failed("Codex can't run read-only")), ShipReviewLine(tone: .stopped, text: "Review didn't finish: Codex can't run read-only", actions: [.retry])),
        (.stopped(.instructionsUnreadable(".alas/code-review.md: bad")), ShipReviewLine(tone: .stopped, text: "Couldn't read .alas/code-review.md: bad", actions: [.retry])),
        (.stopped(.interrupted), ShipReviewLine(tone: .stopped, text: "Alas quit during the review", actions: [.retry])),
    ])
    func statusLine(phase: ReviewTabReviewPhase, expected: ShipReviewLine) {
        var record = ReviewTabReviewRecord(sessionID: ReviewSessionID(rawValue: "r"), worktreeID: "wt", now: Date(timeIntervalSince1970: 0))
        record.phase = phase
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
    ])
    func placement(code: CodeReviewSubject.Code, enforced: Bool, remote: Bool, expected: CodeReviewPlacement) {
        #expect(CodeReviewPlacement.decide(code, enforcesReadOnly: enforced, isRemote: remote) == expected)
    }
}
```

The placement test lives here because the tab reviewer is its first non-Ship user; Ship's current behavior is the first three rows.

- [ ] **Step 2: Write the reviewer tests**

`ReviewTabReviewerTests.swift`. The fake follows `ShipReviewerTests.FakeEffects`:

```swift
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
private let approve = "```json\n{\"verdict\": \"approve\", \"summary\": \"Fine.\", \"findings\": [], \"resolved\": []}\n```"
private let oneFinding = "```json\n{\"verdict\": \"request_changes\", \"summary\": \"One issue.\", \"findings\": [{\"path\": \"Sources/A.swift\", \"line\": 2, \"body\": \"Name it.\"}], \"resolved\": []}\n```"

@MainActor
private final class FakeEffects {
    var session: ReviewSessionRecord? = ReviewSessionRecord(id: sessionID, target: target, createdAt: t0, updatedAt: t0)
    var comments: [ReviewDraftComment] = []
    var revision = "rev-1"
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
                CodeReviewSubject(rawDiff: diff, revision: self.revision, description: "Uncommitted changes (all).", code: .workingTree, namespace: .fixed("unstaged"))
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

    @Test func aRoundFilesFindingsAndRecordsTheReviewedRevision() async {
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
        #expect(record?.reviewerSessionID == "reviewer-1")
        #expect(fake.runs.first?.reviewer == ResolvedReviewer(agentID: "codex", modelID: nil))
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

    @Test func startDropsARecordWhoseReviewSessionIsGone() async throws {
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
```

- [ ] **Step 3: Run and see both suites fail to compile**

Run: `swift test --package-path Packages/AlasCore --filter 'ReviewTabReviewerTests|ReviewTabReviewPresentationTests'`
Expected: build failure on `ReviewTabReviewer`.

- [ ] **Step 4: Add `Paths.tabReviewsFile` and `ShipReviewLineAction.stop`**

`Paths.swift`, after `shipReviewsFile`:

```swift
/// Agent reviews started from review tabs (`ReviewTabReviewer`).
public static var tabReviewsFile: URL {
    appSupportRoot.appendingPathComponent("tab-reviews.json")
}
```

`ShipReviewPresentation.swift`: `case openSession, openReview, retry, shipAnyway, sendToSession, allow, reviewNow, stop`. The app's exhaustive switches over it are updated in Task 7.

- [ ] **Step 5: Implement `CodeReviewPlacement.swift`**

```swift
import Foundation

/// Where a reviewer runs, given where the reviewed code is: an agent whose
/// read-only mode Alas enforces may run in the worktree, any other only in a
/// throwaway checkout, which an SSH worktree can't have.
public enum CodeReviewPlacement: Equatable, Sendable {
    case worktree
    case checkout(sha: String)
    /// A checkout of a commit made from the working tree's snapshot.
    case checkoutOfWorkingTree
    case refused

    public static func decide(_ code: CodeReviewSubject.Code, enforcesReadOnly: Bool, isRemote: Bool) -> CodeReviewPlacement {
        switch code {
        case let .worktree(headSHA):
            if enforcesReadOnly { return .worktree }
            return isRemote ? .refused : .checkout(sha: headSHA)
        case .workingTree:
            if enforcesReadOnly { return .worktree }
            return isRemote ? .refused : .checkoutOfWorkingTree
        case let .commit(sha):
            // The worktree isn't at `sha`: every agent needs a checkout, except
            // on SSH, where an enforced agent reads the diff from the worktree.
            if !isRemote { return .checkout(sha: sha) }
            return enforcesReadOnly ? .worktree : .refused
        }
    }
}
```

- [ ] **Step 6: Implement `ReviewTabReviewModels.swift`**

```swift
import Foundation
import AlasModel

/// Why a tab review stopped. Every stop offers Retry.
public enum ReviewTabReviewStop: Codable, Equatable, Sendable {
    /// Alas quit while the reviewer ran.
    case interrupted
    /// Reads after "Review didn't finish: ".
    case failed(String)
    /// Reads after "Couldn't read ".
    case instructionsUnreadable(String)
}

public enum ReviewTabReviewPhase: Codable, Equatable, Sendable {
    case idle
    case reviewing(startedAt: Date)
    case stopped(ReviewTabReviewStop)

    public var isReviewing: Bool {
        if case .reviewing = self { return true }
        return false
    }
}

/// One finished reviewer pass.
public struct ReviewTabReviewRound: Codable, Equatable, Sendable {
    public var number: Int
    /// `CodeReviewSubject.revision` the reviewer read.
    public var revision: String
    public var verdict: ReviewVerdict
    /// "Codex · gpt-5.2"
    public var reviewerLabel: String
    public var reviewedAt: Date

    public init(number: Int, revision: String, verdict: ReviewVerdict, reviewerLabel: String, reviewedAt: Date) {
        self.number = number
        self.revision = revision
        self.verdict = verdict
        self.reviewerLabel = reviewerLabel
        self.reviewedAt = reviewedAt
    }
}

/// The agent review of one review session.
public struct ReviewTabReviewRecord: Codable, Equatable, Sendable {
    public static let roundHistoryLimit = 30

    public let sessionID: ReviewSessionID
    public let worktreeID: String
    /// The tab's override; nil resolves through the project and Settings.
    public var reviewer: ReviewerChoice?
    /// What `.sameAsSession` resolves to here, from the latest run's start.
    public var fallbackAgentID: String
    public var phase: ReviewTabReviewPhase
    /// Newest last, capped at `roundHistoryLimit`.
    public var rounds: [ReviewTabReviewRound]
    /// Reused by the next round while it is live and idle.
    public var reviewerSessionID: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(sessionID: ReviewSessionID, worktreeID: String, now: Date) {
        self.sessionID = sessionID
        self.worktreeID = worktreeID
        self.reviewer = nil
        self.fallbackAgentID = ""
        self.phase = .idle
        self.rounds = []
        self.reviewerSessionID = nil
        self.createdAt = now
        self.updatedAt = now
    }
}

/// The records on disk, decoded per record like `ShipReviewsFile`.
public struct ReviewTabReviewsFile: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var records: [ReviewTabReviewRecord] = []

    public enum CodingKeys: String, CodingKey, Sendable {
        case version, records
    }

    public init(records: [ReviewTabReviewRecord] = []) {
        self.records = records
    }

    private struct LenientRecord: Decodable {
        let record: ReviewTabReviewRecord?
        init(from decoder: Decoder) throws {
            record = try? ReviewTabReviewRecord(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decode(Int.self, forKey: .version)) ?? 1
        records = ((try? container.decode([LenientRecord].self, forKey: .records)) ?? []).compactMap(\.record)
    }
}
```

Compare `ShipReviewsFile` at `ShipReviewer.swift:12-37` and mirror any detail it has that this lacks.

- [ ] **Step 7: Implement `ReviewTabReviewer.swift`**

```swift
import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures

private let tabReviewLogger = Logger(subsystem: "io.nlopez.alas", category: "ReviewTabReviewer")

/// Agent reviews started from review tabs. Owns one `ReviewTabReviewRecord`
/// per review session, persisted in `tab-reviews.json`, and runs its rounds:
/// read the tab's target, run a read-only reviewer on it, and file the
/// findings and verdict in the tab's own session. `effects` (installed by
/// `AlasCoreContext`) reach git, the reviewer and the review stores.
@MainActor
@Observable
public final class ReviewTabReviewer {
    public struct Context: Sendable {
        public let worktreePath: URL
        public let isRemote: Bool
        public let projectSettings: ProjectCodeReviewSettings?

        public init(worktreePath: URL, isRemote: Bool, projectSettings: ProjectCodeReviewSettings?) {
            self.worktreePath = worktreePath
            self.isRemote = isRemote
            self.projectSettings = projectSettings
        }
    }

    /// One reviewer turn.
    public struct Run: Sendable {
        public let sessionID: ReviewSessionID
        public let worktreeID: String
        public let reviewer: ResolvedReviewer
        public let reuseSessionID: String?
        public let code: CodeReviewSubject.Code
        public let prompt: String
        public let sessionStarted: @MainActor @Sendable (_ sessionID: String) -> Void
    }

    /// A round's result for the tab's session.
    public struct Filing: Sendable {
        public let sessionID: ReviewSessionID
        public let reviewerLabel: String
        public let result: CodeReviewResult
        public let findingIDs: [String]
        public let namespace: CodeReviewFileNamespace
    }

    public struct Effects {
        /// Nil when the worktree is gone.
        public var context: @MainActor (_ worktreeID: String) -> Context?
        public var settings: @MainActor () -> CodeReviewSettings
        /// Nil when the agent isn't installed, enabled or ACP-capable.
        public var agentLabel: @MainActor (_ reviewer: ResolvedReviewer) -> String?
        public var reviewSession: @MainActor (_ id: ReviewSessionID) -> ReviewSessionRecord?
        public var comments: @MainActor (_ id: ReviewSessionID) -> [ReviewDraftComment]
        public var subject: @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> CodeReviewSubject
        public var revision: @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> String
        public var instructions: @MainActor (_ path: URL, _ project: String?) async throws -> CodeReviewInstructions
        public var runReviewer: @MainActor (Run) async -> CodeReviewTurnOutcome
        public var discardReviewer: @MainActor (_ worktreeID: String, _ sessionID: String) async -> Void
        public var removeCheckout: @MainActor (_ id: ReviewSessionID) async -> Void
        public var file: @MainActor (Filing) throws -> Void

        public init(
            context: @escaping @MainActor (_ worktreeID: String) -> Context?,
            settings: @escaping @MainActor () -> CodeReviewSettings,
            agentLabel: @escaping @MainActor (_ reviewer: ResolvedReviewer) -> String?,
            reviewSession: @escaping @MainActor (_ id: ReviewSessionID) -> ReviewSessionRecord?,
            comments: @escaping @MainActor (_ id: ReviewSessionID) -> [ReviewDraftComment],
            subject: @escaping @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> CodeReviewSubject,
            revision: @escaping @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> String,
            instructions: @escaping @MainActor (_ path: URL, _ project: String?) async throws -> CodeReviewInstructions,
            runReviewer: @escaping @MainActor (Run) async -> CodeReviewTurnOutcome,
            discardReviewer: @escaping @MainActor (_ worktreeID: String, _ sessionID: String) async -> Void,
            removeCheckout: @escaping @MainActor (_ id: ReviewSessionID) async -> Void,
            file: @escaping @MainActor (Filing) throws -> Void
        ) {
            self.context = context
            self.settings = settings
            self.agentLabel = agentLabel
            self.reviewSession = reviewSession
            self.comments = comments
            self.subject = subject
            self.revision = revision
            self.instructions = instructions
            self.runReviewer = runReviewer
            self.discardReviewer = discardReviewer
            self.removeCheckout = removeCheckout
            self.file = file
        }
    }

    @ObservationIgnored public var effects: Effects?
    public private(set) var records: [ReviewSessionID: ReviewTabReviewRecord] = [:]

    @ObservationIgnored private let store: any PersistenceStoreProtocol
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var started = false
    /// Bumped by every run and cancel; a round's result counts only while
    /// its record keeps the generation it started with.
    @ObservationIgnored private var generations: [ReviewSessionID: Int] = [:]
    @ObservationIgnored private var lastGeneration = 0
    @ObservationIgnored private var roundTasks: [ReviewSessionID: Task<Void, Never>] = [:]
    @ObservationIgnored private var inFlight: [UUID: Task<Void, Never>] = [:]

    public init(
        store: any PersistenceStoreProtocol,
        fileURL: URL = Paths.tabReviewsFile,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.store = store
        self.fileURL = fileURL
        self.now = now
        load()
    }

    public func record(for id: ReviewSessionID) -> ReviewTabReviewRecord? {
        records[id]
    }

    /// The checkouts a tab reviewer may still be using, for Ship's prune to keep.
    public var liveCheckoutKeys: Set<ReviewCheckoutKey> {
        Set(records.values.filter { $0.phase.isReviewing || $0.reviewerSessionID != nil }.map { .tab($0.sessionID) })
    }

    // MARK: - Lifecycle

    /// Once per run, from the app only: a run Alas quit during is stopped,
    /// not restarted, and a record whose review session is gone is dropped.
    /// Reviewer sessions from before do not survive a restart.
    public func start() {
        guard !started else { return }
        started = true
        let current = now()
        for (id, var record) in records {
            if effects?.reviewSession(id) == nil {
                records[id] = nil
                continue
            }
            if record.phase.isReviewing {
                record.phase = .stopped(.interrupted)
                record.updatedAt = current
            }
            record.reviewerSessionID = nil
            records[id] = record
        }
        persist()
    }

    public func stop() {
        started = false
        for id in Array(roundTasks.keys) {
            endRound(id)
        }
    }

    public func settle() async {
        while let task = inFlight.values.first {
            await task.value
        }
    }

    // MARK: - Controls

    /// Runs a round; does nothing while one runs.
    public func review(_ id: ReviewSessionID, worktreeID: String, fallbackAgentID: String) {
        var record = records[id] ?? ReviewTabReviewRecord(sessionID: id, worktreeID: worktreeID, now: now())
        guard !record.phase.isReviewing else { return }
        record.fallbackAgentID = fallbackAgentID
        record.phase = .reviewing(startedAt: now())
        record.updatedAt = now()
        put(record)
        roundTasks[id]?.cancel()
        let generation = bumpGeneration(id)
        roundTasks[id] = spawn { [weak self] in
            await self?.runRound(id, generation: generation)
        }
    }

    /// Stops a running round and ends its reviewer; its result, should one
    /// still arrive, is ignored.
    public func cancel(_ id: ReviewSessionID) {
        guard var record = records[id] else { return }
        endRound(id)
        record.phase = .idle
        record.updatedAt = now()
        dropReviewer(&record)
        put(record)
    }

    public func setReviewer(_ choice: ReviewerChoice?, for id: ReviewSessionID, worktreeID: String) {
        var record = records[id] ?? ReviewTabReviewRecord(sessionID: id, worktreeID: worktreeID, now: now())
        record.reviewer = choice
        record.updatedAt = now()
        put(record)
    }

    /// The revision `target` is at now, to compare with the latest round's;
    /// nil when it can't be read.
    public func currentRevision(of target: ReviewSessionTarget) async -> String? {
        guard let effects, let context = effects.context(target.worktreeID) else { return nil }
        return try? await effects.revision(target, context.worktreePath)
    }

    // MARK: - Rounds

    private struct PreparedRound {
        let reviewer: ResolvedReviewer
        let label: String
        let subject: CodeReviewSubject
        let diff: CodeReviewDiff
        let prompt: String
    }

    private func runRound(_ id: ReviewSessionID, generation: Int) async {
        guard let effects, let record = records[id] else { return }
        let prepared: PreparedRound
        switch await prepareRound(record, effects: effects) {
        case let .failure(stop):
            finish(id, generation: generation, stop: stop)
            return
        case let .success(value):
            prepared = value
        }
        guard isCurrent(id, generation), let current = records[id] else { return }

        let outcome = await effects.runReviewer(Run(
            sessionID: id, worktreeID: current.worktreeID, reviewer: prepared.reviewer,
            reuseSessionID: current.reviewerSessionID, code: prepared.subject.code, prompt: prepared.prompt,
            sessionStarted: { [weak self] sessionID in
                guard let self, isCurrent(id, generation), var running = records[id],
                      running.reviewerSessionID != sessionID
                else { return }
                running.reviewerSessionID = sessionID
                put(running)
            }
        ))
        guard isCurrent(id, generation), var reviewed = records[id] else {
            // A cancel or a newer run took over; a session this turn created is nobody's.
            if let sessionID = outcome.sessionID, sessionID != records[id]?.reviewerSessionID {
                await effects.discardReviewer(record.worktreeID, sessionID)
            }
            return
        }
        if let sessionID = outcome.sessionID, sessionID != reviewed.reviewerSessionID {
            reviewed.reviewerSessionID = sessionID
            put(reviewed)
        }

        let result: CodeReviewResult
        switch outcome {
        case let .failed(_, reason):
            finish(id, generation: generation, stop: .failed(reason))
            return
        case let .finished(_, finalText):
            guard case let .success(parsed) = CodeReviewResultParser.parse(finalText, diff: prepared.diff) else {
                finish(id, generation: generation, stop: .failed("the reviewer returned no result"))
                return
            }
            result = parsed
        }

        let findingIDs = result.findings.map { _ in UUID().uuidString }
        do {
            try effects.file(Filing(
                sessionID: id, reviewerLabel: prepared.label, result: result,
                findingIDs: findingIDs, namespace: prepared.subject.namespace
            ))
        } catch {
            finish(id, generation: generation, stop: .failed("couldn't file the findings: \(error.localizedDescription)"))
            return
        }
        reviewed.rounds.append(ReviewTabReviewRound(
            number: (reviewed.rounds.last?.number ?? 0) + 1, revision: prepared.subject.revision,
            verdict: result.verdict, reviewerLabel: prepared.label, reviewedAt: now()
        ))
        if reviewed.rounds.count > ReviewTabReviewRecord.roundHistoryLimit {
            reviewed.rounds.removeFirst(reviewed.rounds.count - ReviewTabReviewRecord.roundHistoryLimit)
        }
        reviewed.phase = .idle
        reviewed.updatedAt = now()
        put(reviewed)
        roundTasks[id] = nil
    }

    /// Everything a round reads before the reviewer runs.
    private func prepareRound(_ record: ReviewTabReviewRecord, effects: Effects) async -> Result<PreparedRound, ReviewTabReviewStop> {
        guard let session = effects.reviewSession(record.sessionID) else { return .failure(.failed("the review session is gone")) }
        guard let context = effects.context(record.worktreeID) else { return .failure(.failed("the worktree is gone")) }
        let reviewer = ReviewerResolver.resolve(
            ship: record.reviewer, project: context.projectSettings, global: effects.settings(), ownerAgentID: record.fallbackAgentID
        )
        guard !reviewer.agentID.isEmpty else { return .failure(.failed("no reviewer agent is set")) }
        guard let label = effects.agentLabel(reviewer) else { return .failure(.failed("\(reviewer.agentID) isn't available")) }
        let instructions: CodeReviewInstructions
        do {
            instructions = try await effects.instructions(context.worktreePath, context.projectSettings?.instructions)
        } catch {
            return .failure(.instructionsUnreadable(CodeReviewInstructionsResolver.unreadableDescription(error)))
        }
        let subject: CodeReviewSubject
        do {
            subject = try await effects.subject(session.target, context.worktreePath)
        } catch {
            return .failure(.failed(error.localizedDescription))
        }
        let agentComments = effects.comments(record.sessionID).filter(\.effectiveAuthor.isAgent)
        let round = (record.rounds.last?.number ?? 0) + 1
        let diff = CodeReviewDiff(rawDiff: subject.rawDiff)
        let readsElsewhere: Bool = if case .commit = subject.code { context.isRemote } else { false }
        let prompt = CodeReviewPromptBuilder.build(CodeReviewPromptInput(
            globalPrompt: effects.settings().prompt,
            instructions: instructions,
            purpose: .review,
            subject: "\(subject.description) Round \(round).",
            diff: diff,
            earlierFindings: agentComments.filter(\.isActive).map(Self.finding),
            dismissedFindings: agentComments.filter { $0.state == .dismissed }.map(Self.finding),
            workingDirectoryDiffers: readsElsewhere
        ))
        return .success(PreparedRound(reviewer: reviewer, label: label, subject: subject, diff: diff, prompt: prompt))
    }

    static func finding(_ comment: ReviewDraftComment) -> CodeReviewEarlierFinding {
        CodeReviewEarlierFinding(
            id: comment.id, path: comment.path, line: comment.normalizedLineRange?.lowerBound, body: comment.bodyMarkdown,
            replies: comment.allReplies.map { "\($0.author.displayName): \($0.bodyMarkdown)" }
        )
    }

    private func finish(_ id: ReviewSessionID, generation: Int, stop: ReviewTabReviewStop) {
        guard isCurrent(id, generation), var record = records[id] else { return }
        record.phase = .stopped(stop)
        record.updatedAt = now()
        dropReviewer(&record)
        put(record)
        roundTasks[id] = nil
    }

    private func endRound(_ id: ReviewSessionID) {
        roundTasks[id]?.cancel()
        roundTasks[id] = nil
        bumpGeneration(id)
    }

    /// Ends the reviewer session and removes its checkout, unless a new round
    /// started in between and needs the checkout.
    private func dropReviewer(_ record: inout ReviewTabReviewRecord) {
        let id = record.sessionID
        let worktreeID = record.worktreeID
        let sessionID = record.reviewerSessionID
        record.reviewerSessionID = nil
        spawn { [weak self] in
            if let sessionID { await self?.effects?.discardReviewer(worktreeID, sessionID) }
            guard let self, let effects else { return }
            if records[id]?.phase.isReviewing == true { return }
            await effects.removeCheckout(id)
        }
    }

    @discardableResult
    private func bumpGeneration(_ id: ReviewSessionID) -> Int {
        lastGeneration += 1
        generations[id] = lastGeneration
        return lastGeneration
    }

    private func isCurrent(_ id: ReviewSessionID, _ generation: Int) -> Bool {
        records[id] != nil && generations[id] == generation
    }

    @discardableResult
    private func spawn(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            await body()
            self?.inFlight[token] = nil
        }
        inFlight[token] = task
        return task
    }

    // MARK: - Storage

    private func put(_ record: ReviewTabReviewRecord) {
        records[record.sessionID] = record
        persist()
    }

    private func load() {
        do {
            let result = try store.readIfExistsReportingRecovery(ReviewTabReviewsFile.self, from: fileURL)
            if let recoveryError = result.recoveryError {
                tabReviewLogger.error(
                    "Tab review records were unreadable and were set aside: \(String(describing: recoveryError), privacy: .public)"
                )
            }
            guard let file = result.value else { return }
            records = Dictionary(file.records.map { ($0.sessionID, $0) }) { lhs, rhs in lhs.updatedAt >= rhs.updatedAt ? lhs : rhs }
        } catch {
            tabReviewLogger.error("Could not read tab review records: \(String(describing: error), privacy: .public)")
        }
    }

    private func persist() {
        let file = ReviewTabReviewsFile(records: records.values.sorted { $0.createdAt < $1.createdAt })
        do {
            try store.write(file, to: fileURL)
        } catch {
            tabReviewLogger.error("Could not save tab review records: \(String(describing: error), privacy: .public)")
        }
    }
}
```

`load()` does not persist: a headless host that constructs the reviewer but never starts it leaves the file alone.

- [ ] **Step 8: Implement `ReviewTabReviewPresentation.swift`**

```swift
import Foundation

/// What a review tab says about its agent review.
public enum ReviewTabReviewPresentation {
    /// The status line under the tab header: running, or stopped with Retry; nil otherwise.
    public static func line(_ record: ReviewTabReviewRecord?, reviewerName: String, fileCount: Int?) -> ShipReviewLine? {
        switch record?.phase {
        case .reviewing:
            let what = fileCount.map { " \($0) \($0 == 1 ? "file" : "files")" } ?? ""
            return ShipReviewLine(tone: .running, text: "\(reviewerName) is reviewing\(what)…", actions: [.openSession, .stop])
        case let .stopped(stop):
            return ShipReviewLine(tone: .stopped, text: stopMessage(stop), actions: [.retry])
        case .idle, nil:
            return nil
        }
    }

    public static func stopMessage(_ stop: ReviewTabReviewStop) -> String {
        switch stop {
        case .interrupted: "Alas quit during the review"
        case let .failed(reason): "Review didn't finish: \(reason)"
        case let .instructionsUnreadable(reason): "Couldn't read \(reason)"
        }
    }

    /// The verdict banner's meta line before its time.
    public static func metaPrefix(round: ReviewTabReviewRound, currentRevision: String?) -> String {
        let reviewed = "reviewed \(round.revision.prefix(7))"
        guard let currentRevision, currentRevision != round.revision else {
            return "\(reviewed) · round \(round.number)"
        }
        return "\(reviewed) · now \(currentRevision.prefix(7)) · round \(round.number)"
    }

    /// The latest round reviewed something other than what the tab shows now.
    public static func isStale(_ record: ReviewTabReviewRecord?, currentRevision: String?) -> Bool {
        guard let currentRevision, let round = record?.rounds.last else { return false }
        return round.revision != currentRevision
    }
}
```

- [ ] **Step 9: Run both suites**

Run: `swift test --package-path Packages/AlasCore --filter 'ReviewTabReviewerTests|ReviewTabReviewPresentationTests'`
Expected: PASS. If the cancel test files a result, check that `cancel` bumps the generation before `runReviewer` returns (it does through `endRound`).

- [ ] **Step 10: Commit**

`feat(review): run agent reviews of review tabs in core`

---

### Task 6: Wire the tab reviewer into `AlasCoreContext`

**Files:**
- Create: `Packages/AlasCore/Sources/AlasHostCore/Core/Shepherd/AlasCoreContext+CodeReviewTurn.swift`
- Create: `Packages/AlasCore/Sources/AlasHostCore/Core/Shepherd/AlasCoreContext+TabReview.swift`
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/AlasCoreContext.swift` (property near line 84, init near 349, install near 372)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/Shepherd/AlasCoreContext+ShipReview.swift` (`runShipReviewer`, `shipReviewFailureReason`, `shipReviewerLabel`, `shipReviewComments`, the prune effect, `shipReviewTimeoutMinutes`)

**Interfaces:**
- Consumes: everything from Tasks 2-5.
- Produces:
  ```swift
  // AlasCoreContext
  public let tabReviewer: ReviewTabReviewer
  func installTabReviewerEffects()
  struct CodeReviewTurnRequest { worktreeID, checkoutKey, parentSessionID, title, reviewer, reuseSessionID, code, prompt, sessionStarted }
  func runCodeReviewTurn(_ request: CodeReviewTurnRequest) async -> CodeReviewTurnOutcome
  func codeReviewerLabel(_ reviewer: ResolvedReviewer) -> String?     // was shipReviewerLabel
  func reviewComments(_ id: ReviewSessionID) throws -> [ReviewDraftComment]   // was shipReviewComments
  static let codeReviewTimeoutMinutes = 20                             // was shipReviewTimeoutMinutes
  ```

- [ ] **Step 1: Move the reviewer turn into a shared helper**

Create `AlasCoreContext+CodeReviewTurn.swift`:

```swift
import Foundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasAgents
import AlasIntegrations

extension AlasCoreContext {
    static let codeReviewTimeoutMinutes = 20

    /// One reviewer turn, Ship's or a review tab's.
    struct CodeReviewTurnRequest {
        let worktreeID: String
        let checkoutKey: ReviewCheckoutKey
        /// A real session for Ship; `review-tab:<id>` for a tab, which keeps
        /// the reviewer an ephemeral session no ACP session owns.
        let parentSessionID: String
        let title: String
        let reviewer: ResolvedReviewer
        let reuseSessionID: String?
        let code: CodeReviewSubject.Code
        let prompt: String
        let sessionStarted: @MainActor @Sendable (String) -> Void
    }

    /// Runs the turn where `CodeReviewPlacement` says: the worktree, a
    /// scratch checkout of a commit, or one of the working tree's snapshot.
    func runCodeReviewTurn(_ request: CodeReviewTurnRequest) async -> CodeReviewTurnOutcome {
        guard let worktree = worktree(withId: request.worktreeID), let manager = orchestrationManager(for: worktree) else {
            return .failed(sessionID: nil, reason: "the worktree is gone")
        }
        let agentID = request.reviewer.agentID
        let agent = environment.agent(id: agentID)?.displayName ?? agentID
        let repository = URL(fileURLWithPath: manager.worktreePath)
        let placement = CodeReviewPlacement.decide(
            request.code,
            enforcesReadOnly: ACPSideQuestionSupportPolicy.enforcesReadOnly(agentId: agentID),
            isRemote: manager.executionRemoteHost != nil
        )
        var workingDirectory: String?
        do {
            switch placement {
            case .worktree:
                break
            case .refused:
                return .failed(sessionID: nil, reason: "\(agent) can't review an SSH worktree; pick Claude Code or Codex")
            case let .checkout(sha):
                workingDirectory = try await reviewCheckouts.prepare(request.checkoutKey, repository: repository, sha: sha).path
            case .checkoutOfWorkingTree:
                let sha = try await Self.workingTreeCommit(in: repository)
                workingDirectory = try await reviewCheckouts.prepare(request.checkoutKey, repository: repository, sha: sha).path
            }
        } catch {
            return .failed(sessionID: nil, reason: "couldn't prepare a review checkout: \(error.localizedDescription)")
        }
        guard !Task.isCancelled else { return .failed(sessionID: nil, reason: "the review was cancelled") }
        let outcome = await manager.runReviewTurn(ACPReviewTurnRequest(
            parentSessionID: request.parentSessionID,
            reuseSessionID: request.reuseSessionID,
            agentID: agentID,
            modelID: request.reviewer.modelID,
            title: request.title,
            prompt: request.prompt,
            timeout: .seconds(Self.codeReviewTimeoutMinutes * 60),
            workingDirectory: workingDirectory,
            onSessionReady: request.sessionStarted
        ))
        switch outcome {
        case let .finished(sessionID, finalText):
            return .finished(sessionID: sessionID, finalText: finalText)
        case let .failed(sessionID, failure):
            return .failed(sessionID: sessionID, reason: codeReviewFailureReason(failure, agent: agent))
        }
    }

    /// A dangling commit of the working tree, untracked files included, for
    /// a scratch checkout. Nothing in the worktree or its refs changes.
    private static func workingTreeCommit(in repository: URL) async throws -> String {
        let git = GitService()
        let tree = try await git.workingTreeSnapshot(worktreePath: repository)
        let parents = try await git.hasHead(worktreePath: repository) ? ["-p", "HEAD"] : []
        let result = try await Process.git(
            ["-c", "user.name=Alas", "-c", "user.email=alas@localhost", "commit-tree", tree] + parents + ["-m", "Alas review snapshot"],
            cwd: repository
        )
        try GitService.assertSuccess(result, op: "commit-tree")
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reads after "Review didn't finish: ".
    private func codeReviewFailureReason(_ failure: ACPReviewTurnFailure, agent: String) -> String {
        switch failure {
        case let .attachFailed(reason): "\(agent) couldn't start: \(reason)"
        case .cannotRunReadOnly: "\(agent) can't run read-only"
        case .notAccepted: "\(agent) didn't take the review prompt"
        case .timedOut: "the review ran past \(Self.codeReviewTimeoutMinutes) minutes"
        case let .turnFailed(reason): reason
        }
    }
}
```

Match the imports to the ones `AlasCoreContext+ShipReview.swift` already has; add only what the compiler asks for.

- [ ] **Step 2: Point Ship at the helper**

In `AlasCoreContext+ShipReview.swift`:
- Replace the body of `runShipReviewer` with:
  ```swift
  await runCodeReviewTurn(CodeReviewTurnRequest(
      worktreeID: run.id.worktreeID, checkoutKey: .ship(run.id), parentSessionID: run.id.sessionID,
      title: "Review before push", reviewer: run.reviewer, reuseSessionID: run.reuseSessionID,
      code: .worktree(headSHA: run.headSHA), prompt: run.prompt, sessionStarted: run.sessionStarted
  ))
  ```
  `.worktree(headSHA:)` gives Ship today's behavior: enforced agents in the worktree, others in a checkout at the head, refused on SSH.
- Delete `shipReviewFailureReason` and `shipReviewTimeoutMinutes`; grep for `shipReviewTimeoutMinutes` and use `codeReviewTimeoutMinutes`.
- Rename `shipReviewerLabel` to `codeReviewerLabel` and `shipReviewComments` to `reviewComments`, dropping `private` (make them internal) so the tab extension uses them.
- The prune effect keeps the tab reviewer's checkouts:
  ```swift
  pruneReviewCheckouts: { [weak self] live in
      guard let self else { return }
      await reviewCheckouts.pruneLeftovers(keeping: Set(live.map(ReviewCheckoutKey.ship)).union(tabReviewer.liveCheckoutKeys))
  }
  ```

- [ ] **Step 3: Add the tab reviewer to the core**

`AlasCoreContext.swift`: next to `shipReviewer`, declare `public let tabReviewer: ReviewTabReviewer`; in init next to `self.shipReviewer = ShipReviewer(store: store)` add `self.tabReviewer = ReviewTabReviewer(store: store)`; after `installShipReviewerEffects()` add `installTabReviewerEffects()`.

Create `AlasCoreContext+TabReview.swift`:

```swift
import Foundation
import AlasModel
import AlasFeatures
import AlasIntegrations

extension AlasCoreContext {
    func installTabReviewerEffects() {
        tabReviewer.effects = ReviewTabReviewer.Effects(
            context: { [weak self] worktreeID in
                guard let self, let resolved = projectAndWorktree(withWorktreeId: worktreeID) else { return nil }
                return ReviewTabReviewer.Context(
                    worktreePath: resolved.worktree.path,
                    isRemote: resolved.project.host != nil,
                    projectSettings: resolved.project.codeReview
                )
            },
            settings: { [weak self] in self?.environment.configuration().changes.codeReview ?? CodeReviewSettings() },
            agentLabel: { [weak self] reviewer in self?.codeReviewerLabel(reviewer) },
            reviewSession: { [weak self] id in (try? self?.reviewSessions.load(id: id)) ?? nil },
            comments: { [weak self] id in (try? self?.reviewComments(id)) ?? [] },
            subject: { [weak self] target, path in
                guard let self else { throw PRShepherdCLIError(message: "Alas is shutting down") }
                return try await CodeReviewSubjectResolver(providers: codeHostProviders).resolve(target, worktreePath: path)
            },
            revision: { [weak self] target, path in
                guard let self else { throw PRShepherdCLIError(message: "Alas is shutting down") }
                return try await CodeReviewSubjectResolver(providers: codeHostProviders).revision(of: target, worktreePath: path)
            },
            instructions: { path, project in
                try await CodeReviewInstructionsResolver.load(worktreePath: path, projectInstructions: project)
            },
            runReviewer: { [weak self] run in
                await self?.runCodeReviewTurn(CodeReviewTurnRequest(
                    worktreeID: run.worktreeID, checkoutKey: .tab(run.sessionID),
                    parentSessionID: "review-tab:\(run.sessionID.rawValue)", title: "Review",
                    reviewer: run.reviewer, reuseSessionID: run.reuseSessionID, code: run.code,
                    prompt: run.prompt, sessionStarted: run.sessionStarted
                )) ?? .failed(sessionID: nil, reason: "Alas is shutting down")
            },
            discardReviewer: { [weak self] worktreeID, sessionID in
                guard let self, let worktree = worktree(withId: worktreeID) else { return }
                await orchestrationManager(for: worktree)?.discardReviewSession(id: sessionID)
            },
            removeCheckout: { [weak self] id in await self?.reviewCheckouts.remove(.tab(id)) },
            file: { [weak self] filing in
                guard let self else { throw PRShepherdCLIError(message: "Alas is shutting down") }
                guard let session = try reviewSessions.load(id: filing.sessionID) else {
                    throw PRShepherdCLIError(message: "the review session is gone")
                }
                try CodeReviewFiling.file(
                    filing.result, findingIDs: filing.findingIDs, reviewerLabel: filing.reviewerLabel,
                    into: session, namespace: filing.namespace, earlierSessions: [session], marksReviewed: false,
                    drafts: reviewDrafts, sessions: reviewSessions, now: Date()
                )
                reviewCommentsDidChange()
            }
        )
    }
}
```

Check against the code, not this plan: `projectAndWorktree(withWorktreeId:)` returns `(project: ProjectConfig, worktree: Worktree)?` and `Worktree.path` is a `URL` (`shipReviewContext` and `AlasCoreContext+ShipReview.swift:165-178` use both). How Ship's `settings` effect reads `CodeReviewSettings` is at `AlasCoreContext+ShipReview.swift:29-101`; use the same expression.

`reviewCommentsDidChange()` posts `.alasReviewDraftCommentsDidChangeExternally`, which an open review tab already handles by reloading its drafts and its record (including `verdict`).

- [ ] **Step 4: Build and run the whole core test suite**

Run: `swift test --package-path Packages/AlasCore`
Expected: PASS. AGENTS.md asks for the full package run on changes under `Packages/AlasCore`.

- [ ] **Step 5: Commit**

`feat(review): wire review tab reviews into the core`

---

### Task 7: The review tab's button, status line and banner

**Files:**
- Create: `Alas/Sources/App/AppState+TabReview.swift`
- Create: `Alas/Sources/Center/ReviewWorkspace/ReviewTabReviewControls.swift`
- Modify: `Alas/Sources/App/AppState+Shepherd.swift:48-52` (`startReviewShepherd`)
- Modify: `Alas/Sources/App/AppState.swift:2421` (termination flush)
- Modify: `Alas/Sources/ACP/UI/ACPShepherdButton.swift` (`ShipReviewContext.reviewerName`/`reviewerLabel` delegate to the shared labeler; `perform` handles `.stop`)
- Modify: `Alas/Sources/Integrations/CodeHost/ReviewShepherdBlock.swift:308-320` (`ShipReviewLineAction.title` gains `.stop: "Stop"`)
- Modify: `Alas/Sources/Center/ReviewWorkspace/ReviewVerdictBanner.swift`
- Modify: `Alas/Sources/Center/ReviewWorkspace/ReviewSessionTabView.swift` (body 227-271, verdict banner 273-323, header 377-421)
- Regenerate: `Alas.xcodeproj` with `xcodegen`

**Interfaces:**
- Consumes: `AppState.core.tabReviewer`, `ReviewTabReviewPresentation`, `ShipReviewLineView`, `AgentModelPicker`, `ReviewerResolver`.
- Produces:
  ```swift
  extension AppState {
      func tabReviewFallbackAgentID(worktree: Worktree) -> String
      func startTabReview(_ sessionID: ReviewSessionID, worktree: Worktree)
      func stopTabReview(_ sessionID: ReviewSessionID)
      func openTabReviewerSession(_ sessionID: ReviewSessionID)
  }
  struct ReviewerLabeler     // shared by ShipReviewContext and ReviewTabReviewContext
  struct ReviewTabReviewContext
  struct ReviewTabReviewButton: View
  struct ReviewVerdictContext   // replaces ReviewVerdictShipContext
  enum ReviewAgainEmphasis { case normal, primary }
  ```

- [ ] **Step 1: App actions and lifecycle**

`AppState+TabReview.swift`:

```swift
import Foundation

/// Agent review from a review tab: what the tab's header button, status line
/// and verdict banner do, forwarded to `ReviewTabReviewer`.
extension AppState {
    /// What `.sameAsSession` resolves to in a tab, which has no session: the
    /// agent of the worktree's newest session, else the agent a new session
    /// there would start with.
    func tabReviewFallbackAgentID(worktree: Worktree) -> String {
        shepherdSessionCandidates(worktree: worktree).first?.agentId
            ?? defaultAgentID(projectId: worktree.projectId, worktreeRoot: worktree.path)
            ?? ""
    }

    func startTabReview(_ sessionID: ReviewSessionID, worktree: Worktree) {
        core.tabReviewer.review(sessionID, worktreeID: worktree.id, fallbackAgentID: tabReviewFallbackAgentID(worktree: worktree))
    }

    func stopTabReview(_ sessionID: ReviewSessionID) {
        core.tabReviewer.cancel(sessionID)
    }

    /// Opens the reviewer's ACP session while it is still live.
    func openTabReviewerSession(_ sessionID: ReviewSessionID) {
        guard let record = core.tabReviewer.record(for: sessionID),
              let reviewerID = record.reviewerSessionID,
              let worktree = worktree(withId: record.worktreeID)
        else { return }
        selectWorktree(id: worktree.id)
        Task { @MainActor [weak self] in
            await self?.openExistingACPSession(sessionId: reviewerID, worktree: worktree)
        }
    }
}
```

`AppState+Shepherd.swift` `startReviewShepherd()`: add `core.tabReviewer.start()` after `core.shipReviewer.start()`. `AppState.swift` termination flush: add `self?.core.tabReviewer.stop()` after `self?.core.shipReviewer.stop()`. Do not touch `AlasHost+Boot.swift`: the headless host must not start the tab reviewer.

- [ ] **Step 2: Share the reviewer labels**

At the bottom of `ReviewTabReviewControls.swift` (created in Step 3), add:

```swift
/// "Codex · gpt-5.2" for a reviewer choice, resolved through the project and
/// Settings the way a review resolves it.
@MainActor
struct ReviewerLabeler {
    let project: ProjectCodeReviewSettings?
    let global: CodeReviewSettings
    let ownerAgentID: String
    let modelCatalog: ACPAgentModelCatalog
    let knownAgents: [AgentDefinition]

    func name(_ choice: ReviewerChoice?) -> String {
        let agentID = resolved(choice).agentID
        guard !agentID.isEmpty else { return "The reviewer" }
        return knownAgents.first(where: { $0.id == agentID })?.displayName ?? agentID
    }

    func label(_ choice: ReviewerChoice?) -> String {
        let reviewer = resolved(choice)
        let name = name(choice)
        guard let modelID = reviewer.modelID else { return name }
        let model = modelCatalog.models(for: reviewer.agentID).first(where: { $0.id == modelID })?.name ?? modelID
        return "\(name) · \(model)"
    }

    private func resolved(_ choice: ReviewerChoice?) -> ResolvedReviewer {
        ReviewerResolver.resolve(ship: choice, project: project, global: global, ownerAgentID: ownerAgentID)
    }
}
```

In `ShipReviewContext` (`ACPShepherdButton.swift:279-291, 351-353`), replace the bodies of `reviewerName(_:)` and `reviewerLabel(_:)` with calls to a `ReviewerLabeler(project: project, global: global, ownerAgentID: ownerAgentID, modelCatalog: modelCatalog, knownAgents: knownAgents)`, and delete its private `resolved(_:)` if nothing else uses it. In `ShipReviewContext.perform`, add `case .stop: state.stopShipReview(id)`. In `ShipReviewLineAction.title`, add `case .stop: "Stop"`.

- [ ] **Step 3: The header button**

`ReviewTabReviewControls.swift` (above the labeler):

```swift
import SwiftUI

/// The reviewer a review tab's agent review runs with, and its labels.
@MainActor
struct ReviewTabReviewContext {
    let sessionID: ReviewSessionID
    let record: ReviewTabReviewRecord?
    let labeler: ReviewerLabeler
    let usesProjectReviewer: Bool
    let agents: [AgentDefinition]
    let modelCatalog: ACPAgentModelCatalog
    let modelCuration: @MainActor (String) -> ModelCurationControls

    init(sessionID: ReviewSessionID, worktree: Worktree, state: AppState) {
        self.sessionID = sessionID
        record = state.core.tabReviewer.record(for: sessionID)
        let project = state.projectsManager.projects.first(where: { $0.id == worktree.projectId })?.codeReview
        usesProjectReviewer = project?.reviewer != nil
        labeler = ReviewerLabeler(
            project: project,
            global: state.config.changes.codeReview,
            ownerAgentID: state.tabReviewFallbackAgentID(worktree: worktree),
            modelCatalog: state.acpModelCatalog,
            knownAgents: state.agentRegistry.agents
        )
        agents = RepositoryAgentMenuPolicy.acpAgents(from: state.enabledAgents(forProjectId: worktree.projectId))
        modelCatalog = state.acpModelCatalog
        modelCuration = { [state] in state.modelCurationControls(agentID: $0) }
    }

    /// The picker's entry for no override, naming where the reviewer comes from.
    var inheritLabel: String {
        "\(usesProjectReviewer ? "Project default" : "Settings default"): \(labeler.label(nil))"
    }
}

/// "Review with <reviewer>" in a review tab's header: the main part runs the
/// review, or stops it while it runs; the chevron picks the reviewer.
struct ReviewTabReviewButton: View {
    let context: ReviewTabReviewContext
    let start: () -> Void
    let stop: () -> Void
    let setReviewer: (ReviewerChoice?) -> Void

    @State private var pickingReviewer = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: scale.space[1]) {
            if context.record?.phase.isReviewing == true {
                AlasButton(title: "Stop", style: .normal, compact: true, action: stop)
            } else {
                AlasButton(title: "Review with \(context.labeler.label(context.record?.reviewer))", style: .normal, compact: true, action: start)
            }
            Button {
                pickingReviewer.toggle()
            } label: {
                Image(systemName: "chevron.down")
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundColor(theme.color("fg-muted"))
                    .frame(width: 22, height: 24)
            }
            .buttonStyle(.plain)
            .help("Choose the reviewer")
            .accessibilityLabel("Choose the reviewer")
            .accessibilityIdentifier("review-tab-reviewer-picker")
            .popover(isPresented: $pickingReviewer, arrowEdge: .bottom) {
                AgentModelPicker(
                    choice: Binding(get: { context.record?.reviewer }, set: setReviewer),
                    allowsSameAsSession: true,
                    inheritLabel: context.inheritLabel,
                    agents: context.agents,
                    modelCatalog: context.modelCatalog,
                    picksReviewer: true,
                    modelCuration: context.modelCuration
                )
                .padding(scale.space[3])
            }
        }
        .accessibilityIdentifier("review-tab-review-button")
    }
}
```

`ShipReviewContext.init` at `ACPShepherdButton.swift:241-258` is the source for every `AppState` accessor used here; follow it if a name differs.

- [ ] **Step 4: Generalize the verdict banner**

In `ReviewVerdictBanner.swift`, replace `ReviewVerdictShipContext` with:

```swift
/// What the banner says about the review a verdict came from: a ship round
/// or a review tab's agent review.
struct ReviewVerdictContext {
    let reviewerLabel: String
    /// "reviewed a1b2c3d · round 2 of 3"; the banner adds the time.
    let metaPrefix: String
    /// "Sent to <owner> session", when a ship round's findings went to the owner.
    var note: String? = nil
    /// Nil hides Review again.
    var reviewAgain: ReviewAgainEmphasis? = nil
    var canShipAnyway = false
    var reviewerSessionLive = false
}

enum ReviewAgainEmphasis {
    case normal
    /// The reviewed revision is no longer what the tab shows.
    case primary
}
```

The banner's `ship` property becomes `let context: ReviewVerdictContext?`. Then:
- the reviewer label `Text` reads `context.reviewerLabel` when non-empty;
- `metaLine` is `context.map { "\($0.metaPrefix) · \(time)" } ?? time`;
- `actionRow` shows `note`, then `if let reviewAgain = context.reviewAgain { AlasButton(title: "Review again", style: reviewAgain == .primary ? .primary : .normal, compact: true, action: actions.reviewAgain) }`, then Ship anyway and Open reviewer session as today;
- show the action row only when `context` has something to show (`note`, `reviewAgain`, `canShipAnyway` or `reviewerSessionLive`).

- [ ] **Step 5: Wire it into `ReviewSessionTabView`**

1. State and helpers:
   ```swift
   /// What the tab's target is at now, for the agent review's stale check.
   @State private var tabReviewRevision: String?

   private var tabReviewRecord: ReviewTabReviewRecord? {
       appState?.core.tabReviewer.record(for: tabState.sessionID)
   }

   private var tabReviewContext: ReviewTabReviewContext? {
       guard let appState, let worktree, shipRound == nil else { return nil }
       return ReviewTabReviewContext(sessionID: tabState.sessionID, worktree: worktree, state: appState)
   }

   /// Reruns the stale check when the tab reloads, a round lands, or the
   /// worktree's changes move.
   private var tabReviewRevisionCheckID: String {
       guard let latest = tabReviewRecord?.rounds.last else { return "" }
       let changes = appState?.rightPaneStore.activeState(worktreeId: tabState.worktreeId)?.changesGeneration ?? 0
       return "\(loadTaskID):\(changes):\(latest.number)"
   }
   ```
   A Ship round's session (`shipRound != nil`) gets no tab review controls: Ship drives those reviews.

2. Header: after the `providerDescription` text inside the `HStack`, add:
   ```swift
   if let context = tabReviewContext, let appState, let worktree {
       ReviewTabReviewButton(
           context: context,
           start: { appState.startTabReview(tabState.sessionID, worktree: worktree) },
           stop: { appState.stopTabReview(tabState.sessionID) },
           setReviewer: { appState.core.tabReviewer.setReviewer($0, for: tabState.sessionID, worktreeID: worktree.id) }
       )
   }
   ```

3. Status line, in `body` between `header` + `Divider()` and the verdict banner:
   ```swift
   if let context = tabReviewContext,
      let line = ReviewTabReviewPresentation.line(
          context.record, reviewerName: context.labeler.name(context.record?.reviewer),
          fileCount: loaded?.session.files.count
      ) {
       ShipReviewLineView(line: line) { performTabReviewAction($0) }
           .padding(.horizontal, scale.space[4])
           .padding(.vertical, scale.space[2])
           .frame(maxWidth: .infinity, alignment: .leading)
           .background(theme.color("bg-2"))
       Divider().overlay(theme.color("line"))
   }
   ```
   with
   ```swift
   private func performTabReviewAction(_ action: ShipReviewLineAction) {
       guard let appState, let worktree else { return }
       switch action {
       case .openSession: appState.openTabReviewerSession(tabState.sessionID)
       case .stop: appState.stopTabReview(tabState.sessionID)
       case .retry, .reviewNow: appState.startTabReview(tabState.sessionID, worktree: worktree)
       case .openReview, .shipAnyway, .sendToSession, .allow: break
       }
   }
   ```

4. Banner: pass `context: verdictContext, actions: verdictActions`, where
   ```swift
   private var verdictContext: ReviewVerdictContext? {
       if let ship = shipVerdictContext { return ship }
       guard let appState, let record = tabReviewRecord, let round = record.rounds.last else { return nil }
       let reviewerLive = record.reviewerSessionID.flatMap { appState.acpManager(forSession: $0)?.liveSession(for: $0) } != nil
       return ReviewVerdictContext(
           reviewerLabel: round.reviewerLabel,
           metaPrefix: ReviewTabReviewPresentation.metaPrefix(round: round, currentRevision: tabReviewRevision),
           reviewAgain: record.phase.isReviewing ? nil
               : ReviewTabReviewPresentation.isStale(record, currentRevision: tabReviewRevision) ? .primary : .normal,
           reviewerSessionLive: reviewerLive
       )
   }
   ```
   `shipVerdictContext` is the old `shipContext` returning a `ReviewVerdictContext`: `reviewerLabel: ship.round.reviewerLabel`, `metaPrefix: "reviewed \(ship.round.headSHA.prefix(7)) · round \(ship.round.number) of \(shipRecord.maxRounds)"`, `note: sent ? "Sent to … session" : nil`, `reviewAgain: actions.contains(.retry) ? .normal : nil`, `canShipAnyway`, `reviewerSessionLive` as today. `verdictActions` returns `shipActions` when `shipRound != nil`, else `ReviewVerdictBannerActions(reviewAgain: { appState.startTabReview(...) }, openReviewerSession: { appState.openTabReviewerSession(tabState.sessionID) })`.

5. Stale check, next to the other `.task` modifiers:
   ```swift
   .task(id: tabReviewRevisionCheckID) {
       guard !tabReviewRevisionCheckID.isEmpty, let target = headerRecord?.target else {
           tabReviewRevision = nil
           return
       }
       tabReviewRevision = await appState?.core.tabReviewer.currentRevision(of: target)
   }
   ```

- [ ] **Step 6: Regenerate the project and build**

Run: `xcodegen && xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -quiet build`
Expected: build succeeds. `git status` shows `Alas.xcodeproj/project.pbxproj` changed for the two new files.

- [ ] **Step 7: Commit**

`feat(review): run an agent review from a review tab`

Include `Alas.xcodeproj` in the commit.

---

### Task 8: Publish decision from the verdict, counts by author

**Files:**
- Modify: `Alas/Sources/Center/ReviewWorkspace/ReviewSessionTabView.swift` (`ProviderReviewPublishConfirmationState` 64-71, `openProviderPublishConfirmation` 1027-1060, `defaultProviderDecision` 1078-1086, overlay 1100-1127)
- Modify: `Alas/Sources/Center/ReviewWorkspace/ProviderReviewPublishConfirmationView.swift` (count text 51-53, 170-172)
- Test: `AlasTests/ReviewSessionTabViewTests.swift`

**Interfaces:**
- Produces:
  ```swift
  static func defaultProviderDecision(allowedDecisions: [ProviderReviewDecision], verdict: ReviewVerdict?) -> ProviderReviewDecision
  static func authorBreakdown(_ comments: [ReviewDraftComment]) -> String?
  // ProviderReviewPublishConfirmationState gains `let authorBreakdown: String?`
  // ProviderReviewPublishConfirmationView gains `var authorBreakdown: String? = nil`
  ```

- [ ] **Step 1: Write the failing tests**

Add to `ReviewSessionTabViewTests`:

```swift
@Test(arguments: [
    (ReviewVerdict?.none, [ProviderReviewDecision.comment, .approve, .requestChanges], ProviderReviewDecision.comment),
    (.approve, [.comment, .approve, .requestChanges], .approve),
    (.requestChanges, [.comment, .approve, .requestChanges], .requestChanges),
    (.approve, [.comment], .comment),
    (.comment, [.approve, .requestChanges], .approve),
])
func defaultDecisionFollowsTheAgentVerdictWhenAllowed(verdict: ReviewVerdict?, allowed: [ProviderReviewDecision], expected: ProviderReviewDecision) {
    #expect(ReviewSessionTabView.defaultProviderDecision(allowedDecisions: allowed, verdict: verdict) == expected)
}

@Test func authorBreakdownNamesAgentsBeforeTheUser() {
    func comment(_ id: String, _ author: ReviewDraftCommentAuthor?) -> ReviewDraftComment {
        ReviewDraftComment(
            id: id, sessionID: ReviewSessionTarget.draftCommit(worktreeID: "wt", repositoryPath: URL(fileURLWithPath: "/tmp/wt")).draftSessionID,
            fileID: DiffReviewFileID(namespace: "github-pr", path: "a"),
            path: "a", anchor: .file, bodyMarkdown: id, state: .active,
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0), author: author
        )
    }
    let mixed = [comment("1", .user), comment("2", .agent(name: "Codex · gpt-5.2")), comment("3", .agent(name: "Codex · gpt-5.2")), comment("4", nil), comment("5", .agent(name: "Codex · gpt-5.2"))]
    #expect(ReviewSessionTabView.authorBreakdown(mixed) == "3 from Codex · 2 from you")
    #expect(ReviewSessionTabView.authorBreakdown([comment("1", .user)]) == nil)
}
```

- [ ] **Step 2: Run and see them fail**

Run: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/ReviewSessionTabViewTests test`
Expected: build failure on the new signatures.

- [ ] **Step 3: Implement**

```swift
/// The agent's verdict when the provider allows that decision, else Comment
/// when allowed, else the first allowed one.
static func defaultProviderDecision(
    allowedDecisions: [ProviderReviewDecision],
    verdict: ReviewVerdict?
) -> ProviderReviewDecision {
    let preferred: ProviderReviewDecision? = switch verdict {
    case .approve: .approve
    case .requestChanges: .requestChanges
    case .comment: .comment
    case nil: nil
    }
    if let preferred, allowedDecisions.contains(preferred) { return preferred }
    if allowedDecisions.contains(.comment) { return .comment }
    return allowedDecisions.first ?? .comment
}

/// "3 from Codex · 1 from you": everything posts under the user's account,
/// so the confirmation says who wrote it. Nil when the user wrote it all.
static func authorBreakdown(_ comments: [ReviewDraftComment]) -> String? {
    var agents: [(name: String, count: Int)] = []
    var mine = 0
    for comment in comments {
        switch comment.effectiveAuthor {
        case .user:
            mine += 1
        case let .agent(label):
            // "Codex · gpt-5.2" → "Codex", so the separator stays unambiguous.
            let name = label.components(separatedBy: " · ").first.flatMap { $0.isEmpty ? nil : $0 } ?? "an agent"
            if let index = agents.firstIndex(where: { $0.name == name }) {
                agents[index].count += 1
            } else {
                agents.append((name, 1))
            }
        }
    }
    guard !agents.isEmpty else { return nil }
    let parts = agents.map { "\($0.count) from \($0.name)" } + (mine > 0 ? ["\(mine) from you"] : [])
    return parts.joined(separator: " · ")
}
```

Update the existing callers of `defaultProviderDecision(allowedDecisions:)` (one in `openProviderPublishConfirmation`, any in tests) to pass `verdict: record?.verdict?.verdict` (tests: `verdict: nil`). Add `let authorBreakdown: String?` to `ProviderReviewPublishConfirmationState`, set it from `Self.authorBreakdown(comments)` in `openProviderPublishConfirmation`, and pass it through the overlay. In `ProviderReviewPublishConfirmationView`, add `var authorBreakdown: String? = nil` after `account`, and render `Text(authorBreakdown.map { "\(commentCountText): \($0)" } ?? commentCountText)`. The paired composer call site keeps compiling through the default.

- [ ] **Step 4: Run the suite**

Run: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/ReviewSessionTabViewTests test`
Expected: PASS. Check the `Test run with N tests in M suites` line names the suite.

- [ ] **Step 5: Commit**

`feat(review): preselect the publish decision from the agent's verdict`

---

### Task 9: Verify end to end

**Files:** none changed unless a check fails.

- [ ] **Step 1: Core suites**

Run: `swift test --package-path Packages/AlasCore`
Expected: PASS.

- [ ] **Step 2: App build and the touched app suite**

Run the Task 8 Step 4 command, then the build command from Task 7 Step 6.
Expected: both succeed.

- [ ] **Step 3: Drive it in the app**

Build and launch Alas Dev, preferably in the worktree's VM (`vm_status`, then copy the built app to the transfer folder and open it with `vm_run`). In a worktree with an enabled Codex or Claude Code agent:
1. Make an unstaged edit, stage a new file, add an untracked file. Open Review → local changes (all).
2. The header shows "Review with <Settings default reviewer>". The chevron opens the picker with "Settings default: …".
3. Click it. The button turns into Stop and the status line reads "<Agent> is reviewing 3 files…" with Open session and Stop.
4. When it finishes, the banner shows the verdict, "reviewed <7 hex> · round 1 · <time>", Review again and, while live, Open reviewer session. Findings show in the rail under the agent's name, inline on their lines.
5. Dismiss one finding, edit a file, and wait for the banner to read "reviewed X · now Y" with Review again as the primary button. Run it; the dismissed finding is not raised again.
6. Close the review tab and reopen local changes review: the same session, findings and verdict come back.
7. Start a review and quit Alas mid-run. On relaunch the status line reads "Alas quit during the review" with Retry.

Report exactly which steps ran and what each showed.

- [ ] **Step 4: Commit any fixes from Step 3**

Each fix is its own Conventional Commit.
