import Foundation
import Observation
import os

/// Runtime view-model for a merge-conflict tab. Loads the three sides
/// via `GitService.conflictedFile`, parses the on-disk merged buffer
/// into regions, and exposes navigation / accept-side / resolve methods.
@Observable
@MainActor
final class MergeConflictTabModel {
    private(set) var conflictedFile: ConflictedFile?
    private(set) var regions: [ConflictRegion] = []
    /// 0-based index into the conflict subset of `regions`. nil when no
    /// unresolved conflicts remain.
    private(set) var currentConflictIndex: Int?
    /// Mutable text of the on-disk merged buffer. Drives the RESULT column.
    /// Updated by accept-side actions and by direct user edits.
    var resultText: String = ""
    /// Set when `load()` fails. Cleared on successful (re)load.
    private(set) var loadError: String?
    /// `true` when the most recent load failed specifically because the
    /// file is no longer in a conflicted state (resolved or staged from
    /// elsewhere while this tab stayed open). Drives the empty-state
    /// pane rendering — distinct from a generic load failure.
    private(set) var notInConflictedState: Bool = false
    /// Advisory local-model explanations keyed by `conflictKey(for:)`, so an
    /// explanation follows its hunk when earlier conflicts are resolved and
    /// disappears as soon as the hunk's content changes. Cleared on `load()`.
    private(set) var explanations: [String: MergeConflictExplanation] = [:]
    /// Key of the hunk whose explanation is being generated, if any.
    private(set) var explainingKey: String?
    /// Hunks whose explanation came back empty or invalid. Explanations run
    /// automatically when a hunk becomes current; this keeps a failing hunk
    /// from being retried on every visit until the user asks again.
    private(set) var failedExplanationKeys: Set<String> = []
    /// Conflict count at the moment `load()` last succeeded. Used by the
    /// minimap to show progress (resolved vs total). Cleared (set to 0)
    /// on `load()` failure.
    private(set) var initialConflictCount: Int = 0

    /// Increments at the *start* of every `load()` attempt. Used by
    /// stale-async guards (binary image cache, `requestAgentResolveFile`)
    /// to detect that a load has begun mid-await and drop their results.
    /// Bumping at start (rather than completion) means an in-flight request
    /// is invalidated as soon as a new load kicks off — even if it never
    /// finishes (e.g. file no longer conflicted).
    private(set) var loadGeneration: Int = 0

    @ObservationIgnored
    private var explanationTask: Task<MergeConflictExplanation?, Never>?

    /// Set while a `MergeAgent` request is in flight. Drives toolbar disabled-state.
    private(set) var agentBusy: Bool = false

    /// Agent's proposed full-file resolution, awaiting user Apply/Cancel.
    /// Nil when no proposal is pending. Cleared by `applyAgentProposal` /
    /// `discardAgentProposal`.
    private(set) var agentProposal: String?
    /// Why the last proposal from the source failed; nil once another starts or the file reloads.
    private(set) var agentError: String?

    /// Per-tab session preference for word-level diff inside conflict
    /// hunks. Drives the highlight inside `MergeResultPane`. Not
    /// persisted — same lifetime semantics as `showBase`.
    var wordDiffMode: MergeWordDiff.Mode = .words

    /// What undo and redo restore. `regions` is kept beside the text so a restore needs no
    /// reparse, and the cursor so undoing a per-block accept lands on the reopened conflict.
    private struct EditSnapshot {
        let resultText: String
        let regions: [ConflictRegion]
        let currentConflictIndex: Int?
        var resultSelection: NSRange?
    }

    /// The one history for accepts, typing and agent proposals, in the order they happened.
    /// The result pane's text view keeps none: an accept replaces its text, which would leave
    /// its own offsets pointing at the wrong characters.
    private var undoStack: [EditSnapshot] = []
    private var redoStack: [EditSnapshot] = []
    /// When the last typing edit landed, while another may still join its undo step.
    @ObservationIgnored private var lastTypingAt: Date?
    @ObservationIgnored private let now: () -> Date
    private static let undoLimit = 100
    /// Typing with pauses shorter than this undoes as one step.
    private static let typingGroupWindow: TimeInterval = 1

    /// Counts edits made by an action rather than by typing, so the view can give the result
    /// pane the keyboard after one and ⌘Z reaches this history.
    private(set) var actionEditCount = 0

    /// The result pane's selection as it last reported it.
    @ObservationIgnored private var resultSelection: NSRange?
    /// The selection an undo or redo put back, for the result pane to apply. Each one counts up
    /// `selectionRestoreCount`, so the pane applies it once and leaves later selections alone.
    private(set) var restoredSelection: NSRange?
    private(set) var selectionRestoreCount = 0

    func noteResultSelection(_ selection: NSRange) {
        resultSelection = selection
    }

    var canUndo: Bool { !undoStack.isEmpty && agentProposal == nil }
    var canRedo: Bool { !redoStack.isEmpty && agentProposal == nil }

    let worktreePath: URL
    let relativePath: String
    private let source: MergeConflictSource
    private let agentBinaryUnavailable: (AgentExecutionTarget) async -> Void
    private let logger = Logger(subsystem: "io.nlopez.alas", category: "merge-conflict-tab")

    convenience init(
        worktreePath: URL,
        relativePath: String,
        gitService: GitService,
        agentBinaryUnavailable: @escaping (AgentExecutionTarget) async -> Void = { _ in },
        now: @escaping () -> Date = Date.init
    ) {
        self.init(
            worktreePath: worktreePath, relativePath: relativePath,
            source: .git(gitService, worktreePath: worktreePath, relativePath: relativePath),
            agentBinaryUnavailable: agentBinaryUnavailable, now: now
        )
    }

    init(
        worktreePath: URL,
        relativePath: String,
        source: MergeConflictSource,
        agentBinaryUnavailable: @escaping (AgentExecutionTarget) async -> Void = { _ in },
        now: @escaping () -> Date = Date.init
    ) {
        self.worktreePath = worktreePath
        self.relativePath = relativePath
        self.source = source
        self.agentBinaryUnavailable = agentBinaryUnavailable
        self.now = now
    }

    /// Number of unresolved conflict regions currently in `resultText`.
    var conflictCount: Int {
        regions.reduce(0) { $0 + (isConflict($1) ? 1 : 0) }
    }

