import Testing
import Foundation
@testable import Alas

@MainActor
@Suite(.serialized)
struct MergeConflictTabModelTests {
    fileprivate static func makeRepo() async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-mctm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await Process.git(["init", "-q", "-b", "main"], cwd: dir)
        _ = try await Process.git(["config", "user.email", "t@e"], cwd: dir)
        _ = try await Process.git(["config", "user.name", "t"], cwd: dir)
        _ = try await Process.git(["config", "commit.gpgsign", "false"], cwd: dir)
        return dir
    }

    fileprivate static func writeFile(_ repo: URL, _ name: String, _ contents: String) throws {
        try contents.write(
            to: repo.appendingPathComponent(name),
            atomically: true,
            encoding: .utf8
        )
    }

    /// Same conflict-producing layout as Plan 1's GitServiceMergeTests:
    /// base → feature edits a.txt; main edits a.txt differently.
    fileprivate static func makeConflictingBranches(_ repo: URL) async throws {
        try writeFile(repo, "a.txt", "base line\n")
        _ = try await Process.git(["add", "a.txt"], cwd: repo)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "-b", "feature"], cwd: repo)
        try writeFile(repo, "a.txt", "feature line\n")
        _ = try await Process.git(["commit", "-q", "-am", "feature"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "main"], cwd: repo)
        try writeFile(repo, "a.txt", "main line\n")
        _ = try await Process.git(["commit", "-q", "-am", "main"], cwd: repo)
    }

    /// Sets up two conflict regions in `a.txt` so per-block accept
    /// tests can target the second conflict explicitly. Base has 7
    /// lines; feature and main each edit lines 1 and 7, with 5 context
    /// lines in between — enough for git to produce two disjoint hunks.
    fileprivate static func makeTwoConflictBranches(_ repo: URL) async throws {
        try writeFile(repo, "a.txt", "L1 base\nL2 keep\nL3 keep\nL4 keep\nL5 keep\nL6 keep\nL7 base\n")
        _ = try await Process.git(["add", "a.txt"], cwd: repo)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "-b", "feature"], cwd: repo)
        try writeFile(repo, "a.txt", "L1 feature\nL2 keep\nL3 keep\nL4 keep\nL5 keep\nL6 keep\nL7 feature\n")
        _ = try await Process.git(["commit", "-q", "-am", "feature"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "main"], cwd: repo)
        try writeFile(repo, "a.txt", "L1 main\nL2 keep\nL3 keep\nL4 keep\nL5 keep\nL6 keep\nL7 main\n")
        _ = try await Process.git(["commit", "-q", "-am", "main"], cwd: repo)
    }

    /// PRE-text + conflict + POST-text: base, feature, and main share a
    /// header and footer line and each edit only the middle line.
    fileprivate static func makeContextConflictBranches(_ repo: URL) async throws {
        try writeFile(repo, "a.txt", "header line\nbase mid\nfooter line\n")
        _ = try await Process.git(["add", "a.txt"], cwd: repo)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "-b", "feature"], cwd: repo)
        try writeFile(repo, "a.txt", "header line\nfeature mid\nfooter line\n")
        _ = try await Process.git(["commit", "-q", "-am", "feature"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "main"], cwd: repo)
        try writeFile(repo, "a.txt", "header line\nmain mid\nfooter line\n")
        _ = try await Process.git(["commit", "-q", "-am", "main"], cwd: repo)
    }

    fileprivate enum ConflictFixture {
        case singleConflict
        case twoConflicts
        case contextConflict
    }

    /// One real repo per fixture shape, built once (real `git init`,
    /// commits, and a conflicting `git merge feature`) and left mid-merge.
    /// The suite is `.serialized` and main-actor isolated, so this cache
    /// is only touched from one test at a time.
    private static var conflictTemplates: [ConflictFixture: URL] = [:]

    /// A fresh, private copy of the mid-merge template for `fixture`.
    /// Copying the directory (worktree + `.git`, including `MERGE_HEAD`
    /// and the index's conflict stages) yields the same repository state
    /// the per-test init/commit/merge sequence produced, without
    /// re-running a dozen git processes per test. Each test owns and
    /// deletes its copy, so mutations (staging, `merge --abort`) never
    /// leak across tests.
    fileprivate static func conflictedRepo(_ fixture: ConflictFixture) async throws -> URL {
        let template: URL
        if let cached = conflictTemplates[fixture] {
            template = cached
        } else {
            let repo = try await makeRepo()
            switch fixture {
            case .singleConflict: try await makeConflictingBranches(repo)
            case .twoConflicts: try await makeTwoConflictBranches(repo)
            case .contextConflict: try await makeContextConflictBranches(repo)
            }
            _ = try await Process.git(["merge", "feature", "--no-edit"], cwd: repo)
            conflictTemplates[fixture] = repo
            template = repo
        }
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-mctm-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: template, to: copy)
        return copy
    }

    @Test func loadPopulatesSidesAndRegions() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()

        #expect(model.conflictedFile?.local == "main line\n")
        #expect(model.conflictedFile?.remote == "feature line\n")
        #expect(model.conflictedFile?.base == "base line\n")
        #expect(model.regions.count >= 1)
        #expect(model.conflictCount == 1)
        #expect(model.currentConflictIndex == 0)
        #expect(model.resultText.contains("<<<<<<<"))
    }

    @Test func loadOnNonConflictedFileRecordsError() async throws {
        let repo = try await Self.makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        try Self.writeFile(repo, "a.txt", "hi\n")
        _ = try await Process.git(["add", "a.txt"], cwd: repo)
        _ = try await Process.git(["commit", "-q", "-m", "init"], cwd: repo)

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        #expect(model.conflictedFile == nil)
        #expect(model.loadError != nil)
    }

    @Test func acceptLocalReplacesMarkerBlockWithLocalContent() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()

        model.acceptLocal()
        #expect(!model.resultText.contains("<<<<<<<"))
        #expect(model.resultText.contains("main line"))
        #expect(model.conflictCount == 0)
        #expect(model.currentConflictIndex == nil)
    }

    @Test func acceptRemoteReplacesMarkerBlockWithRemoteContent() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()

        model.acceptRemote()
        #expect(!model.resultText.contains("<<<<<<<"))
        #expect(model.resultText.contains("feature line"))
    }

    @Test func acceptBothPreservesBothSides() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()

        model.acceptBoth()
        #expect(!model.resultText.contains("<<<<<<<"))
        #expect(model.resultText.contains("main line"))
        #expect(model.resultText.contains("feature line"))
    }

    // MARK: - Undo

    private static let undoConflicts = """
    head
    <<<<<<< HEAD
    a-ours
    =======
    a-theirs
    >>>>>>> feature
    middle
    <<<<<<< HEAD
    b-ours
    =======
    b-theirs
    >>>>>>> feature
    tail

    """

    /// A model with two conflicts and no git behind it, and a clock the test moves.
    private final class UndoClock: @unchecked Sendable { var date = Date(timeIntervalSince1970: 0) }

    private static func undoModel(clock: UndoClock = UndoClock()) -> MergeConflictTabModel {
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService(),
            now: { clock.date }
        )
        model.resultText = undoConflicts
        model.reparse()
        return model
    }

    enum UndoableEdit: String, CaseIterable, Sendable {
        case local, remote, both, blockLocal, blockRemote, typing, proposal
    }

    @Test(arguments: UndoableEdit.allCases)
    func undoAndRedoRestoreEveryKindOfEdit(edit: UndoableEdit) throws {
        let model = Self.undoModel()
        let regions = model.regions
        switch edit {
        case .local: model.acceptLocal()
        case .remote: model.acceptRemote()
        case .both: model.acceptBoth()
        case .blockLocal: model.acceptLocal(for: try #require(model.allConflictBlocks().last))
        case .blockRemote: model.acceptRemote(for: try #require(model.allConflictBlocks().last))
        case .typing: model.applyEditedFullText("head!\na-ours\na-theirs\nmiddle\nb-ours\nb-theirs\ntail\n")
        case .proposal:
            model.setAgentProposalForTesting("all merged\n")
            model.applyAgentProposal()
        }
        let edited = model.resultText
        #expect(edited != Self.undoConflicts)

        model.undo()
        #expect(model.resultText == Self.undoConflicts)
        #expect(model.regions == regions)
        #expect(!model.canUndo)

        model.redo()
        #expect(model.resultText == edited)
        #expect(!model.canRedo)
    }

    @Test func undoingAPerBlockAcceptLandsOnTheReopenedConflict() throws {
        let model = Self.undoModel()
        #expect(model.currentConflictIndex == 0)
        model.acceptLocal(for: try #require(model.allConflictBlocks().last))
        #expect(model.currentConflictIndex == 0)

        model.undo()
        #expect(model.currentConflictIndex == 1)

        model.redo()
        #expect(model.currentConflictIndex == 0)
        #expect(model.conflictCount == 1)
    }

    @Test func stepsUndoInOrderAcrossAcceptsAndTyping() {
        let model = Self.undoModel()
        model.acceptLocal()
        let afterAccept = model.resultText
        model.applyEditedFullText("head!\na-ours\nmiddle\nb-ours\nb-theirs\ntail\n")
        let afterTyping = model.resultText
        #expect(afterTyping != afterAccept)

        model.undo()
        #expect(model.resultText == afterAccept)
        model.undo()
        #expect(model.resultText == Self.undoConflicts)
        model.redo()
        model.redo()
        #expect(model.resultText == afterTyping)
    }

    @Test func typingUndoesInGroupsSplitByPausesAndActions() {
        let clock = UndoClock()
        let model = Self.undoModel(clock: clock)
        model.acceptLocal()
        model.acceptLocal()
        let start = model.resultText
        #expect(start == "head\na-ours\nmiddle\nb-ours\ntail\n")

        model.applyEditedFullText("head1\na-ours\nmiddle\nb-ours\ntail\n")
        clock.date += 0.5
        model.applyEditedFullText("head12\na-ours\nmiddle\nb-ours\ntail\n")
        let firstGroup = model.resultText
        clock.date += 5
        model.applyEditedFullText("head123\na-ours\nmiddle\nb-ours\ntail\n")

        model.undo()
        #expect(model.resultText == firstGroup)
        model.undo()
        #expect(model.resultText == start)
    }

    @Test func aNewEditDropsRedoAndAnUnchangedOneRecordsNothing() {
        let model = Self.undoModel()
        model.acceptLocal()
        model.undo()
        #expect(model.canRedo)

        model.applyEditedFullText(
            "head\na-ours\na-theirs\nmiddle\nb-ours\nb-theirs\ntail\n"
        )
        #expect(model.canRedo, "The same text is no edit, so redo survives it")
        #expect(!model.canUndo)

        model.acceptRemote()
        #expect(!model.canRedo)
    }

    @Test func undoAndRedoPutTheSelectionBack() {
        let clock = UndoClock()
        let model = Self.undoModel(clock: clock)
        model.acceptLocal()
        model.acceptLocal()
        let before = NSRange(location: 2, length: 0)

        // Typing: back to where the group started, forward to where it ended.
        model.applyEditedFullText("heXad\na-ours\nmiddle\nb-ours\ntail\n", selectionBefore: before)
        model.noteResultSelection(NSRange(location: 3, length: 0))
        clock.date += 0.5
        model.applyEditedFullText(
            "heXYad\na-ours\nmiddle\nb-ours\ntail\n", selectionBefore: NSRange(location: 3, length: 0)
        )
        let after = NSRange(location: 4, length: 0)
        model.noteResultSelection(after)
        let restores = model.selectionRestoreCount

        model.undo()
        #expect(model.restoredSelection == before)
        #expect(model.selectionRestoreCount == restores + 1)

        model.redo()
        #expect(model.restoredSelection == after)
        #expect(model.selectionRestoreCount == restores + 2)
    }

    @Test func undoingAnAcceptPutsTheSelectionFromBeforeIt() {
        let model = Self.undoModel()
        let selection = NSRange(location: 6, length: 3)
        model.noteResultSelection(selection)

        model.acceptLocal()
        model.noteResultSelection(NSRange(location: 0, length: 0))
        model.undo()

        #expect(model.restoredSelection == selection)
    }

    @Test func aPendingProposalHoldsUndoBack() {
        let model = Self.undoModel()
        model.acceptLocal()
        model.setAgentProposalForTesting("all merged\n")
        let text = model.resultText

        #expect(!model.canUndo)
        model.undo()
        #expect(model.resultText == text)

        model.discardAgentProposal()
        #expect(model.canUndo)
    }

    @Test func reloadingClearsTheHistory() async {
        let model = Self.undoModel()
        model.acceptLocal()
        await model.load()
        #expect(!model.canUndo)
    }

    @Test func nextAndPreviousNavigateConflicts() {
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        // Bypass load() and inject a synthetic two-conflict resultText.
        model.resultText = """
        head
        <<<<<<< HEAD
        a-ours
        =======
        a-theirs
        >>>>>>> feature
        middle
        <<<<<<< HEAD
        b-ours
        =======
        b-theirs
        >>>>>>> feature
        tail

        """
        model.reparse()
        #expect(model.conflictCount == 2)
        #expect(model.currentConflictIndex == 0)

        model.nextConflict()
        #expect(model.currentConflictIndex == 1)
        model.nextConflict()
        #expect(model.currentConflictIndex == 1) // clamped at last

        model.previousConflict()
        #expect(model.currentConflictIndex == 0)
        model.previousConflict()
        #expect(model.currentConflictIndex == 0) // clamped at first
    }

    @Test func acceptingLastConflictAnchorsCursorToPreviousNotZero() {
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        // Three conflicts. User is at the third (last). Accept it.
        // Cursor should land on the new last (ordinal 1), NOT on ordinal 0.
        model.resultText = """
        head
        <<<<<<< HEAD
        a-ours
        =======
        a-theirs
        >>>>>>> feature
        middle1
        <<<<<<< HEAD
        b-ours
        =======
        b-theirs
        >>>>>>> feature
        middle2
        <<<<<<< HEAD
        c-ours
        =======
        c-theirs
        >>>>>>> feature
        tail

        """
        model.reparse()
        #expect(model.conflictCount == 3)
        model.nextConflict()   // 0 → 1
        model.nextConflict()   // 1 → 2 (last)
        #expect(model.currentConflictIndex == 2)

        model.acceptLocal()    // resolves the last; reparse runs
        #expect(model.conflictCount == 2)
        #expect(model.currentConflictIndex == 1)   // anchored at new last, not 0
    }

    @Test func markFileResolvedStagesViaGitService() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        model.acceptLocal()
        try await model.markFileResolved()

        // After mark-resolved, status no longer lists a.txt as conflicted.
        let changes = try await GitService().status(worktreePath: repo)
        let entry = changes.first { $0.path == "a.txt" }
        #expect(entry?.conflict == nil)
    }

    @Test func markFileResolvedDoesNotRecreateMissingFile() async throws {
        // Build a deletedByUs (DU) conflict: feature modifies a.txt, main
        // deletes it. After the merge, the working tree has a.txt (theirs'
        // content). Then simulate the user choosing "Keep deleted" via the
        // right-pane action (Plan 1) — which removes the file from disk
        // BEFORE the user opens the merge editor. Now if Mark resolved
        // writes resultText (empty for a non-existing file), it would
        // recreate the file as a 0-byte addition. It must not.
        let repo = try await Self.makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        try Self.writeFile(repo, "a.txt", "base\n")
        _ = try await Process.git(["add", "a.txt"], cwd: repo)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "-b", "feature"], cwd: repo)
        try Self.writeFile(repo, "a.txt", "feature modification\n")
        _ = try await Process.git(["commit", "-q", "-am", "feature"], cwd: repo)
        _ = try await Process.git(["checkout", "-q", "main"], cwd: repo)
        _ = try await Process.git(["rm", "-q", "a.txt"], cwd: repo)
        _ = try await Process.git(["commit", "-q", "-m", "delete a"], cwd: repo)
        // Merge feature → main: ours deleted, theirs modified → DU.
        _ = try await Process.git(["merge", "feature", "--no-edit"], cwd: repo)

        // Simulate the user picking "Keep deleted" from the right pane:
        // remove the on-disk file.
        try FileManager.default.removeItem(at: repo.appendingPathComponent("a.txt"))

        // Now: open the merge editor for that path and click Mark resolved.
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        // load() will see the entry as still conflicted (until we stage).
        await model.load()
        try await model.markFileResolved()

        // The file must NOT have been recreated.
        let recreated = FileManager.default.fileExists(
            atPath: repo.appendingPathComponent("a.txt").path
        )
        #expect(recreated == false)
    }

    @Test func loadSnapshotsInitialConflictCount() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        #expect(model.initialConflictCount == 1)
        model.acceptLocal()
        // After resolution, the snapshot survives:
        #expect(model.initialConflictCount == 1)
        #expect(model.conflictCount == 0)
    }

    private static let twoConflictText = """
    head
    <<<<<<< HEAD
    a-ours
    =======
    a-theirs
    >>>>>>> feature
    middle
    <<<<<<< HEAD
    b-ours
    =======
    b-theirs
    >>>>>>> feature
    tail

    """

    private static func twoConflictModel() -> MergeConflictTabModel {
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        model.resultText = twoConflictText
        model.reparse()
        return model
    }

    private static func appleExplainer(
        _ generate: @escaping @MainActor @Sendable (LocalTextGenerationRequest) async -> String?
    ) -> MergeConflictExplainer {
        MergeConflictExplainer(
            engine: RecordingExplanationEngine(text: ""),
            isAppleIntelligenceAvailable: { true },
            generateWithAppleIntelligence: generate,
            isMLXAvailable: { false }
        )
    }

    private static func conflictBlocks(_ model: MergeConflictTabModel) -> [ConflictBlock] {
        model.regions.compactMap { region in
            if case .conflict(let block) = region { return block } else { return nil }
        }
    }

    @Test func explanationFollowsItsBlockWhenAnEarlierConflictIsResolved() async {
        let model = Self.twoConflictModel()
        model.nextConflict()
        let explainer = Self.appleExplainer { _ in
            #"{"conflict": 2, "cause": "Both edit b.", "local": "Keep ours.", "remote": "Keep theirs."}"#
        }

        await model.explainCurrentConflict(using: explainer)
        model.previousConflict()
        model.acceptLocal()

        let remaining = Self.conflictBlocks(model)
        #expect(remaining.count == 1)
        #expect(model.explanation(for: remaining[0])?.cause == "Both edit b.")
    }

    @Test func failedExplanationIsNotRepeatedUntilRetried() async {
        let model = Self.twoConflictModel()
        let calls = CallCounter()
        let explainer = Self.appleExplainer { _ in
            await calls.increment()
            return "not json"
        }

        await model.explainCurrentConflict(using: explainer)
        await model.explainCurrentConflict(using: explainer)
        #expect(await calls.value == 1)
        #expect(model.failedExplanationKeys.count == 1)

        await model.explainCurrentConflict(using: explainer, retry: true)
        #expect(await calls.value == 2)
    }

    @Test func editingTheHunkDuringExplanationCancelsAndDiscardsIt() async {
        let model = Self.twoConflictModel()
        let gate = GenerationGate()
        let explainer = Self.appleExplainer { _ in
            await gate.wait()
            return #"{"conflict": 1, "cause": "Both edit a.", "local": "Keep ours.", "remote": "Keep theirs."}"#
        }
        let explaining = Task { await model.explainCurrentConflict(using: explainer) }
        await gate.waitUntilStarted()
        #expect(model.explainingKey != nil)

        model.resultText = Self.twoConflictText.replacingOccurrences(of: "a-ours", with: "a-edited")
        model.reparse()
        #expect(model.explainingKey == nil)
        await gate.release()
        await explaining.value

        #expect(model.explanations.isEmpty)
    }

    @Test func applyAgentProposalReplacesResultTextAndReparses() {
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        model.resultText = """
        <<<<<<< HEAD
        ours
        =======
        theirs
        >>>>>>> feature

        """
        model.reparse()
        #expect(model.conflictCount == 1)
        model.setAgentProposalForTesting("merged content\n")
        #expect(model.agentProposal == "merged content\n")
        model.applyAgentProposal()
        #expect(model.resultText == "merged content\n")
        #expect(model.conflictCount == 0)
        #expect(model.agentProposal == nil)
    }

    @Test func loadClearsAnyPendingAgentProposal() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        // Simulate a pending agent proposal from a prior session/conflict.
        model.setAgentProposalForTesting("stale proposal\n")
        #expect(model.agentProposal != nil)

        // Reloading the tab (e.g. re-focused for a fresh conflict) must
        // clear the stale proposal so the user can't accidentally Apply
        // it onto the newly loaded conflict.
        await model.load()
        #expect(model.agentProposal == nil)
    }

    @Test func loadGenerationIncrementsOnEveryLoadAttempt() async throws {
        // Both successful and failed loads must bump the generation — stale
        // async guards (binary cache, requestAgentResolveFile) rely on it
        // changing even when a reload fails.
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        #expect(model.loadGeneration == 0)
        await model.load()
        let first = model.loadGeneration
        #expect(first > 0)
        await model.load()
        #expect(model.loadGeneration > first)

        // Now make load() fail by abort'ing the merge so a.txt is no longer
        // conflicted. The generation must still bump.
        _ = try await Process.git(["merge", "--abort"], cwd: repo)
        let beforeFailedLoad = model.loadGeneration
        await model.load()
        #expect(model.loadError != nil)
        #expect(model.loadGeneration > beforeFailedLoad)
    }

    /// A peer's Ask Agent goes to the host with the result as edited so far,
    /// and a refusal keeps the host's reason for the editor to show.
    @Test func aSourceProposesFromTheEditedResultAndKeepsItsRefusal() async throws {
        let merged = "<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> feature\n"
        let file = ConflictedFile(
            relativePath: "a.txt", kind: .bothModified, base: nil, local: "ours\n", remote: "theirs\n",
            merged: merged, isBinary: false
        )
        var sent: [String] = []
        var refusal: String?
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/"),
            relativePath: "a.txt",
            source: MergeConflictSource(
                load: { file },
                resolve: { _ in },
                propose: { text in
                    sent.append(text)
                    if let refusal { throw NativePeerReviewGitClientError(message: refusal) }
                    return "both\n"
                }
            )
        )
        await model.load()
        model.resultText = merged.replacingOccurrences(of: "ours", with: "mine")
        model.reparse()

        await model.requestSourceProposal()
        #expect(sent == [merged.replacingOccurrences(of: "ours", with: "mine")])
        #expect(model.agentProposal == "both\n")
        #expect(!model.agentBusy)

        model.discardAgentProposal()
        refusal = "Pick an AI tool in Alas Settings → Changes."
        await model.requestSourceProposal()
        #expect(model.agentProposal == nil)
        #expect(model.agentError == refusal)
    }

    @Test func discardAgentProposalClearsProposalAndKeepsResultText() {
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        model.resultText = "before\n"
        model.setAgentProposalForTesting("after\n")
        model.discardAgentProposal()
        #expect(model.agentProposal == nil)
        #expect(model.resultText == "before\n")
    }

    @Test func acceptLocalForBlockTargetsThatBlockNotCurrentIndex() async throws {
        let repo = try await Self.conflictedRepo(.twoConflicts)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        #expect(model.conflictCount == 2)
        let blocks = model.allConflictBlocks()
        #expect(blocks.count == 2)
        let secondBlock = try #require(blocks.last)
        // Cursor is at ordinal 0 after load(); accept block 1.
        #expect(model.currentConflictIndex == 0)
        model.acceptLocal(for: secondBlock)
        #expect(model.conflictCount == 1)
        let remaining = try #require(model.allConflictBlocks().first)
        #expect(remaining.local.contains("L1 main"))
    }

    @Test func wordDiffModeIsMutableAndDoesNotResetOnReload() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        model.wordDiffMode = .characters
        await model.load()
        #expect(model.wordDiffMode == .characters)
    }

    @Test func flatTextForWritingSerializesRegionsWithoutMarkers() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        let flat = model.flatTextForWriting()
        #expect(!flat.contains("<<<<<<<"))
        #expect(!flat.contains("======="))
        #expect(!flat.contains(">>>>>>>"))
        #expect(flat.contains("main line"))
        #expect(flat.contains("feature line"))
    }

    @Test func acceptForBlockShiftsLaterCursorDownByOne() async throws {
        let repo = try await Self.conflictedRepo(.twoConflicts)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        #expect(model.conflictCount == 2)
        let firstBlock = try #require(model.allConflictBlocks().first)
        // Position cursor on the SECOND conflict (ordinal 1), then
        // accept the FIRST. Expected: cursor lands on ordinal 0 (the
        // formerly-ordinal-1 block, now the only one left).
        model.nextConflict()
        #expect(model.currentConflictIndex == 1)
        model.acceptLocal(for: firstBlock)
        #expect(model.conflictCount == 1)
        #expect(model.currentConflictIndex == 0)
    }

    @Test func setRowContentEditsTextRegion() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        // The fixture's conflict is the whole file (single conflict
        // block, no surrounding text). After resolving via accept
        // LOCAL we get a single .text region containing "main line".
        let block = try #require(model.allConflictBlocks().first)
        model.acceptLocal(for: block)
        #expect(model.conflictCount == 0)
        model.setRowContent(at: 0, to: "edited line")
        #expect(model.flatTextForWriting().contains("edited line"))
        #expect(!model.flatTextForWriting().contains("main line"))
    }

    @Test func setRowContentEditsLocalHunkAndPreservesRemote() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        #expect(model.conflictCount == 1)
        // Conflict spans rows 0 (LOCAL "main line") and 1 (REMOTE
        // "feature line"). Edit row 0 → LOCAL becomes "renamed line".
        model.setRowContent(at: 0, to: "renamed line")
        let block = try #require(model.allConflictBlocks().first)
        #expect(block.local.contains("renamed line"))
        #expect(block.remote.contains("feature line"))
        #expect(model.conflictCount == 1) // structure preserved
    }

    @Test func setRowContentPreservesMarkerStructureForFutureAccepts() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        #expect(model.conflictCount == 1)
        // Edit the LOCAL hunk's first row inline.
        model.setRowContent(at: 0, to: "tweaked main line")
        // After the edit, resultText should still contain the marker
        // structure so a subsequent acceptLocal can find the block.
        #expect(model.resultText.contains("<<<<<<<"))
        #expect(model.resultText.contains("======="))
        #expect(model.resultText.contains(">>>>>>>"))
        // And accepting LOCAL must actually resolve the conflict.
        let block = try #require(model.allConflictBlocks().first)
        model.acceptLocal(for: block)
        #expect(model.conflictCount == 0)
        #expect(model.flatTextForWriting().contains("tweaked main line"))
    }

    @Test func applyEditedFullTextHandlesDeletion() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        let originalBlock = try #require(model.allConflictBlocks().first)
        // Conflict: local "main line\n", remote "feature line\n".
        // RESULT pane shows: ["main line", "feature line"] = 2 lines.
        // Simulate user deleting the remote line.
        model.applyEditedFullText("main line\n")
        let block = try #require(model.allConflictBlocks().first)
        #expect(block.local.contains("main line"))
        #expect(block.remote == "")
        _ = originalBlock
    }

    @Test func applyEditedFullTextAbsorbsInsertedLinesIntoLocalHunk() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        // Conflict: local "main line\n", remote "feature line\n".
        // RESULT (markerless, stacked) = "main line\nfeature line\n".
        // User adds a new line inside LOCAL hunk by typing Enter after
        // "main line". New buffer = "main line\nextra\nfeature line\n".
        model.applyEditedFullText("main line\nextra\nfeature line\n")
        let block = try #require(model.allConflictBlocks().first)
        #expect(block.local.contains("main line"))
        #expect(block.local.contains("extra"))
        #expect(block.remote.contains("feature line"))
    }

    @Test func applyEditedFullTextSkipsBaseRowsWhenShowBaseIsOn() async throws {
        // Build a zdiff3-style conflict with BASE.
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        model.resultText = "<<<<<<< HEAD\nL\n||||||| ancestor\nB\n=======\nR\n>>>>>>> feature\n"
        model.reparse()
        let block = try #require(model.allConflictBlocks().first)
        #expect(block.base == "B\n")
        // With showBase ON, RESULT pane shows L, B, R (3 rows).
        // User edits L to "L-edited". New buffer = "L-edited\nB\nR\n".
        model.applyEditedFullText("L-edited\nB\nR\n", showBase: true)
        let updated = try #require(model.allConflictBlocks().first)
        #expect(updated.local.contains("L-edited"))
        #expect(updated.remote.contains("R")) // unchanged, NOT "B"
        #expect(updated.base == "B\n") // BASE preserved as-is
        _ = block
    }

    @Test func applyEditedFullTextAppendsTrailingLinesAtEndOfFile() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        let block = try #require(model.allConflictBlocks().first)
        model.acceptLocal(for: block)
        // After accept LOCAL, the file is "main line\n" (a single .text region).
        // User appends a new line at the end.
        model.applyEditedFullText("main line\nappended\n")
        #expect(model.flatTextForWriting().contains("appended"))
    }

    @Test func acceptAfterEditedHunkUsesUpdatedLineRanges() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        // Edit the LOCAL hunk to add a new line.
        // Original RESULT pane content (markerless, stacked):
        //   "main line\nfeature line\n"
        // After insert in LOCAL: "main line\nextra local\nfeature line\n"
        model.applyEditedFullText("main line\nextra local\nfeature line\n")
        let block = try #require(model.allConflictBlocks().first)
        #expect(block.local.contains("extra local"))
        // Now accept LOCAL. The accept must replace the FULL marker
        // block in resultText, even though the block's line count
        // grew. After accept: conflictCount == 0, and the file
        // contains both LOCAL lines without any leftover markers.
        model.acceptLocal(for: block)
        #expect(model.conflictCount == 0)
        let flat = model.flatTextForWriting()
        #expect(flat.contains("main line"))
        #expect(flat.contains("extra local"))
        #expect(!flat.contains("<<<<<<<"))
        #expect(!flat.contains("======="))
        #expect(!flat.contains(">>>>>>>"))
    }

    @Test func flatTextForWritingSkipsBlankLineForEmptySideOfConflict() async throws {
        // Simulate an addedByThem-style conflict: empty LOCAL, real REMOTE.
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        model.resultText = "<<<<<<< HEAD\n=======\nadded by them\n>>>>>>> feature\n"
        model.reparse()
        let flat = model.flatTextForWriting()
        // No leading blank line; just the REMOTE content.
        #expect(flat == "added by them\n")
    }

    @Test func applyEditedFullTextKeepsInsertedContextLineOutOfConflictHunk() async throws {
        // Fixture with PRE-text + conflict + POST-text, so there is a
        // text region BEFORE the conflict.
        let repo = try await Self.conflictedRepo(.contextConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        // RESULT pane shows (markerless): "header line\nmain mid\nfeature mid\nfooter line\n"
        // User adds an extra context line BEFORE the conflict, between header and the conflict.
        // New buffer: "header line\nextra context\nmain mid\nfeature mid\nfooter line\n"
        model.applyEditedFullText("header line\nextra context\nmain mid\nfeature mid\nfooter line\n")
        let block = try #require(model.allConflictBlocks().first)
        // The "extra context" line MUST end up in the pre-conflict text region,
        // NOT in block.local.
        #expect(!block.local.contains("extra context"))
        #expect(block.local.contains("main mid"))
        #expect(block.remote.contains("feature mid"))
        let flat = model.flatTextForWriting()
        #expect(flat.contains("extra context"))
        #expect(flat.contains("main mid"))
        #expect(flat.contains("feature mid"))
    }

    @Test func applyEditedFullTextPreservesEditAcrossRegionBoundary() async throws {
        // Regression: deleting the newline between the last REMOTE row
        // and the following plain-text region used to leave the trailing
        // .text region rebuilt with a phantom "\n", so the saved merge
        // result diverged from the user's typed buffer.
        let repo = try await Self.conflictedRepo(.contextConflict)
        defer { try? FileManager.default.removeItem(at: repo) }

        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        // RESULT pane (markerless): "header line\nmain mid\nfeature mid\nfooter line\n"
        // User deletes the newline between "feature mid" and "footer line":
        // new buffer = "header line\nmain mid\nfeature midfooter line\n"
        let edited = "header line\nmain mid\nfeature midfooter line\n"
        model.applyEditedFullText(edited)
        // Round trip must match exactly — no phantom trailing "\n".
        #expect(model.flatTextForWriting() == edited)
    }

    @Test func applyEditedFullTextRoutesRemoteSideEditToRemote() async throws {
        let repo = try await Self.conflictedRepo(.singleConflict)
        defer { try? FileManager.default.removeItem(at: repo) }
        let model = MergeConflictTabModel(
            worktreePath: repo,
            relativePath: "a.txt",
            gitService: GitService()
        )
        await model.load()
        // Conflict: local "main line\n", remote "feature line\n".
        // RESULT pane (markerless, stacked) = "main line\nfeature line\n".
        // User adds a new line at the end of REMOTE side:
        // new buffer = "main line\nfeature line\nextra remote\n"
        model.applyEditedFullText("main line\nfeature line\nextra remote\n")
        let block = try #require(model.allConflictBlocks().first)
        // The "extra remote" line MUST land in REMOTE, not LOCAL.
        #expect(!block.local.contains("extra remote"))
        #expect(block.local.contains("main line"))
        #expect(block.remote.contains("feature line"))
        #expect(block.remote.contains("extra remote"))
    }

    @Test func setRowContentRoutesToRemoteWhenLocalHunkIsEmpty() async throws {
        // Regression test: when LOCAL is empty (e.g., addedByThem),
        // visual row 0 of the conflict belongs to REMOTE, not LOCAL.
        // setRowContent must route the edit accordingly.
        let model = MergeConflictTabModel(
            worktreePath: URL(fileURLWithPath: "/tmp/unused"),
            relativePath: "a.txt",
            gitService: GitService()
        )
        // Seed the model's regions manually with a single empty-local
        // conflict. resultText needs to match so reparse() agrees.
        let block = ConflictBlock(
            local: "",
            base: nil,
            remote: "added by them\n",
            localLabel: "HEAD",
            remoteLabel: "feature",
            lineRangeInMerged: 0 ... 2
        )
        model.resultText = "<<<<<<< HEAD\n=======\nadded by them\n>>>>>>> feature\n"
        model.reparse()
        #expect(model.conflictCount == 1)
        // Row 0 is REMOTE's first line (no LOCAL rows in this conflict).
        model.setRowContent(at: 0, to: "tweaked")
        let updated = try #require(model.allConflictBlocks().first)
        #expect(updated.local == "") // LOCAL untouched
        #expect(updated.remote.contains("tweaked"))
        _ = block // silence unused
    }
}

private actor CallCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}