    /// True when any conflict region carries a BASE side. Used by the
    /// toolbar to disable the Show BASE toggle for merges driven without
    /// `merge.conflictStyle=zdiff3`, where toggling would be a no-op.
    var hasBase: Bool {
        for region in regions {
            if case .conflict(let block) = region, block.base != nil {
                return true
            }
        }
        return false
    }

    /// Re-loads the conflicted file's three sides and re-parses the on-disk
    /// merged buffer. Safe to call repeatedly.
    ///
    /// `loadGeneration` is incremented on EVERY attempt (success or failure)
    /// so stale-async guards (`requestAgentResolveFile`, binary image cache)
    /// invalidate even when a reload fails — otherwise an in-flight agent
    /// resolve from before a failed reload could still write its proposal
    /// into the model after we've cleared everything.
    func load() async {
        loadGeneration += 1
        cancelExplanation()
        clearEditHistory()
        do {
            let file = try await source.load()
            self.conflictedFile = file
            self.resultText = file.merged
            self.regions = ConflictMarkerParser.parse(file.merged)
            self.currentConflictIndex = firstConflictIndex()
            self.initialConflictCount = self.conflictCount
            self.explanations = [:]
            self.failedExplanationKeys = []
            self.agentProposal = nil
            self.agentError = nil
            self.agentBusy = false
            self.loadError = nil
            self.notInConflictedState = false
        } catch {
            self.conflictedFile = nil
            self.regions = []
            self.resultText = ""
            self.currentConflictIndex = nil
            self.initialConflictCount = 0
            self.explanations = [:]
            self.failedExplanationKeys = []
            self.agentProposal = nil
            self.agentError = nil
            self.agentBusy = false
            self.loadError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            if case ConflictedFileError.notConflicted = error {
                self.notInConflictedState = true
            } else {
                self.notInConflictedState = false
            }
            logger.error("merge-conflict load failed: \(self.loadError ?? "", privacy: .public)")
        }
    }

    /// Re-parses `resultText` and updates `regions` + `currentConflictIndex`.
    /// Call after any mutation of `resultText` (typed by user or via accept actions).
    func reparse() {
        regions = ConflictMarkerParser.parse(resultText)
        cancelExplanationIfItsConflictIsGone()
        let total = conflictCount
        guard total > 0 else {
            currentConflictIndex = nil
            return
        }
        if let idx = currentConflictIndex {
            // Clamp: if the resolved conflict was the last in the list (or beyond),
            // step the cursor back to the new last instead of snapping to 0.
            // Otherwise the ordinal still points to a valid conflict because
            // every later conflict shifts down by one when one is removed.
            currentConflictIndex = min(idx, total - 1)
        } else {
            currentConflictIndex = 0
        }
    }

    private func cancelExplanationIfItsConflictIsGone() {
        if let explainingKey, !regions.contains(where: { region in
            if case .conflict(let block) = region { return Self.conflictKey(for: block) == explainingKey }
            return false
        }) {
            cancelExplanation()
        }
    }

    // MARK: - Undo

    /// Undoes the latest step. A pending agent proposal blocks it, since applying one replaces
    /// the text the proposal is shown against.
    func undo() {
        guard canUndo, let snapshot = undoStack.popLast() else { return }
        redoStack.append(currentSnapshot)
        restore(snapshot)
    }

    func redo() {
        guard canRedo, let snapshot = redoStack.popLast() else { return }
        undoStack.append(currentSnapshot)
        restore(snapshot)
    }

    private var currentSnapshot: EditSnapshot {
        EditSnapshot(
            resultText: resultText,
            regions: regions,
            currentConflictIndex: currentConflictIndex,
            resultSelection: resultSelection
        )
    }

    private func restore(_ snapshot: EditSnapshot) {
        resultText = snapshot.resultText
        regions = snapshot.regions
        currentConflictIndex = snapshot.currentConflictIndex
        resultSelection = snapshot.resultSelection
        restoredSelection = snapshot.resultSelection
        selectionRestoreCount += 1
        lastTypingAt = nil
        cancelExplanationIfItsConflictIsGone()
    }

    private func clearEditHistory() {
        undoStack = []
        redoStack = []
        lastTypingAt = nil
        resultSelection = nil
        restoredSelection = nil
    }

    /// Runs `edit` and, when it changed the text, makes it an undo step. Typing soon after
    /// other typing joins that step.
    private func recordingUndo(typing: Bool = false, selectionBefore: NSRange? = nil, _ edit: () -> Void) {
        var before = currentSnapshot
        // By the time an edit arrives the pane has already moved its selection past it.
        if let selectionBefore { before.resultSelection = selectionBefore }
        edit()
        guard resultText != before.resultText else { return }
        redoStack = []
        let date = now()
        let joins = typing && lastTypingAt.map { date.timeIntervalSince($0) < Self.typingGroupWindow } == true
        if !joins {
            undoStack.append(before)
            if undoStack.count > Self.undoLimit { undoStack.removeFirst() }
        }
        lastTypingAt = typing ? date : nil
        if !typing { actionEditCount += 1 }
    }

    // MARK: - Helpers

    /// Marked `internal` (default) so Task 4's extension can call it.
    func isConflict(_ region: ConflictRegion) -> Bool {
        if case .conflict = region { return true }
        return false
    }

    /// Returns the 0-based index into `regions` of the Nth conflict, or nil.
    /// Marked `internal` (default) so Task 4's extension can call it.
    func conflictRegionIndex(forConflictOrdinal ordinal: Int) -> Int? {
        var seen = 0
        for (i, r) in regions.enumerated() {
            if isConflict(r) {
                if seen == ordinal { return i }
                seen += 1
            }
        }
        return nil
    }

    /// Returns the ordinal (0-based) of the first unresolved conflict, or nil.
    /// Marked `internal` (default) so callers in the same target can use it.
    func firstConflictIndex() -> Int? {
        regions.contains(where: isConflict) ? 0 : nil
    }

    private func ordinal(of block: ConflictBlock) -> Int? {
        var seen = 0
        for region in regions {
            if case .conflict(let candidate) = region {
                if candidate == block { return seen }
                seen += 1
            }
        }
        return nil
    }

    // MARK: - Accept actions

    /// Replaces the current conflict's marker block with LOCAL content.
    func acceptLocal() {
        guard let ordinal = currentConflictIndex,
              let regionIdx = conflictRegionIndex(forConflictOrdinal: ordinal),
              case .conflict(let block) = regions[regionIdx]
        else { return }
        replaceCurrentConflictBlock(with: block.local)
    }

    /// Replaces the current conflict's marker block with REMOTE content.
    func acceptRemote() {
        guard let ordinal = currentConflictIndex,
              let regionIdx = conflictRegionIndex(forConflictOrdinal: ordinal),
              case .conflict(let block) = regions[regionIdx]
        else { return }
        replaceCurrentConflictBlock(with: block.remote)
    }

    /// Returns the parsed `ConflictBlock`s in document order. Used by
    /// the new editor's action gutters to wire per-block accepts.
    func allConflictBlocks() -> [ConflictBlock] {
        regions.compactMap { region in
            if case .conflict(let block) = region { return block }
            return nil
        }
    }

    /// Accepts LOCAL for a specific conflict block (by identity).
    /// Equivalent to placing the cursor on that block and calling
    /// `acceptLocal()` — implemented directly to skip the
    /// currentConflictIndex round-trip.
    func acceptLocal(for block: ConflictBlock) {
        guard let ordinal = ordinal(of: block) else { return }
        let saved = currentConflictIndex
        currentConflictIndex = ordinal
        acceptLocal()
        restoreCursor(saved: saved, after: ordinal)
    }

    /// Accepts REMOTE for a specific conflict block (by identity).
    func acceptRemote(for block: ConflictBlock) {
        guard let ordinal = ordinal(of: block) else { return }
        let saved = currentConflictIndex
        currentConflictIndex = ordinal
        acceptRemote()
        restoreCursor(saved: saved, after: ordinal)
    }

    /// Restores `currentConflictIndex` after a per-block accept took
    /// place at `acceptedOrdinal`. Compensates for the fact that
    /// resolving a conflict shifts the ordinal of every later conflict
    /// down by one.
    private func restoreCursor(saved: Int?, after acceptedOrdinal: Int) {
        guard let saved else { return }
        if saved < acceptedOrdinal {
            currentConflictIndex = saved
        } else if saved > acceptedOrdinal {
            currentConflictIndex = saved - 1
        }
        // If saved == acceptedOrdinal, leave reparse()'s post-state alone.
    }

    /// Pushes an edit on visual row `row` to the underlying region.
    /// Maps row -> (region index, sub-position) via the same layout
    /// algorithm the view uses, then rewrites that region's stored
    /// content. No-op for rows that are out of bounds or padding.
    /// Triggers `rebuildResultText()` so `resultText` stays in sync
    /// with the rewritten `regions`.
    func setRowContent(at row: Int, to content: String) {
        let layout = MergeRegionVisualLayout.compute(regions: regions)
        guard row < layout.result.count else { return }
        var cursor = 0
        for (regionIndex, region) in regions.enumerated() {
            switch region {
            case .text(let text):
                let lineCount = Self.lineCount(of: text)
                if row < cursor + lineCount {
                    var lines = text.components(separatedBy: "\n")
                    let inside = row - cursor
                    if inside < lines.count {
                        lines[inside] = content
                    }
                    regions[regionIndex] = .text(lines.joined(separator: "\n"))
                    rebuildResultText()
                    return
                }
                cursor += lineCount
            case .conflict(let block):
                let localLineCount = Self.lineCount(of: block.local)
                let remoteLineCount = Self.lineCount(of: block.remote)
                if row < cursor + localLineCount {
                    var lines = block.local.components(separatedBy: "\n")
                    let inside = row - cursor
                    if inside < lines.count { lines[inside] = content }
                    let updated = ConflictBlock(
                        local: lines.joined(separator: "\n"),
                        base: block.base,
                        remote: block.remote,
                        localLabel: block.localLabel,
                        remoteLabel: block.remoteLabel,
                        lineRangeInMerged: block.lineRangeInMerged
                    )
                    regions[regionIndex] = .conflict(updated)
                    rebuildResultText()
                    return
                }
                if row < cursor + localLineCount + remoteLineCount {
                    var lines = block.remote.components(separatedBy: "\n")
                    let inside = row - cursor - localLineCount
                    if inside < lines.count { lines[inside] = content }
                    let updated = ConflictBlock(
                        local: block.local,
                        base: block.base,
                        remote: lines.joined(separator: "\n"),
                        localLabel: block.localLabel,
                        remoteLabel: block.remoteLabel,
                        lineRangeInMerged: block.lineRangeInMerged
                    )
                    regions[regionIndex] = .conflict(updated)
                    rebuildResultText()
                    return
                }
                cursor += localLineCount + remoteLineCount
            }
        }
    }

    /// Reconciles user edits in the RESULT pane back to the model's
    /// regions. Two strategies:
    ///
    /// 1. **Single-region edit (fast path):** find the longest common
    ///    prefix/suffix between the old buffer (rendered markerless,
    ///    same view the user sees) and the new buffer. The changed
    ///    range, when it falls entirely within a single region, is
    ///    attributed to that region — so typing a context line ABOVE
    ///    a conflict stays in the text region, doesn't leak into the
    ///    conflict's LOCAL hunk.
    ///
    /// 2. **Cross-region or ambiguous edit (slow path):** fall back to
    ///    the cursor-walking reconcile that distributes lines to
    ///    regions in order, with conflicts capped at their original
    ///    total. Last meaningful region absorbs extras.
    ///
    /// After mutation, `resultText` is rebuilt in MARKER form via
    /// `serializeRegionsWithMarkers` and `reparse()` is called so each
    /// block's `lineRangeInMerged` reflects the new line counts.
    func applyEditedFullText(_ newText: String, showBase: Bool = false, selectionBefore: NSRange? = nil) {
        recordingUndo(typing: true, selectionBefore: selectionBefore) { reconcileEditedFullText(newText, showBase: showBase) }
    }

    private func reconcileEditedFullText(_ newText: String, showBase: Bool) {
        let oldBuffer = renderMarkerlessBuffer(showBase: showBase)
        // Try the single-region fast path first.
        if applyEditedFullTextSingleRegion(newText: newText, oldBuffer: oldBuffer, showBase: showBase) {
            rebuildResultText()
            reparse()
            return
        }
        // Fall back to cursor-walking reconcile.
        applyEditedFullTextCursorWalk(newText, showBase: showBase)
        rebuildResultText()
        reparse()
    }

    /// Renders the same markerless stacked-hunk buffer the user sees
    /// in the RESULT pane. Used to compute prefix/suffix against the
    /// edited buffer.
    private func renderMarkerlessBuffer(showBase: Bool) -> String {
        var out = ""
        for region in regions {
            switch region {
            case .text(let t):
                out.append(t)
            case .conflict(let block):
                if !block.local.isEmpty {
                    out.append(block.local)
                    if !block.local.hasSuffix("\n") { out.append("\n") }
                }
                if showBase, let base = block.base, !base.isEmpty {
                    out.append(base)
                    if !base.hasSuffix("\n") { out.append("\n") }
                }
                if !block.remote.isEmpty {
                    out.append(block.remote)
                    if !block.remote.hasSuffix("\n") { out.append("\n") }
                }
            }
        }
        return out
    }

    /// Fast path: detects a single contiguous change between
    /// `oldBuffer` and `newText`, attributes it to one region, and
    /// returns `true` if it could handle the edit. Returns `false`
    /// when the change spans multiple regions (caller falls back).
    private func applyEditedFullTextSingleRegion(
        newText: String,
        oldBuffer: String,
        showBase: Bool
    ) -> Bool {
        let oldUTF16 = Array(oldBuffer.utf16)
        let newUTF16 = Array(newText.utf16)
        // Longest common prefix.
        var pre = 0
        while pre < oldUTF16.count, pre < newUTF16.count, oldUTF16[pre] == newUTF16[pre] {
            pre += 1
        }
        // Longest common suffix (bounded so prefix and suffix don't overlap).
        var suf = 0
        let oldRemaining = oldUTF16.count - pre
        let newRemaining = newUTF16.count - pre
        while suf < oldRemaining, suf < newRemaining,
              oldUTF16[oldUTF16.count - 1 - suf] == newUTF16[newUTF16.count - 1 - suf] {
            suf += 1
        }
        let oldChangedStart = pre
        let oldChangedEnd = oldUTF16.count - suf
        // Map UTF-16 offsets to region indices in the old buffer.
        guard let regionIdx = regionContainingUTF16Range(
            start: oldChangedStart,
            end: oldChangedEnd,
            in: oldBuffer,
            showBase: showBase
        ) else {
            return false // change spans multiple regions
        }
        // Slice the new lines for this region: take everything from
        // the region's start in the old buffer up to (region end +
        // (newText.length - oldText.length)).
        let oldRegionStart = regionUTF16Start(at: regionIdx, in: oldBuffer, showBase: showBase)
        let oldRegionEnd = regionUTF16End(at: regionIdx, in: oldBuffer, showBase: showBase)
        let delta = newUTF16.count - oldUTF16.count
        let newRegionStart = oldRegionStart
        let newRegionEnd = oldRegionEnd + delta
        guard newRegionStart >= 0, newRegionEnd <= newUTF16.count, newRegionStart <= newRegionEnd else {
            return false
        }
        // Boundary-newline deletion: if the change extends to the very
        // end of a non-last region and the deleted bytes include a
        // newline, the user is merging this region with the following
        // one. Defer to slow path so the next region absorbs the
        // boundary correctly — the fast path would re-emit a phantom
        // separator newline (via serialize+reparse) and silently
        // restore the deleted content.
        if oldChangedEnd > oldChangedStart, oldChangedEnd == oldRegionEnd,
           regionIdx < regions.count - 1,
           regionRenderedUTF16Length(regions[regionIdx + 1], showBase: showBase) > 0,
           oldUTF16[oldChangedEnd - 1] == 0x0A {
            return false
        }
        let newRegionUTF16 = Array(newUTF16[newRegionStart ..< newRegionEnd])
        let newRegionString = String(decoding: newRegionUTF16, as: UTF16.self)
        // Pass both START and END of the change in within-region
        // UTF-16 coordinates. rewriteRegion uses END to decide which
        // conflict half the change touches (a DELETE that starts at
        // the LOCAL/REMOTE boundary but extends INTO REMOTE territory
        // is a REMOTE-side edit; an INSERT at the same start that
        // doesn't extend past the boundary is a LOCAL-side edit).
        let withinRegionStart = oldChangedStart - oldRegionStart
        let withinRegionEnd = oldChangedEnd - oldRegionStart
        rewriteRegion(
            at: regionIdx,
            fromMarkerlessContent: newRegionString,
            showBase: showBase,
            editStartInOldRegion: withinRegionStart,
            editEndInOldRegion: withinRegionEnd
        )
        return true
    }

    /// Returns the region index whose UTF-16 range in the markerless
    /// rendering of the old buffer fully contains `[start, end)`.
    /// Nil if the range spans multiple regions or is out of bounds.
    private func regionContainingUTF16Range(
        start: Int,
        end: Int,
        in buffer: String,
        showBase: Bool
    ) -> Int? {
        guard end >= start else { return nil }
        var cursor = 0
        for (i, region) in regions.enumerated() {
            let length = regionRenderedUTF16Length(region, showBase: showBase)
            let regionEnd = cursor + length
            // Zero-length insertion at the end of a `.conflict` region:
            // defer to the FOLLOWING region so the inserted content
            // lands in the next .text region rather than corrupting
            // the conflict hunk. BUT only when the following region
            // has non-zero rendered length — if it's the trailing
            // `.text("")` sentinel the parser emits (or absent), the
            // edit really IS the last thing in the buffer and should
            // attribute to the conflict (extras get routed to LOCAL
            // or REMOTE based on the within-region offset).
            let nextRegionHasContent: Bool = {
                let nextIdx = i + 1
                guard nextIdx < regions.count else { return false }
                return regionRenderedUTF16Length(regions[nextIdx], showBase: showBase) > 0
            }()
            let isZeroLengthAtSkippableBoundary: Bool
            if case .conflict = region, nextRegionHasContent {
                isZeroLengthAtSkippableBoundary = (start == end && start == regionEnd)
            } else {
                isZeroLengthAtSkippableBoundary = false
            }
            if start >= cursor, end <= regionEnd, !isZeroLengthAtSkippableBoundary {
                return i
            }
            if start < regionEnd, end > regionEnd {
                return nil // straddles a boundary
            }
            cursor = regionEnd
        }
        // Edge: change at the very end of the buffer (no following region).
        if start == cursor, end == cursor, !regions.isEmpty {
            return regions.count - 1
        }
        return nil
    }

    private func regionUTF16Start(at index: Int, in buffer: String, showBase: Bool) -> Int {
        var cursor = 0
        for i in 0 ..< index {
            cursor += regionRenderedUTF16Length(regions[i], showBase: showBase)
        }
        return cursor
    }

    private func regionUTF16End(at index: Int, in buffer: String, showBase: Bool) -> Int {
        regionUTF16Start(at: index, in: buffer, showBase: showBase)
            + regionRenderedUTF16Length(regions[index], showBase: showBase)
    }

    private func regionRenderedUTF16Length(_ region: ConflictRegion, showBase: Bool) -> Int {
        switch region {
        case .text(let t):
            return (t as NSString).length
        case .conflict(let block):
            var len = 0
            if !block.local.isEmpty {
                len += (block.local as NSString).length
                if !block.local.hasSuffix("\n") { len += 1 }
            }
            if showBase, let base = block.base, !base.isEmpty {
                len += (base as NSString).length
                if !base.hasSuffix("\n") { len += 1 }
            }
            if !block.remote.isEmpty {
                len += (block.remote as NSString).length
                if !block.remote.hasSuffix("\n") { len += 1 }
            }
            return len
        }
    }

    /// Rewrites region at `index` using the new markerless content for
    /// that region. For `.text` regions, the content becomes the new
    /// text. For `.conflict` regions, splits the new content back into
    /// LOCAL / (BASE) / REMOTE — uses `editOffsetInOldRegion` (if
    /// provided) to determine which side absorbs any added lines.
    /// Without a hint, extras default to LOCAL (matches the slow
    /// path's behavior).
    private func rewriteRegion(
        at index: Int,
        fromMarkerlessContent content: String,
        showBase: Bool,
        editStartInOldRegion: Int? = nil,
        editEndInOldRegion: Int? = nil
    ) {
        let lines = Self.splitPreservingTrailingEmpty(content)
        let trailingNewline = content.hasSuffix("\n")
        switch regions[index] {
        case .text:
            regions[index] = .text(content)
        case .conflict(let block):
            let localCount = Self.lineCount(of: block.local)
            let baseCount = (showBase && block.base != nil) ? Self.lineCount(of: block.base ?? "") : 0
            let remoteCount = Self.lineCount(of: block.remote)
            let totalOriginal = localCount + baseCount + remoteCount
            let extras = max(0, lines.count - totalOriginal)
            // Decide which side absorbs extras based on edit range.
            // The rendered region's UTF-16 layout is: LOCAL bytes ||
            // BASE bytes (if showBase) || REMOTE bytes.
            let localBytes = block.local.isEmpty ? 0
                : (block.local as NSString).length + (block.local.hasSuffix("\n") ? 0 : 1)
            let baseBytes: Int = {
                guard showBase, let b = block.base, !b.isEmpty else { return 0 }
                return (b as NSString).length + (b.hasSuffix("\n") ? 0 : 1)
            }()
            // Use END to decide which side the change TOUCHES:
            // - End extends past LOCAL+BASE → REMOTE (DELETE of REMOTE
            //   or edit inside REMOTE).
            // - End extends past LOCAL but stays in BASE → LOCAL
            //   (BASE is immutable — treat as LOCAL fallback).
            // - End stays at or before LOCAL → LOCAL.
            // This handles the boundary case where START is at end of
            // LOCAL: an INSERT (start==end) keeps end at LOCAL boundary
            // and stays LOCAL; a DELETE through REMOTE has end > LOCAL
            // and routes to REMOTE.
            enum ExtrasTarget { case local, remote }
            let extrasTarget: ExtrasTarget = {
                guard let end = editEndInOldRegion else { return .local }
                if end > localBytes + baseBytes { return .remote }
                return .local
            }()
            _ = editStartInOldRegion  // reserved for future use
            let localTake: Int
            let remoteTake: Int
            let baseTake = max(0, min(baseCount, lines.count - localCount - remoteCount))
            switch extrasTarget {
            case .local:
                localTake = min(localCount + extras, max(0, lines.count - baseCount - remoteCount))
                remoteTake = max(0, lines.count - localTake - baseTake)
            case .remote:
                let remoteWithExtras = remoteCount + extras
                remoteTake = max(0, min(remoteWithExtras, lines.count - localCount - baseCount))
                localTake = max(0, lines.count - remoteTake - baseTake)
            }
            let localSlice = Array(lines[0 ..< min(localTake, lines.count)])
            let baseSliceStart = min(localTake, lines.count)
            let baseSliceEnd = min(baseSliceStart + baseTake, lines.count)
            let baseSlice = Array(lines[baseSliceStart ..< baseSliceEnd])
            let remoteSliceStart = baseSliceEnd
            let remoteSliceEnd = min(remoteSliceStart + remoteTake, lines.count)
            let remoteSlice = Array(lines[remoteSliceStart ..< remoteSliceEnd])
            let localText = localSlice.isEmpty ? "" : localSlice.joined(separator: "\n")
                + (block.local.hasSuffix("\n") || localTake < localCount || trailingNewline ? "\n" : "")
            let remoteText = remoteSlice.isEmpty ? "" : remoteSlice.joined(separator: "\n")
                + (block.remote.hasSuffix("\n") || remoteTake < remoteCount || trailingNewline ? "\n" : "")
            // BASE is only persisted when showBase is on; otherwise the
            // user can't see/edit it and we keep the original. When
            // visible and possibly edited, rebuild from the slice so
            // BASE edits round-trip instead of being silently dropped.
            let newBase: String?
            if showBase {
                let originalBaseHadNewline = block.base?.hasSuffix("\n") ?? true
                let baseJoined = baseSlice.joined(separator: "\n")
                newBase = baseSlice.isEmpty ? "" : baseJoined
                    + (originalBaseHadNewline || baseTake < baseCount || trailingNewline ? "\n" : "")
            } else {
                newBase = block.base
            }
            regions[index] = .conflict(ConflictBlock(
                local: localText,
                base: newBase,
                remote: remoteText,
                localLabel: block.localLabel,
                remoteLabel: block.remoteLabel,
                lineRangeInMerged: block.lineRangeInMerged
            ))
        }
    }

    /// Slow-path reconcile: the previous cursor-walking algorithm,
    /// used when the prefix/suffix detection couldn't isolate the
    /// change to a single region. See the original applyEditedFullText
    /// for the full rationale.
    private func applyEditedFullTextCursorWalk(_ newText: String, showBase: Bool) {
        let newLines = Self.splitPreservingTrailingEmpty(newText)
        var cursor = 0
        // Treat trailing zero-linecount text regions (e.g. the empty string
        // the parser emits for a file whose last char is "\n") as padding:
        // the last MEANINGFUL region absorbs any extra lines the user typed.
        let lastMeaningfulIndex: Int = {
            var idx = regions.count - 1
            while idx > 0 {
                let r = regions[idx]
                if case .text(let t) = r, Self.lineCount(of: t) == 0 { idx -= 1 }
                else { break }
            }
            return idx
        }()
        for (regionIndex, region) in regions.enumerated() {
            let isLast = regionIndex == lastMeaningfulIndex
            switch region {
            case .text(let text):
                let originalCount = Self.lineCount(of: text)
                let take = isLast
                    ? max(0, newLines.count - cursor)
                    : min(originalCount, max(0, newLines.count - cursor))
                let safeCursor = min(cursor, newLines.count)
                let safeEnd = min(safeCursor + take, newLines.count)
                let slice = Array(newLines[safeCursor ..< safeEnd])
                let trailingNewline = text.hasSuffix("\n")
                    || take < originalCount
                    || (isLast && newText.hasSuffix("\n"))
                // Only emit a trailing newline when the slice has
                // content. An empty slice with trailingNewline=true
                // injects a phantom "\n" into the merged output,
                // breaking round-trip when a boundary newline is
                // deleted and earlier regions absorbed the consumed
                // lines (e.g. deleting the newline between a conflict
                // REMOTE row and the following .text region).
                let rebuilt = slice.isEmpty
                    ? ""
                    : slice.joined(separator: "\n") + (trailingNewline ? "\n" : "")
                regions[regionIndex] = .text(rebuilt)
                cursor += take
            case .conflict(let block):
                let localCount = Self.lineCount(of: block.local)
                let baseCount = (showBase && block.base != nil)
                    ? Self.lineCount(of: block.base ?? "") : 0
                let remoteCount = Self.lineCount(of: block.remote)
                let totalOriginal = localCount + baseCount + remoteCount
                // For non-last regions: take exactly the original total.
                // For the last region: take everything remaining.
                let totalTake = isLast
                    ? max(0, newLines.count - cursor)
                    : min(totalOriginal, max(0, newLines.count - cursor))
                // Distribute the take across LOCAL / BASE / REMOTE.
                // Any extras (totalTake > totalOriginal) go to LOCAL.
                let extras = max(0, totalTake - totalOriginal)
                let localTake = min(localCount + extras, totalTake)
                let baseTake = max(0, min(baseCount, totalTake - localTake))
                let remoteTake = max(0, totalTake - localTake - baseTake)
                let safeCursor = min(cursor, newLines.count)
                // LOCAL slice
                let localEnd = min(safeCursor + localTake, newLines.count)
                let localSlice = Array(newLines[safeCursor ..< localEnd])
                let localJoined = localSlice.joined(separator: "\n")
                let localText = localJoined.isEmpty ? "" : localJoined
                    + (block.local.hasSuffix("\n") || localTake < localCount ? "\n" : "")
                // BASE slice — persisted when showBase is on so user
                // edits inside the visible BASE rows aren't silently
                // dropped. Otherwise the original block.base passes
                // through unchanged.
                let baseEnd = min(localEnd + baseTake, newLines.count)
                let baseSlice = Array(newLines[localEnd ..< baseEnd])
                let newBase: String?
                if showBase {
                    let originalBaseHadNewline = block.base?.hasSuffix("\n") ?? true
                    let baseJoined = baseSlice.joined(separator: "\n")
                    newBase = baseSlice.isEmpty ? "" : baseJoined
                        + (originalBaseHadNewline || baseTake < baseCount ? "\n" : "")
                } else {
                    newBase = block.base
                }
                // REMOTE slice
                let remoteEnd = min(baseEnd + remoteTake, newLines.count)
                let remoteSlice = Array(newLines[baseEnd ..< remoteEnd])
                let remoteJoined = remoteSlice.joined(separator: "\n")
                let remoteText = remoteJoined.isEmpty ? "" : remoteJoined
                    + (block.remote.hasSuffix("\n") || remoteTake < remoteCount ? "\n" : "")
                regions[regionIndex] = .conflict(ConflictBlock(
                    local: localText,
                    base: newBase,
                    remote: remoteText,
                    localLabel: block.localLabel,
                    remoteLabel: block.remoteLabel,
                    lineRangeInMerged: block.lineRangeInMerged
                ))
                cursor += totalTake
            }
        }
    }

    /// Same semantics as `MergeRegionVisualLayout.splitPreservingTrailingEmpty`,
    /// duplicated here to avoid making the layout's helper public.
    private static func splitPreservingTrailingEmpty(_ s: String) -> [String] {
        guard !s.isEmpty else { return [] }
        var parts = s.components(separatedBy: "\n")
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    /// Re-emits `regions` back into marker form for in-memory storage
    /// in `resultText`. Used by `setRowContent` so user edits don't
    /// destroy the marker structure the accept methods rely on for
    /// line-range lookup. Distinct from `flatTextForWriting()`, which
    /// strips markers for the on-disk write at `markFileResolved`.
    private func serializeRegionsWithMarkers() -> String {
        var out = ""
        for region in regions {
            switch region {
            case .text(let t):
                out.append(t)
            case .conflict(let block):
                out.append("<<<<<<< \(block.localLabel)\n")
                out.append(block.local)
                if !block.local.isEmpty, !block.local.hasSuffix("\n") { out.append("\n") }
                if let base = block.base, !base.isEmpty {
                    out.append("||||||| ancestor\n")
                    out.append(base)
                    if !base.hasSuffix("\n") { out.append("\n") }
                }
                out.append("=======\n")
                out.append(block.remote)
                if !block.remote.isEmpty, !block.remote.hasSuffix("\n") { out.append("\n") }
                out.append(">>>>>>> \(block.remoteLabel)\n")
            }
        }
        return out
    }

    /// Re-derives `resultText` from the current `regions` preserving
    /// marker structure so subsequent `acceptLocal()` / `acceptRemote()`
    /// calls can still find conflict blocks via line-range parsing.
    /// `reparse()` must NOT be called here — it would clobber `regions`
    /// with a fresh parse and lose any mid-edit state.
    private func rebuildResultText() {
        resultText = serializeRegionsWithMarkers()
    }

    /// Derives the final on-disk file content from the current regions
    /// without conflict markers. Called by the new view layer to
    /// serialize edits back to disk on `markFileResolved`. Conflicts
    /// that haven't been explicitly resolved (still in stacked state)
    /// are serialized as LOCAL hunk followed by REMOTE hunk — same as
    /// today's "Use BOTH".
    func flatTextForWriting() -> String {
        var out = ""
        for region in regions {
            switch region {
            case .text(let t): out.append(t)
            case .conflict(let block):
                if !block.local.isEmpty {
                    out.append(block.local)
                    if !block.local.hasSuffix("\n") { out.append("\n") }
                }
                if !block.remote.isEmpty {
                    out.append(block.remote)
                    if !block.remote.hasSuffix("\n") { out.append("\n") }
                }
            }
        }
        return out
    }

    /// Replaces the current conflict's marker block with LOCAL followed by REMOTE.
    func acceptBoth() {
        guard let ordinal = currentConflictIndex,
              let regionIdx = conflictRegionIndex(forConflictOrdinal: ordinal),
              case .conflict(let block) = regions[regionIdx]
        else { return }
        replaceCurrentConflictBlock(with: block.local + block.remote)
    }

    /// Replaces the current conflict region in `resultText` with `replacement`
    /// (which should already include any trailing newlines required). Updates
    /// regions + currentConflictIndex.
    private func replaceCurrentConflictBlock(with replacement: String) {
        recordingUndo { spliceCurrentConflictBlock(with: replacement) }
    }

    private func spliceCurrentConflictBlock(with replacement: String) {
        guard let ordinal = currentConflictIndex,
              let regionIdx = conflictRegionIndex(forConflictOrdinal: ordinal),
              case .conflict(let block) = regions[regionIdx]
        else { return }

        // Find the substring range of the marker block in resultText.
        // We use the 0-indexed line range stored on the ConflictBlock:
        //   lineRangeInMerged covers the `<<<<<<<` line through `>>>>>>>` line inclusive.
        let lines = resultText.split(separator: "\n", omittingEmptySubsequences: false)
        let lower = block.lineRangeInMerged.lowerBound
        let upper = block.lineRangeInMerged.upperBound
        guard upper < lines.count else { return }

        // Rebuild resultText with the marker-block lines replaced by `replacement`.
        var head = lines[0..<lower].map(String.init).joined(separator: "\n")
        if !head.isEmpty { head += "\n" }
        let tail = lines[(upper + 1)..<lines.count].map(String.init).joined(separator: "\n")
        let trimmedReplacement = replacement.hasSuffix("\n") ? replacement : replacement + "\n"
        resultText = head + trimmedReplacement + tail

        reparse()
    }

    // MARK: - Navigation

    /// Jumps to the next unresolved conflict, clamping at the last one.
    func nextConflict() {
        let total = conflictCount
        guard total > 0 else {
            currentConflictIndex = nil
            return
        }
        let current = currentConflictIndex ?? -1
        currentConflictIndex = min(current + 1, total - 1)
    }

    /// Jumps to the previous unresolved conflict, clamping at the first one.
    func previousConflict() {
        let total = conflictCount
        guard total > 0 else {
            currentConflictIndex = nil
            return
        }
        let current = currentConflictIndex ?? total
        currentConflictIndex = max(current - 1, 0)
    }

    // MARK: - Resolve

    /// Writes `resultText` to disk and stages the file via `GitService.markResolved`.
    /// Throws if either step fails.
    ///
    /// The write step is skipped in two cases where `resultText` is
    /// intentionally empty and writing would corrupt the resolution:
    ///   - Binary conflicts: the editor does not show binary bytes. The
    ///     on-disk file is whatever the user chose via the right-pane
    ///     Use ours / Use theirs context menu.
    ///   - Missing files: delete-side conflicts (e.g., `bothDeleted` from
    ///     a rename/rename, or any path the user removed via Keep deleted)
    ///     have no working-tree entry. Writing would recreate the file as
    ///     a zero-byte addition and `git add` would stage it as an
    ///     addition, undoing the deletion.
    /// In both cases we simply stage whatever is currently in the index
    /// (or the missing-file state) via `git add`.
    func markFileResolved() async throws {
        try await source.resolve(conflictedFile?.isBinary == true ? nil : flatTextForWriting())
    }

    /// Mirrors `MergeRegionVisualLayout.splitPreservingTrailingEmpty`:
    /// 0 rows for an empty string, otherwise the number of physical
    /// lines (treating a trailing newline as terminator, not separator).
    private static func lineCount(of text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let parts = text.components(separatedBy: "\n")
        return text.hasSuffix("\n") ? parts.count - 1 : parts.count
    }

    /// Deterministic identity for a hunk's content. Explanations and strip
    /// dismissals follow the hunk when earlier conflicts are resolved.
    static func conflictKey(for block: ConflictBlock) -> String {
        "\(block.local)\n<<<<<<<<\n\(block.base ?? "")\n========\n\(block.remote)"
    }

    /// The current unresolved conflict's hunk, if any.
    var currentConflictBlock: ConflictBlock? {
        guard let ordinal = currentConflictIndex,
              let index = conflictRegionIndex(forConflictOrdinal: ordinal),
              case .conflict(let block) = regions[index]
        else { return nil }
        return block
    }

    func explanation(for block: ConflictBlock) -> MergeConflictExplanation? {
        explanations[Self.conflictKey(for: block)]
    }

    // MARK: - Local explanation

    /// Explains the current hunk with the local model. Any reload, or an edit
    /// that removes the hunk, cancels the request and drops its result.
    /// A failed hunk is skipped until `retry` is set.
    func explainCurrentConflict(using explainer: MergeConflictExplainer, retry: Bool = false) async {
        guard let ordinal = currentConflictIndex,
              let regionIdx = conflictRegionIndex(forConflictOrdinal: ordinal),
              case .conflict(let block) = regions[regionIdx]
        else { return }
        let key = Self.conflictKey(for: block)
        if retry { failedExplanationKeys.remove(key) }
        guard explanations[key] == nil, explainingKey != key, !failedExplanationKeys.contains(key) else { return }
        cancelExplanation()
        let input = MergeConflictExplanationInput(
            path: relativePath,
            conflictNumber: ordinal + 1,
            conflictCount: conflictCount,
            block: block
        )
        let task = Task { await explainer.explain(input) }
        explanationTask = task
        explainingKey = key
        let explanation = await task.value
        guard explanationTask == task else { return }
        explanationTask = nil
        explainingKey = nil
        if let explanation {
            explanations[key] = explanation
        } else {
            failedExplanationKeys.insert(key)
        }
    }

    func cancelExplanation() {
        explanationTask?.cancel()
        explanationTask = nil
        explainingKey = nil
    }

    // MARK: - Agent assist

    /// Asks the agent to propose a full-file resolution. On success, stashes
    /// the proposal in `agentProposal` for the view to render as a diff
    /// overlay. Errors leave `agentProposal` nil.
    ///
    /// If `load()` runs while this request is in flight (e.g. tab re-focused
    /// for a fresh conflict on the same path), the late response is dropped:
    /// applying it would clobber the freshly loaded buffer with stale content.
    /// We detect that via the `loadGeneration` token captured at request start.
    func requestAgentResolveFile(
        using agent: AgentDefinition,
        template: String,
        language: String?
    ) async {
        await requestAgentResolveFile(
            using: agent,
            template: template,
            language: language,
            target: .local
        )
    }

    func requestAgentResolveFile(
        using agent: AgentDefinition,
        template: String,
        language: String?,
        target: AgentExecutionTarget
    ) async {
        guard let file = conflictedFile else { return }
        await requestAgentProposal { [relativePath, resultText, worktreePath] in
            try await MergeAgent.resolveFile(
                agent: agent,
                template: template,
                filePath: relativePath,
                local: file.local ?? "",
                base: file.base,
                remote: file.remote ?? "",
                mergedWithMarkers: resultText,
                language: language,
                target: target,
                workingDirectory: worktreePath.path
            )
        } failed: { [agentBinaryUnavailable] error in
            if case .binaryNotFound = error as? AgentRunError, case .ssh = target {
                await agentBinaryUnavailable(target)
            }
        }
    }

    /// Whether the source proposes resolutions itself: a peer worktree's host.
    var sourceProposes: Bool { source.propose != nil }

    /// Asks the source for a whole-file proposal of the result so far, as
    /// `requestAgentResolveFile` asks a local agent. A failure is kept in
    /// `agentError` for the view to show.
    func requestSourceProposal() async {
        guard conflictedFile != nil, let propose = source.propose else { return }
        await requestAgentProposal { [resultText] in try await propose(resultText) } failed: { error in
            self.agentError = error.localizedDescription
        }
    }

    /// Runs `propose` and stashes its result in `agentProposal`. A `load()`
    /// while it runs drops the late answer: applying it would clobber the
    /// freshly loaded buffer with stale content.
    private func requestAgentProposal(
        _ propose: @MainActor () async throws -> String,
        failed: @MainActor (Error) async -> Void
    ) async {
        let startGeneration = loadGeneration
        agentBusy = true
        agentError = nil
        defer {
            if loadGeneration == startGeneration {
                agentBusy = false
            }
        }
        do {
            let proposal = try await propose()
            guard loadGeneration == startGeneration else { return }
            agentProposal = proposal
        } catch {
            guard loadGeneration == startGeneration else { return }
            agentProposal = nil
            logger.error("resolveFile failed: \(error.localizedDescription, privacy: .public)")
            await failed(error)
        }
    }

    /// Replaces `resultText` with the pending `agentProposal` and clears it.
    /// No-op when there's no proposal.
    func applyAgentProposal() {
        guard let proposal = agentProposal else { return }
        agentProposal = nil
        recordingUndo {
            resultText = proposal
            reparse()
        }
    }

    /// Discards the pending agent proposal without changing `resultText`.
    func discardAgentProposal() {
        agentProposal = nil
    }

    /// Test-only setter so unit tests can stage a proposal without invoking
    /// a real agent. Marked `internal` (default) and named to make its
    /// test-only intent obvious.
    func setAgentProposalForTesting(_ proposal: String) {
        agentProposal = proposal
    }
}

/// Where the merge editor reads a conflicted file and writes its result: this
/// Mac's git, or a peer worktree's host.
struct MergeConflictSource {
    let load: @MainActor () async throws -> ConflictedFile
    /// Writes `text` and stages the file; nil stages what is there.
    let resolve: @MainActor (_ text: String?) async throws -> Void
    /// A whole-file resolution proposed from `merged`, the result so far;
    /// nil when the editor runs the agent itself.
    var propose: (@MainActor (_ merged: String) async throws -> String)?

    /// The worktree on this Mac. A missing file (a deleted side) is not
    /// written: that would stage it back as an addition.
    static func git(_ gitService: GitService, worktreePath: URL, relativePath: String) -> Self {
        Self(
            load: { try await gitService.conflictedFile(worktreePath: worktreePath, relativePath: relativePath) },
            resolve: { text in
                let absolute = worktreePath.appendingPathComponent(relativePath)
                if let text, FileManager.default.fileExists(atPath: absolute.path) {
                    try text.write(to: absolute, atomically: true, encoding: .utf8)
                }
                try await gitService.markResolved(worktreePath: worktreePath, relativePath: relativePath)
            }
        )
    }
}
