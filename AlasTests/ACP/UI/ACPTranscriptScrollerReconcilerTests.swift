import AppKit
import SwiftUI
import Testing
@testable import Alas

@Suite("ACPTranscriptScrollerReconciler diff")
struct ACPTranscriptScrollerReconcilerDiffTests {
    typealias Diff = ACPTranscriptScrollerReconciler.Diff

    @Test("identical id lists are unchanged")
    func unchanged() {
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: ["a", "b"], newIds: ["a", "b"]) == .unchanged)
    }

    @Test("new ids before the old head are an insert at index 0")
    func prepend() {
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: ["c", "d"], newIds: ["a", "b", "c", "d"])
            == .inserted(index: 0, count: 2)
        )
    }

    @Test("new ids after the old tail are an insert at the old list's end")
    func append() {
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: ["a", "b"], newIds: ["a", "b", "c"])
            == .inserted(index: 2, count: 1)
        )
    }

    @Test("ids removed from the middle are a removal, not a reset")
    func midListRemoval() {
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: ["a", "b", "c", "d"], newIds: ["a", "d"])
            == .removed(index: 1, count: 2)
        )
    }

    @Test("ids inserted in the middle are an insertion, not a reset")
    func midListInsertion() {
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: ["a", "b", "d", "e"], newIds: ["a", "b", "c", "d", "e"])
            == .inserted(index: 2, count: 1)
        )
    }

    @Test("changes at both ends simultaneously are a reset")
    func bothEndsChangingIsAReset() {
        // The generalized diff only classifies a SINGLE insertion or
        // removal point (found by trimming one common prefix and one
        // common suffix). Ids changing at both ends in the same update
        // don't reduce to either shape, so this is deliberately a reset —
        // simpler and rarer than the single-direction cases the fixed
        // synthetic rows (head pagination spinner, composer spacer) made
        // common once they stopped defeating incremental classification.
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: ["b"], newIds: ["a", "b", "c"])
            == .reset
        )
    }

    @Test("anything else is a reset")
    func reset() {
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: ["a", "b"], newIds: ["a", "c"]) == .reset)
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: ["a"], newIds: ["z"]) == .reset)
    }

    @Test("empty transitions")
    func empties() {
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: [], newIds: ["a"]) == .inserted(index: 0, count: 1))
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: [], newIds: []) == .unchanged)
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: ["a"], newIds: []) == .removed(index: 0, count: 1))
    }

    // MARK: fixed rows at both ends (the bug this generalization fixes)

    /// Mirrors `ACPTranscriptScroller.rowSpecs`'s actual shape: a fixed
    /// `__top_pagination__` row at index 0 and a fixed `__composer_spacer__`
    /// row at the tail, both unaffected by the mutation in between. Before
    /// the common-prefix/suffix generalization, having a fixed row at BOTH
    /// ends defeated the old "old ids are a contiguous run in new ids"
    /// check for every head-step and every append, forcing a `.reset` (full
    /// rebuild, no offset compensation) on what should have been a cheap
    /// incremental update — the bug CRITICAL #1 in the task-10 review fixed.
    @Test("a fixed row at both ends does not defeat head-step insertion")
    func headStepWithFixedRowsAtBothEnds() {
        let old = ["__top_pagination__", "m30", "m31", "m32", "__composer_spacer__"]
        let new = ["__top_pagination__", "m10", "m20", "m30", "m31", "m32", "__composer_spacer__"]
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: old, newIds: new) == .inserted(index: 1, count: 2))
    }

    @Test("a fixed trailing synthetic row does not defeat append insertion")
    func appendWithFixedTrailingSyntheticRow() {
        let old = ["m1", "m2", "__composer_spacer__"]
        let new = ["m1", "m2", "m3", "__composer_spacer__"]
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: old, newIds: new) == .inserted(index: 2, count: 1))
    }

    @Test("the streaming caret disappearing at the end of a turn is a removal, not a reset")
    func streamingCaretRemoval() {
        let old = ["m1", "m2", "__streaming_caret__", "__composer_spacer__"]
        let new = ["m1", "m2", "__composer_spacer__"]
        #expect(ACPTranscriptScrollerReconciler.diff(oldIds: old, newIds: new) == .removed(index: 2, count: 1))
    }
}

@MainActor
private final class GrowingRowModel: ObservableObject {
    @Published var height: CGFloat = 100
}

private struct GrowingRow: View {
    @ObservedObject var model: GrowingRowModel
    var body: some View { Color.clear.frame(height: model.height) }
}

/// Counts how many times each row's SwiftUI content was actually built, so a
/// test can prove a code path did NOT construct (and therefore did not
/// measure) a hosting view for a row it already knew the height of.
@MainActor
private final class RowBuildCounter {
    private(set) var counts: [String: Int] = [:]
    func record(_ id: String) { counts[id, default: 0] += 1 }
    func count(_ id: String) -> Int { counts[id] ?? 0 }
}

@MainActor
@Suite("ACPTranscriptScrollerReconciler apply")
struct ACPTranscriptScrollerReconcilerApplyTests {
    private final class ElasticClipView: NSClipView {
        override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect { proposedBounds }
    }

    private struct CountingToken: Equatable {
        var revision = 0
        let recordComparison: () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.recordComparison()
            return lhs.revision == rhs.revision
        }
    }

    @Test("scrolling within the mounted band does not revisit row content", arguments: [800, 2160])
    func unchangedScrollBandSkipsRowWork(viewportHeight: Int) {
        let (reconciler, scroller, _) = makeStack()
        scroller.frame.size.height = CGFloat(viewportHeight)
        scroller.layoutSubtreeIfNeeded()
        var comparisons = 0
        let specs = (0..<100).map { index in
            ACPTranscriptRowSpec(
                id: "r\(index)",
                equalityToken: ACPRowEqualityToken(CountingToken { comparisons += 1 }),
                build: { AnyView(Color.clear.frame(height: 100)) }
            )
        }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(2000)
        reconciler.layoutMountedRowsForScroll()
        comparisons = 0

        for offset in 1...20 {
            scroller.setScrollY(2000 + CGFloat(offset))
            reconciler.layoutMountedRowsForScroll()
        }

        #expect(comparisons == 0)
    }

    @Test("elastic rebound preserves mounted rows without revisiting content", arguments: [false, true])
    func elasticReboundSkipsRowWork(atBottom: Bool) {
        let (reconciler, scroller, _) = makeStack()
        // Allow the out-of-bounds positions AppKit uses during elastic scrolling.
        scroller.contentView = ElasticClipView(frame: scroller.contentView.frame)
        scroller.documentView = scroller.flippedDocumentView
        let builds = RowBuildCounter()
        var comparisons = 0
        let specs = (0..<100).map { index in
            ACPTranscriptRowSpec(
                id: "r\(index)",
                equalityToken: ACPRowEqualityToken(CountingToken { comparisons += 1 }),
                build: {
                    builds.record("r\(index)")
                    return AnyView(Color.clear.frame(height: 100))
                }
            )
        }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        let edge = atBottom ? scroller.contentHeight - scroller.viewportHeight : 0
        scroller.setScrollY(edge)
        reconciler.layoutMountedRowsForScroll()
        let mounted = reconciler.mountedRowIdsForTesting
        let initialBuilds = builds.counts
        comparisons = 0

        for overshoot in [40, 100, 180, 100, 40, 0] {
            let y = edge + CGFloat(atBottom ? overshoot : -overshoot)
            scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            reconciler.noteUserScroll()
            reconciler.layoutMountedRowsForScroll()
            #expect(scroller.scrollY == y, "row layout must leave the native bounce alone")
            #expect(reconciler.mountedRowIdsForTesting == mounted)
        }

        #expect(builds.counts == initialBuilds)
        #expect(comparisons == 0)
    }

    @Test("scroll band changes mount new rows and preserve an offscreen form")
    func scrollBandChangeUpdatesMountedRows() throws {
        let (reconciler, scroller, _, pool) = makeStackWithPool()
        let specs = (0..<100).map { spec("r\($0)", keepsMountedOffscreen: $0 == 0) }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        let form = try #require(pool.mountedView(id: "r0"))
        #expect(pool.mountedView(id: "r50") == nil)

        scroller.setScrollY(5900)
        reconciler.layoutMountedRowsForScroll()

        #expect(pool.mountedView(id: "r50")?.superview === scroller.flippedDocumentView)
        #expect(pool.mountedView(id: "r1") == nil)
        #expect(pool.mountedView(id: "r0") === form)

        scroller.setScrollY(0)
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.mountedView(id: "r1")?.superview === scroller.flippedDocumentView)
        #expect(pool.mountedView(id: "r50") == nil)
    }

    @Test("content and intrinsic height changes still reposition rows within the same scroll band")
    func contentChangesBypassScrollFastPath() throws {
        let (reconciler, scroller, _, pool) = makeStackWithPool()
        reconciler.apply(specs: [spec("a"), spec("b")], contentWidth: 600, followsTail: false)
        reconciler.layoutMountedRowsForScroll()

        reconciler.apply(
            specs: [spec("a", token: 1, height: 200), spec("b")],
            contentWidth: 600, followsTail: false
        )
        #expect(pool.mountedView(id: "b")?.frame.minY == 242)

        let first = try #require(pool.mountedHostingView(id: "a"))
        first.updateRootView(AnyView(Color.clear.frame(height: 300)))
        reconciler.remeasureRow(id: "a")
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.mountedView(id: "b")?.frame.minY == 342)
        #expect(scroller.contentHeight == 442)
    }

    @Test("scroll-time remeasurement fills the expanded band before caching it")
    func scrollRemeasureConvergesBeforeCaching() {
        let (reconciler, scroller, tiling) = makeStack()
        var comparisons = 0
        func rows(shrunk: Bool) -> [ACPTranscriptRowSpec] {
            (0..<60).map { index in
                ACPTranscriptRowSpec(
                    id: "r\(index)",
                    equalityToken: ACPRowEqualityToken(CountingToken(
                        revision: shrunk && index == 20 ? 1 : 0,
                        recordComparison: { comparisons += 1 }
                    )),
                    build: { AnyView(Color.clear.frame(height: !shrunk && index == 20 ? 1000 : 100)) }
                )
            }
        }
        reconciler.apply(specs: rows(shrunk: false), contentWidth: 600, followsTail: false)
        reconciler.apply(specs: rows(shrunk: true), contentWidth: 600, followsTail: false)
        #expect(tiling.row(withId: "r20")?.height == 1000)

        scroller.setScrollY(1000)
        reconciler.layoutMountedRowsForScroll()

        #expect(tiling.row(withId: "r20")?.height == 100)
        #expect(reconciler.mountedRowIdsForTesting == Set((0...21).map { "r\($0)" }))
        comparisons = 0
        scroller.setScrollY(1001)
        reconciler.layoutMountedRowsForScroll()
        #expect(comparisons == 0)
    }

    private func makeStack() -> (ACPTranscriptScrollerReconciler, ACPTranscriptScrollerView, ACPTranscriptTilingController) {
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let tiling = ACPTranscriptTilingController()
        let pool = ACPTranscriptRowHostingPool()
        let reconciler = ACPTranscriptScrollerReconciler(tiling: tiling, pool: pool, scroller: scroller)
        return (reconciler, scroller, tiling)
    }

    @Test("scrolling a row away and back reattaches its view instead of rebuilding it")
    func scrollBackReattachesView() {
        let counter = RowBuildCounter()
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<100).map { countingSpec("r\($0)", counter: counter) }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        reconciler.layoutMountedRows()
        let original = pool.mountedView(id: "r0")
        let frameBefore = tiling.row(withId: "r0").map { ($0.minY, $0.height) }
        #expect(original != nil)

        scroller.setScrollY(6_000)                 // r0 leaves the band
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.mountedView(id: "r0") == nil)
        scroller.setScrollY(0)                     // and comes back
        reconciler.layoutMountedRowsForScroll()

        #expect(pool.mountedView(id: "r0") === original)
        #expect(counter.count("r0") == 1)
        let frameAfter = tiling.row(withId: "r0").map { ($0.minY, $0.height) }
        #expect(frameAfter?.0 == frameBefore?.0)
        #expect(frameAfter?.1 == frameBefore?.1)
    }

    @Test("a revived row whose content grew while parked is re-measured on remount")
    func revivedRowIsRemeasured() throws {
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let model = GrowingRowModel()
        var specs = (0..<100).map { spec("r\($0)") }
        specs[0] = ACPTranscriptRowSpec(
            id: "r0", equalityToken: ACPRowEqualityToken(0),
            build: { AnyView(GrowingRow(model: model)) }
        )
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        reconciler.layoutMountedRows()
        #expect(tiling.row(withId: "r0")?.height == 100)
        let parkedView = try #require(pool.mountedView(id: "r0"))

        scroller.setScrollY(6_000)
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.mountedView(id: "r0") == nil)
        model.height = 260                          // grows while parked, same token
        // SwiftUI applies the model change to the detached view on a later
        // run-loop turn; wait for it rather than sleeping.
        let deadline = Date().addingTimeInterval(5)
        while parkedView.intrinsicContentSize.height != 260, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        #expect(parkedView.intrinsicContentSize.height == 260)
        scroller.setScrollY(0)
        reconciler.layoutMountedRowsForScroll()

        #expect(tiling.row(withId: "r0")?.height == 260)
        #expect(scroller.contentHeight == tiling.documentHeight)
    }

    @Test("a width-changed reset drops parked views so remounts build fresh")
    func widthResetPurgesParked() {
        let counter = RowBuildCounter()
        let (reconciler, scroller, _, pool) = makeStackWithPool()
        let specs = (0..<100).map { countingSpec("r\($0)", counter: counter) }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        reconciler.layoutMountedRows()
        scroller.setScrollY(6_000)
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.parkedIdsForTesting.contains("r0"))

        // A new width together with a changed id set (a middle row dropped) is a
        // reset at the new width; an append alone would only be coalesced.
        reconciler.apply(
            specs: specs.filter { $0.id != "r50" } + [countingSpec("r100", counter: counter)],
            contentWidth: 500, followsTail: false
        )

        // The reset measures every unmounted row through the pool. Without the
        // purge it would revive r0's parked view (count stays 1); with it,
        // r0 is built fresh.
        #expect(counter.count("r0") == 2)
    }

    @Test("rows removed from the specs are dropped from the parked cache")
    func removedRowsAreDroppedFromParkedCache() {
        let counter = RowBuildCounter()
        let (reconciler, scroller, _, pool) = makeStackWithPool()
        let specs = (0..<100).map { countingSpec("r\($0)", counter: counter) }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        reconciler.layoutMountedRows()
        scroller.setScrollY(6_000)
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.parkedIdsForTesting.contains("r0"))

        reconciler.apply(specs: Array(specs.dropFirst()), contentWidth: 600, followsTail: false)

        #expect(!pool.parkedIdsForTesting.contains("r0"))
    }

    @Test("an apply disables parking for off-band rows without changing their content tokens")
    func applyUpdatesOffBandParkingPolicy() {
        let (reconciler, scroller, _, pool) = makeStackWithPool()
        var specs = (0..<100).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(6_000)
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.parkedIdsForTesting.contains("r0"))
        #expect(pool.mountedView(id: "r60") != nil)

        specs[0].parksWhenReleased = false
        specs[60].parksWhenReleased = false
        scroller.setScrollY(0)
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)

        #expect(!pool.parkedIdsForTesting.contains("r60"))
        scroller.setScrollY(6_000)
        reconciler.layoutMountedRowsForScroll()
        #expect(!pool.parkedIdsForTesting.contains("r0"))
    }

    @Test("an unchanged-width reset keeps parked views")
    func unchangedWidthResetKeepsParked() {
        let counter = RowBuildCounter()
        let (reconciler, scroller, _, pool) = makeStackWithPool()
        let specs = (0..<100).map { countingSpec("r\($0)", counter: counter) }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        reconciler.layoutMountedRows()
        scroller.setScrollY(6_000)
        reconciler.layoutMountedRowsForScroll()
        #expect(pool.parkedIdsForTesting.contains("r0"))

        // Observe during reset measurement, before the layout pass releases
        // other rows in dictionary order and can evict r0 from the LRU cache.
        var retainedBeforeLayout: Bool?
        let appended = ACPTranscriptRowSpec(
            id: "r100", equalityToken: ACPRowEqualityToken(0),
            build: {
                retainedBeforeLayout = pool.parkedIdsForTesting.contains("r0")
                return AnyView(Color.clear.frame(height: 100))
            }
        )
        let resetSpecs = specs.filter { $0.id != "r50" } + [appended]
        #expect(ACPTranscriptScrollerReconciler.diff(
            oldIds: specs.map(\.id), newIds: resetSpecs.map(\.id)
        ) == .reset)
        reconciler.apply(specs: resetSpecs, contentWidth: 600, followsTail: false)

        #expect(retainedBeforeLayout == true)
    }

    private func spec(
        _ id: String, token: Int = 0, height: CGFloat = 100, keepsMountedOffscreen: Bool = false
    ) -> ACPTranscriptRowSpec {
        ACPTranscriptRowSpec(
            id: id,
            equalityToken: ACPRowEqualityToken(token),
            build: { AnyView(Color.clear.frame(height: height)) },
            keepsMountedOffscreen: keepsMountedOffscreen
        )
    }

    /// Like `makeStack`, but also hands back the pool so a test can reach
    /// into a mounted row's live hosting view directly (to simulate content
    /// growing in place, without going through another `apply()` call).
    private func makeStackWithPool() -> (
        ACPTranscriptScrollerReconciler, ACPTranscriptScrollerView,
        ACPTranscriptTilingController, ACPTranscriptRowHostingPool
    ) {
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let tiling = ACPTranscriptTilingController()
        let pool = ACPTranscriptRowHostingPool()
        let reconciler = ACPTranscriptScrollerReconciler(tiling: tiling, pool: pool, scroller: scroller)
        return (reconciler, scroller, tiling, pool)
    }

    /// Like `spec`, but records every `build()` invocation into `counter`.
    private func countingSpec(
        _ id: String, token: Int = 0, height: CGFloat = 100, counter: RowBuildCounter
    ) -> ACPTranscriptRowSpec {
        ACPTranscriptRowSpec(
            id: id,
            equalityToken: ACPRowEqualityToken(token),
            build: {
                counter.record(id)
                return AnyView(Color.clear.frame(height: height))
            }
        )
    }

    /// The on-screen y of a row: how far below the viewport's top edge it
    /// currently sits. Anchor preservation means this value survives a
    /// geometry replacement.
    private func screenOffset(
        of id: String, tiling: ACPTranscriptTilingController, scroller: ACPTranscriptScrollerView
    ) -> CGFloat {
        tiling.row(withId: id)!.minY - scroller.scrollY
    }

    /// Text content whose measured height genuinely depends on the width
    /// it's pinned at (unlike `spec`'s fixed-height `Color.clear`), so tests
    /// can tell a real re-measure at a new width apart from a stale one.
    private func wrappingSpec(_ id: String, token: Int = 0) -> ACPTranscriptRowSpec {
        ACPTranscriptRowSpec(
            id: id,
            equalityToken: ACPRowEqualityToken(token),
            build: {
                AnyView(
                    Text(String(repeating: "wrap me please ", count: 30))
                        .frame(maxWidth: .infinity, alignment: .leading)
                )
            }
        )
    }

    @Test("initial apply builds the document and mounts rows")
    func initialApply() {
        let (reconciler, scroller, tiling) = makeStack()
        reconciler.apply(specs: (0..<5).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        #expect(tiling.rowCount == 5)
        #expect(scroller.contentHeight == tiling.documentHeight)
        #expect(tiling.documentHeight > 0)
    }

    @Test("prepend keeps the viewport visually still")
    func prependStillViewport() {
        let (reconciler, scroller, tiling) = makeStack()
        reconciler.apply(specs: (10..<20).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        scroller.setScrollY(150)
        let bottomDistanceBefore = scroller.distanceFromBottom
        reconciler.apply(
            specs: (0..<20).map { spec("r\($0)") },
            contentWidth: 600, followsTail: false
        )
        #expect(tiling.rowCount == 20)
        #expect(abs(scroller.distanceFromBottom - bottomDistanceBefore) < 1)
        #expect(scroller.scrollY > 150)  // compensated upward by the prepended height
    }

    @Test("head-step insertion between fixed rows at both ends compensates end-to-end (no visible jump)")
    func headStepBetweenFixedSyntheticRowsCompensates() {
        // Regression test for CRITICAL #1 (task-10 review): with a fixed
        // row at BOTH ends of the spec list — matching
        // `ACPTranscriptScroller.rowSpecs`'s actual shape
        // (`__top_pagination__` first, `__composer_spacer__` last) — the
        // old contiguous-run diff always fell to `.reset` here, which never
        // compensates the scroll offset and made the transcript visibly
        // jump on every head-step. The generalized diff must classify this
        // as `.inserted`, and `apply()` must compensate exactly like a
        // pure prepend would.
        let (reconciler, scroller, tiling) = makeStack()
        func specsWithFixedEnds(messageIds: [String]) -> [ACPTranscriptRowSpec] {
            [spec("__top_pagination__")] + messageIds.map { spec($0) } + [spec("__composer_spacer__")]
        }
        reconciler.apply(
            specs: specsWithFixedEnds(messageIds: (30..<90).map { "m\($0)" }),
            contentWidth: 600, followsTail: false
        )
        scroller.setScrollY(800)
        let bottomDistanceBefore = scroller.distanceFromBottom

        reconciler.apply(
            specs: specsWithFixedEnds(messageIds: (10..<90).map { "m\($0)" }),
            contentWidth: 600, followsTail: false
        )

        #expect(tiling.rowCount == 82)   // top sentinel + 80 messages + spacer
        #expect(tiling.row(withId: "__top_pagination__") != nil)
        #expect(tiling.row(withId: "__composer_spacer__") != nil)
        // No visible jump: the viewport's distance from the bottom (and
        // hence what's on screen) is preserved, and the compensation moved
        // scrollY down by roughly the inserted content's height — exactly
        // the `prependStillViewport` assertions, now proven to also hold
        // when fixed rows bookend the list.
        #expect(abs(scroller.distanceFromBottom - bottomDistanceBefore) < 1)
        #expect(scroller.scrollY > 800)
    }

    @Test("append while following tail pins to the bottom")
    func appendFollowsTail() {
        let (reconciler, scroller, _) = makeStack()
        reconciler.apply(specs: (0..<10).map { spec("r\($0)") }, contentWidth: 600, followsTail: true)
        reconciler.apply(specs: (0..<12).map { spec("r\($0)") }, contentWidth: 600, followsTail: true)
        #expect(scroller.distanceFromBottom < 1)
    }

    @Test("folding a tail anchor during gesture settling preserves its bottom distance", arguments: [0.0, 20.0])
    func foldingDuringScrollSettlePreservesTailDistance(distance: Double) {
        let (reconciler, scroller, _) = makeStack()
        let history = (0..<20).map { spec("history\($0)") }
        let spacer = spec("__composer_spacer__", height: 220)
        reconciler.apply(
            specs: history + [spec("activity", height: 600), spacer],
            contentWidth: 600, followsTail: true
        )
        scroller.setScrollY(scroller.scrollY - distance)
        reconciler.noteUserScroll()
        reconciler.resolveStaleRowId = {
            $0 == "activity" ? (rowId: "group", assumeHeadGrowth: false) : nil
        }

        reconciler.apply(
            specs: history + [spec("group", height: 28), spec("answer", height: 900), spacer],
            contentWidth: 600, followsTail: true
        )

        #expect(abs(scroller.distanceFromBottom - distance) < 1)
    }

    @Test("folding a tail anchor preserves bottom elastic overscroll")
    func foldingTailAnchorPreservesBottomElasticOverscroll() {
        let (reconciler, scroller, _) = makeStack()
        scroller.contentView = ElasticClipView(frame: scroller.contentView.frame)
        scroller.documentView = scroller.flippedDocumentView

        let history = (0..<20).map { spec("history\($0)") }
        let spacer = spec("__composer_spacer__", height: 220)
        reconciler.apply(
            specs: history + [spec("activity", height: 600), spacer],
            contentWidth: 600, followsTail: true
        )

        let overrun: CGFloat = 36
        let bottom = scroller.contentHeight - scroller.viewportHeight
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: bottom + overrun))
        reconciler.noteUserScroll()
        reconciler.resolveStaleRowId = {
            $0 == "activity" ? (rowId: "group", assumeHeadGrowth: false) : nil
        }

        reconciler.apply(
            specs: history + [spec("group", height: 28), spec("answer", height: 900), spacer],
            contentWidth: 600, followsTail: true
        )

        let restoredOverrun = scroller.scrollY - (scroller.contentHeight - scroller.viewportHeight)
        #expect(abs(restoredOverrun - overrun) < 1)
    }

    @Test("folding a short transcript preserves bottom elastic overscroll")
    func foldingShortTranscriptPreservesBottomElasticOverscroll() {
        let (reconciler, scroller, _) = makeStack()
        scroller.contentView = ElasticClipView(frame: scroller.contentView.frame)
        scroller.documentView = scroller.flippedDocumentView
        reconciler.apply(specs: [spec("activity", height: 160)], contentWidth: 600, followsTail: true)
        #expect(scroller.contentHeight < scroller.viewportHeight)

        let overrun: CGFloat = 36
        let bottom = max(0, scroller.contentHeight - scroller.viewportHeight)
        scroller.contentView.setBoundsOrigin(NSPoint(x: 0, y: bottom + overrun))
        reconciler.noteUserScroll()
        reconciler.apply(specs: [spec("answer", height: 100)], contentWidth: 600, followsTail: true)

        let newBottom = max(0, scroller.contentHeight - scroller.viewportHeight)
        let restoredOverrun = scroller.scrollY - newBottom
        #expect(abs(restoredOverrun - overrun) < 1)
    }

    @Test("incremental folding during gesture settling preserves the tail rather than the group header")
    func incrementalFoldDuringScrollSettlePreservesTail() {
        let (reconciler, scroller, _) = makeStack()
        let history = (0..<20).map { spec("history\($0)") }
        let group = spec("group", height: 28)
        let spacer = spec("__composer_spacer__", height: 220)
        reconciler.apply(
            specs: history + [group, spec("activity", height: 600), spec("answer", height: 40), spacer],
            contentWidth: 600, followsTail: true
        )
        reconciler.noteUserScroll()
        reconciler.resolveStaleRowId = {
            $0 == "activity" ? (rowId: "group", assumeHeadGrowth: false) : nil
        }

        reconciler.apply(
            specs: history + [group, spec("answer", token: 1, height: 900), spacer],
            contentWidth: 600, followsTail: true
        )

        #expect(scroller.distanceFromBottom < 1)
    }

    @Test("append while browsing does not move the viewport")
    func appendWhileBrowsing() {
        let (reconciler, scroller, _) = makeStack()
        reconciler.apply(specs: (0..<10).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        scroller.setScrollY(100)
        reconciler.apply(specs: (0..<12).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        #expect(abs(scroller.scrollY - 100) < 0.5)
    }

    @Test("reset replaces everything and follows the tail when asked")
    func resetToTail() {
        let (reconciler, scroller, tiling) = makeStack()
        reconciler.apply(specs: (0..<10).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        reconciler.apply(specs: (50..<60).map { spec("r\($0)") }, contentWidth: 600, followsTail: true)
        #expect(tiling.rowCount == 10)
        #expect(tiling.row(withId: "r50") != nil)
        #expect(scroller.distanceFromBottom < 1)
    }

    @Test("only rows in the mount band have hosting views mounted")
    func mountBandLimitsMounting() {
        let (reconciler, scroller, tiling) = makeStack()
        // 200 rows x ~100pt ≈ 20,000pt document, 400pt viewport, 1200pt overscan.
        reconciler.apply(specs: (0..<200).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        scroller.setScrollY(10_000)
        reconciler.layoutMountedRows()
        let mounted = reconciler.mountedRowIdsForTesting
        #expect(mounted.count < 60)
        #expect(tiling.rowCount == 200)
        let band = tiling.mountBand(
            viewportMinY: 10_000, viewportHeight: 400,
            overscan: ACPTranscriptScrollerReconciler.overscan
        )
        #expect(mounted == Set(band.map { tiling.rowId(at: $0) }))
    }

    /// Regression coverage for the P2 finding (codex round 6, Finding 1):
    /// `layoutMountedRows()` is what `ACPTranscriptScroller.Coordinator`'s
    /// height-only reconcile hook calls directly — deliberately NOT a full
    /// `apply()` — because a viewport-height change never invalidates a
    /// row's measured content. This proves that contract at the reconciler
    /// level: growing/shrinking the viewport and re-running
    /// `layoutMountedRows()` alone changes which rows are mounted without
    /// re-building (and therefore re-measuring) any row that was already
    /// mounted before the height change.
    @Test("layoutMountedRows alone mounts/unmounts rows for a changed viewport height without rebuilding already-mounted rows")
    func layoutMountedRowsRespondsToHeightChangeWithoutRebuildingMountedRows() {
        let (reconciler, scroller, tiling) = makeStack()
        let counter = RowBuildCounter()
        reconciler.apply(
            specs: (0..<200).map { countingSpec("r\($0)", counter: counter) },
            contentWidth: 600, followsTail: false
        )
        scroller.setScrollY(10_000)
        reconciler.layoutMountedRows()

        let mountedBefore = reconciler.mountedRowIdsForTesting
        #expect(!mountedBefore.isEmpty)
        #expect(mountedBefore.count < 200)
        // Snapshot each mounted row's build count as the baseline — NOT
        // asserted to be 1: the initial `apply()`'s own `measure()` call
        // builds every one of the 200 specs once (heights are needed for
        // every row's tiled position, not just mounted ones), and rows
        // outside the band at that point are immediately released again by
        // `apply()`'s own trailing `layoutMountedRows()`, deleting their
        // pool entries — so a row that only entered the mount band via the
        // `setScrollY`/`layoutMountedRows()` above has already been built
        // twice by this point (once by `measure()`, once remounting after
        // eviction). What this test isolates is the height-only step below:
        // it must not add a THIRD build for any row already mounted here.
        let countsBefore = Dictionary(uniqueKeysWithValues: mountedBefore.map { ($0, counter.count($0)) })

        // Grow the viewport (height-only, matching what a window resize
        // reports through `onViewportHeightChange`) and re-run just the
        // relayout pass — not `apply()`.
        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 1600)
        reconciler.layoutMountedRows()

        let mountedAfterGrow = reconciler.mountedRowIdsForTesting
        #expect(mountedAfterGrow.count > mountedBefore.count)
        // Growing only extends the band's far edge (`mountBand`'s `highY`),
        // so every previously-mounted row is still mounted.
        #expect(mountedAfterGrow.isSuperset(of: mountedBefore))
        // Rows that were ALREADY mounted are not rebuilt — the "no
        // re-measure" guarantee: their build count is exactly what it was
        // right before the height-only change.
        for id in mountedBefore { #expect(counter.count(id) == countsBefore[id]) }

        // Shrink back down: releases newly-out-of-band rows again, without
        // touching anything that remains mounted.
        let countsAfterGrow = Dictionary(uniqueKeysWithValues: mountedAfterGrow.map { ($0, counter.count($0)) })
        scroller.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        reconciler.layoutMountedRows()
        let mountedAfterShrink = reconciler.mountedRowIdsForTesting
        #expect(mountedAfterShrink.count < mountedAfterGrow.count)
        for id in mountedAfterShrink { #expect(counter.count(id) == countsAfterGrow[id]) }

        // Document geometry itself never changed — only which rows are
        // mounted did.
        #expect(tiling.rowCount == 200)
    }

    @Test("a row marked keepsMountedOffscreen stays mounted far outside the band; an ordinary row at the same position does not")
    func keepsMountedOffscreenSurvivesOutsideBand() {
        // Regression test for the P2 finding (codex round 4): scrolling a
        // pending `ACPUserInputPrompt` more than the overscan distance away
        // used to release its hosting view and, with it, the form data the
        // user had already entered. A spec opted into `keepsMountedOffscreen`
        // must stay in the pool's mounted set regardless of the viewport,
        // while an ordinary row right next to it is released exactly as
        // before.
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        var specs = (0..<200).map { spec("r\($0)") }
        specs[0] = spec("kept", keepsMountedOffscreen: true)
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(10_000)
        reconciler.layoutMountedRows()

        let mounted = reconciler.mountedRowIdsForTesting
        let band = tiling.mountBand(
            viewportMinY: 10_000, viewportHeight: 400,
            overscan: ACPTranscriptScrollerReconciler.overscan
        )
        let ordinaryBandIds = Set(band.map { tiling.rowId(at: $0) })

        // "kept" sits at row 0, far outside the band computed at scrollY
        // 10,000 — proving the exemption, not the ordinary band, is what
        // keeps it mounted.
        #expect(!band.contains(tiling.index(ofId: "kept")!))
        #expect(mounted.contains("kept"))
        // The exemption is additive, not a widening of the band itself: the
        // mounted set is exactly the band plus the one exempted row, and the
        // kept row is positioned at its real tiled coordinates.
        #expect(mounted == ordinaryBandIds.union(["kept"]))
        // Row 0's real tiled position, unmoved by the exemption — a kept row
        // is placed like any other mounted row, not at an arbitrary spot,
        // and its live hosting view's frame reflects exactly that position.
        let keptLayout = tiling.row(withId: "kept")!
        #expect(keptLayout.minY == 24)
        let keptView = pool.mountedView(id: "kept")
        #expect(keptView?.frame.minY == keptLayout.minY)
        #expect(keptView?.frame.height == keptLayout.height)
        #expect(keptView?.superview === scroller.flippedDocumentView)

        // An ordinary row at a nearby out-of-band position ("r1", right next
        // to "kept") is released exactly as before.
        #expect(!mounted.contains("r1"))
    }

    @Test("keepsMountedOffscreen survives a width-settled reset, which also unmounts ordinary off-band rows")
    func keepsMountedOffscreenSurvivesWidthSettledReset() async throws {
        // The other route to the same data loss: `.reset` (here, the
        // width-settle reset a window resize schedules) re-measures via
        // `performReset` and then runs the ordinary `layoutMountedRows()`
        // pass — the SAME `pool.releaseAll(except: keep)` call site the
        // scroll-driven case goes through, not a separate unconditional
        // `pool.releaseAll()`. Because the fix lives in `performLayoutPass`
        // itself, both routes are covered by the same `keep` union.
        let (reconciler, scroller, tiling) = makeStack()
        var specs = (0..<200).map { spec("r\($0)") }
        specs[0] = spec("kept", keepsMountedOffscreen: true)
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(10_000)
        reconciler.layoutMountedRows()
        #expect(reconciler.mountedRowIdsForTesting.contains("kept"))

        // A resize while browsing: same ids, narrower width. The coalesced
        // path applies immediately (bounded interim work); the full
        // re-measure-everything reset lands after the debounce settles.
        reconciler.apply(specs: specs, contentWidth: 300, followsTail: false)

        let graceNanoseconds = UInt64(
            (ACPTranscriptScrollerReconciler.widthChangeSettleInterval + 0.4) * 1_000_000_000
        )
        try await Task.sleep(nanoseconds: graceNanoseconds)

        // The settle reset ran (proves this isn't vacuous) and released the
        // ordinary off-band rows exactly as before, but "kept" is still
        // mounted at its real (re-tiled) position.
        let mounted = reconciler.mountedRowIdsForTesting
        #expect(!mounted.contains("r1"))
        #expect(mounted.contains("kept"))
        let band = tiling.mountBand(
            viewportMinY: scroller.scrollY, viewportHeight: scroller.viewportHeight,
            overscan: ACPTranscriptScrollerReconciler.overscan
        )
        #expect(!band.contains(tiling.index(ofId: "kept")!))
    }

    @Test("apply with a non-positive width is deferred rather than collapsing the document")
    func nonPositiveWidthIsDeferred() {
        let (reconciler, scroller, tiling) = makeStack()
        reconciler.apply(specs: (0..<5).map { spec("r\($0)") }, contentWidth: 0, followsTail: false)
        #expect(tiling.rowCount == 0)
        #expect(scroller.contentHeight == 0)

        reconciler.apply(specs: (0..<5).map { spec("r\($0)") }, contentWidth: -10, followsTail: false)
        #expect(tiling.rowCount == 0)

        // A later call with a real width behaves as a normal initial apply.
        reconciler.apply(specs: (0..<5).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        #expect(tiling.rowCount == 5)
        #expect(tiling.documentHeight > 0)
    }

    @Test("remeasureRow re-measures a mounted row in place and updates the document")
    func remeasureRowUpdatesHeight() {
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<10).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        let heightBefore = tiling.row(withId: "r0")!.height

        // Simulate the row's SwiftUI content growing in place (e.g. a
        // streaming row), independent of any `apply()` call: replace the
        // mounted view's content directly and rely on `remeasureRow` — the
        // callback path `pool.onRowIntrinsicSizeInvalidated` exists for.
        let view0 = pool.view(for: specs[0]).view as! ACPTranscriptRowHostingView
        view0.updateRootView(AnyView(Color.clear.frame(height: 250)))
        reconciler.remeasureRow(id: "r0")

        #expect(tiling.row(withId: "r0")!.height == 250)
        #expect(tiling.row(withId: "r0")!.height != heightBefore)
        #expect(scroller.contentHeight == tiling.documentHeight)
    }

    @Test("remeasureRow compensates the viewport when the grown row is entirely above it")
    func remeasureRowCompensatesAboveViewport() {
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<10).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        // r0 spans minY 24..124; scrolling to 500 puts it entirely above.
        scroller.setScrollY(500)
        let scrollYBefore = scroller.scrollY

        let view0 = pool.view(for: specs[0]).view as! ACPTranscriptRowHostingView
        view0.updateRootView(AnyView(Color.clear.frame(height: 250)))
        reconciler.remeasureRow(id: "r0")

        #expect(tiling.row(withId: "r0")!.height == 250)
        #expect(scroller.scrollY > scrollYBefore)
    }

    @Test("height compensation defers mount changes until the row update finishes")
    func heightCompensationDoesNotReenterLayout() throws {
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<100).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(5_000)
        reconciler.layoutMountedRowsForScroll()
        let row = try #require(pool.mountedHostingView(id: "r35"))
        let anchorBefore = try #require(tiling.row(withId: "r45")).minY - scroller.scrollY

        var mountedDuringCallback: Set<String>?
        var mountedAfterNestedLayout: Set<String>?
        scroller.onScroll = { _, _, _, _, isProgrammatic in
            guard isProgrammatic else { return }
            mountedDuringCallback = pool.mountedIds
            reconciler.layoutMountedRowsForScroll()
            mountedAfterNestedLayout = pool.mountedIds
        }

        row.updateRootView(AnyView(Color.clear.frame(height: 700)))
        reconciler.remeasureRow(id: "r35")

        #expect(mountedDuringCallback != nil)
        #expect(mountedAfterNestedLayout == mountedDuringCallback)
        #expect(tiling.row(withId: "r35")?.height == 700)
        #expect(abs((try #require(tiling.row(withId: "r45")).minY - scroller.scrollY) - anchorBefore) < 0.5)
        let finalBand = tiling.mountBand(
            viewportMinY: scroller.scrollY, viewportHeight: scroller.viewportHeight,
            overscan: ACPTranscriptScrollerReconciler.overscan
        )
        #expect(pool.mountedIds == Set(finalBand.map { tiling.rowId(at: $0) }))
    }

    @Test("a row shrinking above a reader near the bottom preserves the visible content")
    func shrinkingRowAboveViewportPreservesPosition() {
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<10).map { spec("r\($0)", height: $0 == 0 ? 300 : 100) }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(scroller.contentHeight - scroller.viewportHeight - 40)
        let offsetBefore = screenOffset(of: "r8", tiling: tiling, scroller: scroller)

        let view = pool.view(for: specs[0]).view as! ACPTranscriptRowHostingView
        view.updateRootView(AnyView(Color.clear.frame(height: 100)))
        reconciler.remeasureRow(id: "r0")

        #expect(tiling.row(withId: "r0")?.height == 100)
        #expect(abs(screenOffset(of: "r8", tiling: tiling, scroller: scroller) - offsetBefore) < 0.5)
        #expect(abs(scroller.distanceFromBottom - 40) < 0.5)
    }

    @Test("resuming tail-follow measures changed offscreen rows before settling at the bottom")
    func resumeTailFollowWithChangedOffscreenRow() {
        let (reconciler, scroller, tiling) = makeStack()
        let specs = (0..<100).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        #expect(!reconciler.mountedRowIdsForTesting.contains("r99"))
        var updated = specs
        updated[99] = spec("r99", token: 1, height: 300)

        reconciler.apply(specs: updated, contentWidth: 600, followsTail: true)

        #expect(tiling.row(withId: "r99")?.height == 300)
        #expect(scroller.distanceFromBottom < 0.5)
    }

    @Test("remeasureRow re-pins to the bottom when a mounted tail row grows while following the tail")
    func remeasureRowRepinsToBottomWhileFollowingTail() {
        // Headline scenario: streaming while pinned to the bottom stays
        // pinned. The last row ("r9") growing in place (an image finishing
        // its load, an expandable row toggling) is never "entirely above
        // the viewport" while tail-following, so `updateHeight`'s
        // compensation is correctly zero — the document grows underneath a
        // scroll offset that doesn't move on its own. Without the fix, the
        // viewport is left short of the new bottom by the growth amount.
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<10).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: true)
        #expect(scroller.distanceFromBottom < 1)

        let lastView = pool.view(for: specs[9]).view as! ACPTranscriptRowHostingView
        lastView.updateRootView(AnyView(Color.clear.frame(height: 250)))
        reconciler.remeasureRow(id: "r9")

        #expect(tiling.row(withId: "r9")!.height == 250)
        #expect(scroller.distanceFromBottom < 1)
        #expect(scroller.contentHeight == tiling.documentHeight)
    }

    @Test("remeasureRow does not clamp the bottom while a user scroll is settling")
    func remeasureRowDoesNotRepinDuringUserScrollSettle() {
        let (reconciler, scroller, _, _) = makeStackWithPool()
        let specs = (0..<10).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: true)
        #expect(scroller.distanceFromBottom < 1)
        let callsBefore = scroller.scrollToBottomCallCountForTesting

        reconciler.noteUserScroll()
        reconciler.remeasureRow(id: "r9")

        #expect(scroller.scrollToBottomCallCountForTesting == callsBefore)
    }

    @Test("remeasureRow does not re-pin once tail-follow is paused, even before the next apply")
    func remeasureRowDoesNotRepinAfterTailFollowPaused() {
        // The window this closes: a user scrolls up, the scroll handler
        // pauses tail-follow and then mounts the rows that scroll exposed.
        // The `apply()` carrying `followsTail: false` is still one SwiftUI
        // update away, so a row whose intrinsic size invalidates as it
        // mounts lands in `remeasureRow` with the reconciler still
        // believing tail-follow is on — and drags the user back to the
        // bottom with following already off. `setFollowsTail(false)` is
        // what the handler calls before mounting anything.
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<10).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: true)
        #expect(scroller.distanceFromBottom < 1)

        // The user scrolls up. No `apply()` yet — only the synchronous
        // pause the scroll handler performs.
        reconciler.setFollowsTail(false)
        scroller.setScrollY(0)
        let scrollYBefore = scroller.scrollY

        let lastView = pool.view(for: specs[9]).view as! ACPTranscriptRowHostingView
        lastView.updateRootView(AnyView(Color.clear.frame(height: 250)))
        reconciler.remeasureRow(id: "r9")

        #expect(tiling.row(withId: "r9")!.height == 250)
        #expect(abs(scroller.scrollY - scrollYBefore) < 0.5)
    }

    @Test("remeasureRow does not move the viewport when a tail row grows while browsing (not following the tail)")
    func remeasureRowDoesNotRepinWhileBrowsing() {
        // Guard against the fix over-reaching: a user who has scrolled away
        // from the tail must not be fought back to the bottom just because
        // some row's content happened to change size.
        let (reconciler, scroller, tiling, pool) = makeStackWithPool()
        let specs = (0..<10).map { spec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        let scrollYBefore = scroller.scrollY

        let lastView = pool.view(for: specs[9]).view as! ACPTranscriptRowHostingView
        lastView.updateRootView(AnyView(Color.clear.frame(height: 250)))
        reconciler.remeasureRow(id: "r9")

        #expect(tiling.row(withId: "r9")!.height == 250)
        #expect(abs(scroller.scrollY - scrollYBefore) < 0.5)
    }

    @Test("remeasureRow is a no-op for an id that isn't currently tracked")
    func remeasureRowUnknownIdNoOps() {
        let (reconciler, _, tiling, _) = makeStackWithPool()
        reconciler.apply(specs: (0..<3).map { spec("r\($0)") }, contentWidth: 600, followsTail: false)
        let heightBefore = tiling.documentHeight
        reconciler.remeasureRow(id: "does-not-exist")
        #expect(tiling.documentHeight == heightBefore)
    }

    @Test("a genuine reset with overlapping ids and changed content does not corrupt geometry via reentrant remeasure")
    func resetWithOverlappingIdsDoesNotCorrupt() {
        let (reconciler, scroller, tiling) = makeStack()
        // Old: r5...r14. New: r0...r9 — overlaps at r5...r9, but the old
        // head "r5" isn't a contiguous prefix of the new list (length
        // mismatch), so `diff` classifies this as `.reset`, not a
        // prepend/append. The overlapping ids get a different token, so
        // they're genuinely different content reusing the same id.
        reconciler.apply(specs: (5..<15).map { spec("r\($0)", token: 0) }, contentWidth: 600, followsTail: false)
        scroller.setScrollY(300)
        reconciler.apply(specs: (0..<10).map { spec("r\($0)", token: 1) }, contentWidth: 600, followsTail: false)

        #expect(tiling.rowCount == 10)
        for id in (0..<10).map({ "r\($0)" }) {
            #expect(tiling.row(withId: id) != nil)
        }
        #expect(tiling.documentHeight > 0)
        // No stray compensation from a reentrant remeasure operating against
        // the old (pre-reset) tiling geometry. `.reset` now re-anchors the
        // offset to the row that was at the viewport top (final-review
        // CRITICAL 1) — here "r7", which sat at minY 260 with scrollY 300,
        // i.e. 40pt into the row — and nothing else may move it. In the new
        // (shorter) geometry that target lands past the document's end, so
        // the expected value is the anchor clamped to the scrollable range,
        // exactly what `setScrollY` produces.
        let anchorRowMinY = tiling.row(withId: "r7")!.minY
        let expected = min(anchorRowMinY + 40, max(0, tiling.documentHeight - scroller.viewportHeight))
        #expect(abs(scroller.scrollY - expected) < 0.5)
    }

    // MARK: reset preserves the scroll anchor (final-review CRITICAL 1)

    /// The real spec shape of the FINAL head step: once `visibleHead` reaches
    /// 0 the `__top_pagination__` row at index 0 disappears in the very same
    /// update that inserts the last block of older messages. Ids change at
    /// both ends at once, so prefix/suffix trimming can't classify it and it
    /// falls to `.reset` — the one diff case that used to replace all
    /// geometry while leaving `scrollY` at its old numeric value, jumping the
    /// transcript at exactly the moment head pagination is supposed to feel
    /// seamless.
    private func finalHeadStepSpecs() -> (old: [ACPTranscriptRowSpec], new: [ACPTranscriptRowSpec]) {
        (
            old: [spec("__top_pagination__", height: 14)]
                + (30..<90).map { spec("m\($0)") }
                + [spec("__composer_spacer__", height: 220)],
            new: (0..<90).map { spec("m\($0)") }
                + [spec("__composer_spacer__", height: 220)]
        )
    }

    @Test("the final head step is a reset, and the reset keeps the top-visible row visually put")
    func resetPreservesScrollAnchor() {
        let (reconciler, scroller, tiling) = makeStack()
        let (old, new) = finalHeadStepSpecs()
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: old.map(\.id), newIds: new.map(\.id)) == .reset
        )

        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        scroller.setScrollY(800)
        let anchorId = tiling.topVisibleRowId(viewportMinY: scroller.scrollY)!
        #expect(!anchorId.hasPrefix("__"))
        let before = screenOffset(of: anchorId, tiling: tiling, scroller: scroller)

        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        #expect(tiling.row(withId: anchorId) != nil)
        #expect(abs(screenOffset(of: anchorId, tiling: tiling, scroller: scroller) - before) < 1)
    }

    /// Regression test for the Codex finding: a folded tool-call bundle's
    /// row id is derived from its first member, so a `.reset` that also
    /// reveals an older adjacent finished call (which becomes the new first
    /// member) changes that id. Without a remap, an anchor captured on the
    /// bundle's OLD id finds nothing post-reset and restoration silently
    /// no-ops — leaving `scroller`'s numeric offset unchanged against a
    /// document whose geometry above the viewport just shifted, a hard
    /// jump. `resolveStaleRowId` is the seam the owning Coordinator uses to
    /// remap the old id to the bundle's replacement (this reconciler itself
    /// has no notion of tool-call bundles, hence a plain closure hook here
    /// rather than anything group-specific).
    @Test("a stale group anchor is remapped to its replacement row instead of being dropped")
    func resetRemapsStaleGroupAnchorViaResolver() {
        let (reconciler, scroller, tiling) = makeStack()
        let old = [spec("__top_pagination__", height: 14), spec("m0"), spec("tcg-tc-5", height: 1000)]
            + [spec("__composer_spacer__", height: 220)]
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        scroller.setScrollY(tiling.row(withId: "tcg-tc-5")!.minY + 400)
        #expect(tiling.topVisibleRowId(viewportMinY: scroller.scrollY) == "tcg-tc-5")

        reconciler.resolveStaleRowId = { $0 == "tcg-tc-5" ? (rowId: "tcg-tc-3", assumeHeadGrowth: true) : nil }

        // Ids change at both ends at once (the head sentinel replaced, the
        // bundle's id renamed) so this is a `.reset`.
        let new = [spec("mA"), spec("tcg-tc-3", token: 1, height: 1000)]
            + [spec("__composer_spacer__", height: 220)]
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: old.map(\.id), newIds: new.map(\.id)) == .reset
        )
        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        let row = tiling.row(withId: "tcg-tc-3")!
        #expect(abs(scroller.scrollY - (row.minY + 400)) < 1)
    }

    /// Regression test for the Codex follow-up finding: `resolveStaleRowId`
    /// only ever fires when the anchor row's id changed, which — for a
    /// folded tool-call group — happens only when its FIRST member changed,
    /// i.e. content was prepended at the row's HEAD (plain tail growth,
    /// appending a new last member, never changes the group's id, so it
    /// never reaches this resolver at all). Reusing the captured
    /// TOP-relative `offsetWithinRow` unchanged against a row that grew at
    /// its head lands inside the newly prepended content instead of
    /// preserving what the reader was viewing. Anchoring from the row's
    /// BOTTOM edge instead is exact here, precisely because that growth
    /// direction is guaranteed whenever this resolver path is taken.
    @Test("a stale group anchor whose row grew at its head restores from the bottom edge, not the top")
    func resetRemapsStaleGroupAnchorAccountingForHeadGrowth() {
        let (reconciler, scroller, tiling) = makeStack()
        let old = [spec("__top_pagination__", height: 14), spec("m0"), spec("tcg-tc-5", height: 600)]
            + [spec("__composer_spacer__", height: 220)]
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        // 400pt into a 600pt row: 200pt from its bottom edge.
        scroller.setScrollY(tiling.row(withId: "tcg-tc-5")!.minY + 400)

        reconciler.resolveStaleRowId = { $0 == "tcg-tc-5" ? (rowId: "tcg-tc-3", assumeHeadGrowth: true) : nil }

        // The replacement row is 400pt taller — four more member cards
        // revealed above the previously-visible content.
        let new = [spec("mA"), spec("tcg-tc-3", token: 1, height: 1000)]
            + [spec("__composer_spacer__", height: 220)]
        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        let row = tiling.row(withId: "tcg-tc-3")!
        // Correct: 200pt from the NEW row's bottom edge (row.minY + 800).
        // The bug would instead reuse the raw 400pt-from-top offset
        // unchanged (row.minY + 400), landing inside the newly prepended
        // content rather than the content the reader was already viewing.
        #expect(abs(scroller.scrollY - (row.minY + 800)) < 1)
    }

    /// Regression test for the Codex follow-up finding: a stale group id
    /// also resolves when its OWNING SETTING was disabled, not only when
    /// its run grew a head member — but that transition carries no "grew
    /// at the head" guarantee (a short collapsed bundle can become a much
    /// taller plain tool card once ungrouped). `resolveStaleRowId` signals
    /// this via `assumeHeadGrowth: false`, and restoration must fall back
    /// to top-relative — the same math as the direct same-id path — rather
    /// than applying the bottom-relative math meant for genuine head growth.
    @Test("a stale group anchor resolved because grouping was disabled restores from the top, not the bottom")
    func resetRemapsStaleGroupAnchorWithoutAssumingHeadGrowth() {
        let (reconciler, scroller, tiling) = makeStack()
        let old = [spec("__top_pagination__", height: 14), spec("m0"), spec("tcg-tc-5", height: 600)]
            + [spec("__composer_spacer__", height: 220)]
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        // 400pt into a 600pt collapsed-bundle row.
        scroller.setScrollY(tiling.row(withId: "tcg-tc-5")!.minY + 400)

        reconciler.resolveStaleRowId = { $0 == "tcg-tc-5" ? (rowId: "tc-5", assumeHeadGrowth: false) : nil }

        // Grouping was disabled: the bundle dissolved into a single, much
        // taller plain tool card (expanded output, say) — not "grew at the
        // head".
        let new = [spec("mA"), spec("tc-5", token: 1, height: 1400)]
            + [spec("__composer_spacer__", height: 220)]
        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        let row = tiling.row(withId: "tc-5")!
        // Correct: preserves the same 400pt-from-top depth the reader had
        // in the collapsed bundle. The bug would instead compute a
        // bottom-relative offset (1400 - (600-400) = 1200pt from the top),
        // landing deep inside the new card instead of near where the
        // reader actually was.
        #expect(abs(scroller.scrollY - (row.minY + 400)) < 1)
    }

    /// Regression test for the Codex follow-up finding: an active tool call
    /// finishing immediately after an existing bundle changes row ids from
    /// `[group, tc-b]` to `[group]` — classified as `.removed`, not
    /// `.reset`, since only one id vanished with everything else unchanged.
    /// `tc-b` never reappears under its own id (it's now permanently
    /// absorbed into the group as its newest member), so the pre-existing
    /// "wait for the same id to come back" pending-anchor mechanism can
    /// never resolve it; the removal's own compensation, meanwhile, shifts
    /// by `tc-b`'s full height as if the content had simply vanished. The
    /// `.removed` path now tries the same `resolveStaleRowId` remap
    /// `.reset` restoration uses, immediately, before falling back to the
    /// pending-anchor wait.
    @Test("an anchor absorbed into an adjacent bundle via incremental removal resolves immediately")
    func removalRemapsAnchorAbsorbedIntoAdjacentBundle() {
        let (reconciler, scroller, tiling) = makeStack()
        // A tall trailing spacer, not extra height ABOVE tc-b, gives the
        // viewport room to actually scroll down to tc-b's position: content
        // before tc-b shifts the scrollable maximum by the same amount it
        // shifts tc-b's own position, leaving no net room, while content
        // after it only raises the maximum.
        let old = [spec("__top_pagination__", height: 14), spec("m0"), spec("tcg-tc-a", height: 200), spec("tc-b", height: 80)]
            + [spec("__composer_spacer__", height: 350)]
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        // 40pt into tc-b's own 80pt row: 40pt from its bottom edge.
        scroller.setScrollY(tiling.row(withId: "tc-b")!.minY + 40)
        #expect(tiling.topVisibleRowId(viewportMinY: scroller.scrollY) == "tc-b")

        reconciler.resolveStaleRowId = { $0 == "tc-b" ? (rowId: "tcg-tc-a", assumeHeadGrowth: true) : nil }

        // tc-b finished and was absorbed as the group's newest (tail)
        // member; the group's row grows by tc-b's own height, tc-b's own
        // row disappears. Everything else is unchanged, so this is a pure
        // `.removed`, not a `.reset`.
        let new = [spec("__top_pagination__", height: 14), spec("m0"), spec("tcg-tc-a", token: 1, height: 280)]
            + [spec("__composer_spacer__", height: 350)]
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: old.map(\.id), newIds: new.map(\.id))
            == .removed(index: 3, count: 1)
        )
        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        let row = tiling.row(withId: "tcg-tc-a")!
        // Correct: 40pt from the group's NEW bottom edge (row.minY + 240).
        // The bug would leave a dangling pending-anchor wait (never
        // resolving, since "tc-b" never reappears) while the removal's own
        // full-height compensation left the viewport elsewhere.
        #expect(abs(scroller.scrollY - (row.minY + 240)) < 1)
    }

    /// The case the reader actually hits on a live turn: a tall finished
    /// tool card, scrolled INTO, folds into the COLLAPSED "Ran N tools"
    /// header above it. Unlike the test above, the header does not grow —
    /// a collapsed bundle is one line no matter how many calls it holds —
    /// so the resolver must not report head growth, and the reconciler
    /// restores top-relative, capped at the header's own height, exactly as
    /// it does for any row that shrank in place.
    ///
    /// The removal straddles the viewport top, so the diff's own
    /// compensation shifts by tc-b's full height first; the restore then
    /// overwrites that with the aligned position. The cap is what keeps the
    /// viewport from being placed 300pt past a 20pt header.
    @Test("a card absorbed into a collapsed bundle aligns to the header's top, capped at its height")
    func removalIntoCollapsedBundleAlignsTopRelative() {
        let (reconciler, scroller, tiling) = makeStack()
        let old = [spec("__top_pagination__", height: 14), spec("m0"), spec("tcg-tc-a", height: 20), spec("tc-b", height: 400)]
            + [spec("__composer_spacer__", height: 800)]
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        // 300pt into tc-b's own 400pt card.
        scroller.setScrollY(tiling.row(withId: "tc-b")!.minY + 300)
        #expect(tiling.topVisibleRowId(viewportMinY: scroller.scrollY) == "tc-b")

        reconciler.resolveStaleRowId = { $0 == "tc-b" ? (rowId: "tcg-tc-a", assumeHeadGrowth: false) : nil }

        // tc-b finished and was absorbed; the header's count changed (new
        // token) but its height did not.
        let new = [spec("__top_pagination__", height: 14), spec("m0"), spec("tcg-tc-a", token: 1, height: 20)]
            + [spec("__composer_spacer__", height: 800)]
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: old.map(\.id), newIds: new.map(\.id))
            == .removed(index: 3, count: 1)
        )
        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        let header = tiling.row(withId: "tcg-tc-a")!
        // Top-relative, capped: minY + min(300, 20) == the header's bottom
        // edge, so the first thing on screen is what followed the bundle.
        #expect(abs(scroller.scrollY - header.maxY) < 1)
    }

    @Test("the reset anchor skips the synthetic row that the reset itself deletes")
    func resetAnchorSkipsSyntheticRows() {
        // The head pagination spinner occupies row 0 (minY 24, maxY 38), so
        // any scrollY < 38 makes it the topmost VISIBLE row — and that
        // position, the top-of-history bounce, is precisely what triggers
        // the final head step, which deletes that very row. Anchoring to it
        // means restoration finds nothing to aim at and silently no-ops,
        // leaving the original hard jump exactly where it was reported.
        let (reconciler, scroller, tiling) = makeStack()
        let (old, new) = finalHeadStepSpecs()
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        scroller.setScrollY(30)
        #expect(tiling.topVisibleRowId(viewportMinY: scroller.scrollY) == "__top_pagination__")
        // The anchor row starts BELOW the scroll position here, so its
        // offset within the row is negative — which must still restore
        // exactly, not be floored to zero.
        #expect(tiling.row(withId: "m30")!.minY > scroller.scrollY)
        let before = screenOffset(of: "m30", tiling: tiling, scroller: scroller)

        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        #expect(abs(screenOffset(of: "m30", tiling: tiling, scroller: scroller) - before) < 1)
    }

    @Test("the restored anchor offset is capped at the anchor row's new height")
    func resetClampsAnchorOffsetToRowHeight() {
        let (reconciler, scroller, tiling) = makeStack()
        let old = [spec("__top_pagination__", height: 14), spec("m0", token: 0, height: 1000)]
            + (1..<6).map { spec("m\($0)") }
            + [spec("__composer_spacer__", height: 220)]
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        #expect(tiling.row(withId: "m0")!.minY == 56)
        scroller.setScrollY(600)
        #expect(tiling.topVisibleRowId(viewportMinY: scroller.scrollY) == "m0")

        // Ids change at both ends at once (the head sentinel replaced by a
        // real row) so this is a `.reset`, and the anchor row itself
        // collapses from 1000pt to 100pt in the same update.
        let new = [spec("mA"), spec("m0", token: 1, height: 100)]
            + (1..<6).map { spec("m\($0)") }
            + [spec("__composer_spacer__", height: 220)]
        #expect(
            ACPTranscriptScrollerReconciler.diff(oldIds: old.map(\.id), newIds: new.map(\.id)) == .reset
        )
        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        let row = tiling.row(withId: "m0")!
        #expect(row.height == 100)
        // The offset within the row was 544pt; unclamped it would land far
        // past a row that is now only 100pt tall. The viewport top can be at
        // most the anchor row's bottom edge.
        #expect(abs(scroller.scrollY - row.maxY) < 0.5)
    }

    @Test("a reset while following the tail still pins to the bottom rather than restoring an anchor")
    func resetWhileFollowingTailStillPinsToBottom() {
        let (reconciler, scroller, _) = makeStack()
        let (old, new) = finalHeadStepSpecs()
        reconciler.apply(specs: old, contentWidth: 600, followsTail: true)
        reconciler.apply(specs: new, contentWidth: 600, followsTail: true)
        #expect(scroller.distanceFromBottom < 1)
    }

    @Test("the width-settled reset preserves the scroll anchor")
    func widthSettledResetPreservesScrollAnchor() async throws {
        let (reconciler, scroller, tiling) = makeStack()
        let specs = (0..<200).map { wrappingSpec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(2000)

        // A resize while browsing history: same ids, narrower width. The
        // coalesced path applies immediately; the expensive full re-measure
        // lands 150ms later and used to teleport the viewport.
        reconciler.apply(specs: specs, contentWidth: 300, followsTail: false)
        let anchorId = tiling.topVisibleRowId(viewportMinY: scroller.scrollY)!
        let before = screenOffset(of: anchorId, tiling: tiling, scroller: scroller)

        let graceNanoseconds = UInt64(
            (ACPTranscriptScrollerReconciler.widthChangeSettleInterval + 0.4) * 1_000_000_000
        )
        try await Task.sleep(nanoseconds: graceNanoseconds)

        #expect(abs(screenOffset(of: anchorId, tiling: tiling, scroller: scroller) - before) < 1)
    }

    @Test("a width-settled reset preserves the viewport position when its top sits inside the synthetic tail region")
    func widthSettledResetPreservesPositionInSyntheticTailRegion() async throws {
        // The forward-only anchor walk in `captureScrollAnchor` finds the
        // first NON-synthetic row at or below the viewport top. When the
        // viewport top is already past every message row — parked over a
        // queued bubble, say — there is no following message row to walk
        // to, and the old behavior returned nil, silently skipping
        // restoration. A width-settled reset still reflows the wrapping
        // message rows ABOVE the viewport, which must not visibly drag the
        // synthetic tail content the user is looking at.
        let (reconciler, scroller, tiling) = makeStack()
        // The composer spacer is made much taller than its real ~220pt so
        // the tail region below "__queue_2__" comfortably exceeds the
        // 400pt viewport height — otherwise `setScrollY`'s clamp (which
        // never lets the viewport scroll past the document's end) would
        // pull the requested offset back up onto a message row, defeating
        // the point of parking the viewport inside the synthetic tail.
        let specs = (0..<50).map { wrappingSpec("m\($0)") }
            + [
                spec("__queue_1__", height: 50), spec("__queue_2__", height: 50),
                spec("__composer_spacer__", height: 600),
            ]
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)
        let m0HeightBefore = tiling.row(withId: "m0")!.height

        // Park the viewport top inside the synthetic tail region: every row
        // from here through the document end is synthetic.
        let queueRowMinY = tiling.row(withId: "__queue_2__")!.minY
        scroller.setScrollY(queueRowMinY + 10)
        #expect(tiling.topVisibleRowId(viewportMinY: scroller.scrollY) == "__queue_2__")
        let distanceBefore = scroller.distanceFromBottom

        // A resize while browsing the synthetic tail: same ids, narrower
        // width. The coalesced path applies immediately; the full
        // re-measure lands 150ms later.
        reconciler.apply(specs: specs, contentWidth: 300, followsTail: false)

        let graceNanoseconds = UInt64(
            (ACPTranscriptScrollerReconciler.widthChangeSettleInterval + 0.4) * 1_000_000_000
        )
        try await Task.sleep(nanoseconds: graceNanoseconds)

        // The message rows above genuinely reflowed (proves the assertion
        // below isn't vacuously true), and the viewport's distance from the
        // document's bottom edge — the synthetic tail's natural reference
        // point — is unchanged.
        #expect(tiling.row(withId: "m0")!.height != m0HeightBefore)
        #expect(abs(scroller.distanceFromBottom - distanceBefore) < 1)
    }

    // MARK: reset does not re-measure rows it already knows (final-review CRITICAL 2)

    @Test("a reset at unchanged width does not rebuild rows whose content is unchanged")
    func resetReusesKnownHeights() {
        let counter = RowBuildCounter()
        let (reconciler, scroller, tiling) = makeStack()
        let old = [countingSpec("__top_pagination__", height: 14, counter: counter)]
            + (30..<90).map { countingSpec("m\($0)", counter: counter) }
            + [countingSpec("__composer_spacer__", height: 220, counter: counter)]
        reconciler.apply(specs: old, contentWidth: 600, followsTail: false)
        scroller.setScrollY(800)
        reconciler.layoutMountedRows()

        // "m89" sits ~10,000pt down a ~7,300pt-tall document's worth of rows
        // below the viewport: far outside the mount band, so it has no live
        // hosting view and its measured height is already on record.
        #expect(!reconciler.mountedRowIdsForTesting.contains("m89"))
        let offBandBuildsBefore = counter.count("m89")
        #expect(offBandBuildsBefore == 1)

        let new = (0..<90).map { countingSpec("m\($0)", counter: counter) }
            + [countingSpec("__composer_spacer__", height: 220, counter: counter)]
        reconciler.apply(specs: new, contentWidth: 600, followsTail: false)

        // The reset must carry "m89"'s known height forward rather than
        // constructing an NSHostingView for it and measuring it again — the
        // whole point being that a reset costs O(new rows), not O(window).
        #expect(counter.count("m89") == offBandBuildsBefore)
        // ...while a new row the mount band reaches is measured.
        #expect(counter.count("m29") >= 1)
        #expect(tiling.rowCount == 91)
        #expect(scroller.contentHeight == tiling.documentHeight)
    }

    @Test("a history page that re-keys the topmost bundle builds only the rows near the viewport")
    func rekeyedHistoryPageMeasuresNearbyRowsOnly() {
        let counter = RowBuildCounter()
        let (reconciler, scroller, tiling) = makeStack()
        let spinner = countingSpec("__top_pagination__", height: 14, counter: counter)
        let messages = (0..<60).map { countingSpec("m\($0)", counter: counter) }
        reconciler.apply(
            specs: [spinner, countingSpec("tcg-new", counter: counter)] + messages, contentWidth: 600, followsTail: false
        )
        scroller.setScrollY(1500)
        let anchor = tiling.topVisibleRowId(viewportMinY: scroller.scrollY)!
        let before = screenOffset(of: anchor, tiling: tiling, scroller: scroller)

        let page = (0..<60).map { countingSpec("p\($0)", counter: counter) }
        reconciler.apply(
            specs: [spinner] + page + [countingSpec("tcg-old", counter: counter)] + messages, contentWidth: 600, followsTail: false
        )

        #expect(page.filter { counter.count($0.id) > 0 }.count <= 12)
        #expect(tiling.row(withId: "__top_pagination__")?.height == 14)
        #expect(abs(screenOffset(of: anchor, tiling: tiling, scroller: scroller) - before) < 1)
    }

    @Test("an id-change reset inside the settle window does not cancel the pending width settle")
    func idChangeResetDoesNotCancelPendingWidthSettle() async throws {
        let (reconciler, scroller, tiling) = makeStack()
        let rows = (0..<200).map { wrappingSpec("r\($0)") }
        reconciler.apply(specs: rows, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        let offBandHeightWide = tiling.row(withId: "r199")!.height

        // A resize: same ids, so this coalesces and schedules the settle
        // reset rather than re-measuring everything now.
        reconciler.apply(specs: rows, contentWidth: 300, followsTail: false)

        // An id change now lands at the width that has ALREADY been applied,
        // so `widthChanged` is false. It is a `.reset`, but not a substitute
        // for the settle reset: every off-band height it carries forward was
        // measured at 600. Cancelling the pending settle here would strand
        // them there permanently.
        let reshuffled = [wrappingSpec("head")] + rows + [wrappingSpec("tail")]
        #expect(
            ACPTranscriptScrollerReconciler.diff(
                oldIds: rows.map(\.id), newIds: reshuffled.map(\.id)
            ) == .reset
        )
        reconciler.apply(specs: reshuffled, contentWidth: 300, followsTail: false)
        #expect(tiling.row(withId: "r199")!.height == offBandHeightWide)

        let graceNanoseconds = UInt64(
            (ACPTranscriptScrollerReconciler.widthChangeSettleInterval + 0.4) * 1_000_000_000
        )
        try await Task.sleep(nanoseconds: graceNanoseconds)

        // The settle reset still fires and corrects the off-band rows.
        #expect(tiling.row(withId: "r199")!.height > offBandHeightWide)
    }

    // MARK: mount-time fallback re-measure (final-review IMPORTANT 3)

    @Test("a fallback re-measure of an already-mounted row schedules another layout pass")
    func fallbackRemeasureSchedulesAnotherPass() {
        // The fallback re-measure in `performLayoutPass` has two triggers.
        // A row mounting for the first time is rescued by accident — AppKit
        // fires `invalidateIntrinsicContentSize` synchronously from
        // `addSubview`, which routes into `remeasureRow` and coalesces a
        // relayout. An ALREADY-mounted row re-pinned to a new width has no
        // such rescue: no `addSubview`, and re-assigning `rootView` inside
        // `measuredHeight` does not invalidate. That is the live
        // resize-drag path, and it is what this test drives.
        let (reconciler, scroller, tiling) = makeStack()
        let specs = (0..<60).map { wrappingSpec("r\($0)") }
        reconciler.apply(specs: specs, contentWidth: 300, followsTail: false)
        scroller.setScrollY(0)
        reconciler.layoutMountedRows()
        let narrowHeight = tiling.row(withId: "r0")!.height
        let mountedWhenNarrow = reconciler.mountedRowIdsForTesting.count

        // Widening makes every row shorter, so many more of them fit inside
        // the mount band — but the band was computed from the pre-measure
        // geometry, so without coalescing another pass the extra rows are
        // never mounted and the bottom of the viewport is left empty.
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)

        #expect(tiling.row(withId: "r0")!.height < narrowHeight)
        let band = tiling.mountBand(
            viewportMinY: scroller.scrollY, viewportHeight: scroller.viewportHeight,
            overscan: ACPTranscriptScrollerReconciler.overscan
        )
        #expect(band.count > mountedWhenNarrow)
        #expect(reconciler.mountedRowIdsForTesting == Set(band.map { tiling.rowId(at: $0) }))
    }

    // MARK: head step at the very top (final-review IMPORTANT 5)

    @Test("a head step taken at the very top of the document still keeps the reading position still")
    func headStepAtTopOfDocumentCompensates() {
        let (reconciler, scroller, tiling) = makeStack()
        func specsWithFixedEnds(messageIds: [String]) -> [ACPTranscriptRowSpec] {
            [spec("__top_pagination__", height: 14)]
                + messageIds.map { spec($0) }
                + [spec("__composer_spacer__", height: 220)]
        }
        reconciler.apply(
            specs: specsWithFixedEnds(messageIds: (30..<90).map { "m\($0)" }),
            contentWidth: 600, followsTail: false
        )
        // The top-of-history bounce: the head pagination spinner occupies
        // index 0, so the first message starts at topPadding(24) +
        // spinner(14) + spacing(18) == 56. Parked above that, the plain
        // `insertionY <= viewportMinY` rule declines to compensate and the
        // whole inserted block shoves the reading position down.
        #expect(tiling.row(withId: "m30")!.minY == 56)
        scroller.setScrollY(10)
        let before = screenOffset(of: "m30", tiling: tiling, scroller: scroller)

        reconciler.apply(
            specs: specsWithFixedEnds(messageIds: (10..<90).map { "m\($0)" }),
            contentWidth: 600, followsTail: false
        )

        #expect(abs(screenOffset(of: "m30", tiling: tiling, scroller: scroller) - before) < 1)
    }

    @Test("an append below the reading position never compensates")
    func appendBelowReadingPositionDoesNotCompensate() {
        // Guard against the head-step fix over-reaching: an insertion with
        // real message rows above it must still leave the offset alone.
        let (reconciler, scroller, _) = makeStack()
        func specsWithFixedEnds(messageIds: [String]) -> [ACPTranscriptRowSpec] {
            [spec("__top_pagination__", height: 14)]
                + messageIds.map { spec($0) }
                + [spec("__composer_spacer__", height: 220)]
        }
        reconciler.apply(
            specs: specsWithFixedEnds(messageIds: (0..<60).map { "m\($0)" }),
            contentWidth: 600, followsTail: false
        )
        scroller.setScrollY(10)
        reconciler.apply(
            specs: specsWithFixedEnds(messageIds: (0..<62).map { "m\($0)" }),
            contentWidth: 600, followsTail: false
        )
        #expect(abs(scroller.scrollY - 10) < 0.5)
    }

    @Test("a pure width change with identical ids coalesces: bounded interim work, full correction after settling")
    func widthChangeCoalescesThenSettles() async throws {
        let (reconciler, scroller, tiling) = makeStack()
        // Enough rows that the mount band is a small fraction of the total,
        // so an eager "remeasure everything" reset is distinguishable from
        // the bounded interim work the coalesced path is allowed to do.
        let wideSpecs = (0..<200).map { wrappingSpec("r\($0)") }
        reconciler.apply(specs: wideSpecs, contentWidth: 600, followsTail: false)
        scroller.setScrollY(0)
        let onBandHeightWide = tiling.row(withId: "r0")!.height
        let offBandHeightWide = tiling.row(withId: "r199")!.height

        // Three rapid ticks of a narrowing drag, same ids/tokens throughout.
        reconciler.apply(specs: wideSpecs, contentWidth: 400, followsTail: false)
        reconciler.apply(specs: wideSpecs, contentWidth: 300, followsTail: false)
        reconciler.apply(specs: wideSpecs, contentWidth: 150, followsTail: false)

        // Interim: the on-screen row is corrected immediately (lazily, as
        // it's placed), but the off-screen row must NOT have been eagerly
        // remeasured yet — that's the expensive whole-document reset this
        // coalescing exists to defer.
        #expect(tiling.row(withId: "r0")!.height > onBandHeightWide)
        #expect(tiling.row(withId: "r199")!.height == offBandHeightWide)

        // Let the debounce settle well past the interval. Generous grace
        // (interval + 400ms) matches this codebase's established margin for
        // DispatchWorkItem-based debounce tests (see DebounceTimerTests),
        // which found tighter margins flaky under CI scheduling load.
        let graceNanoseconds = UInt64((ACPTranscriptScrollerReconciler.widthChangeSettleInterval + 0.4) * 1_000_000_000)
        try await Task.sleep(nanoseconds: graceNanoseconds)

        // After settling, every row — including the off-screen one — has
        // been correctly re-measured at the final (narrowest) width.
        #expect(tiling.row(withId: "r199")!.height > offBandHeightWide)
        #expect(tiling.rowCount == 200)
        #expect(scroller.contentHeight == tiling.documentHeight)
    }
}

@MainActor
@Suite("ACPTranscriptScrollerReconciler window layout")
struct ACPTranscriptScrollerReconcilerWindowLayoutTests {
    /// `ACPTranscriptRowHostingView` sets
    /// `translatesAutoresizingMaskIntoConstraints = false` (NSHostingView
    /// boilerplate) while the reconciler places every row by assigning
    /// `frame` directly. Those two are normally mutually exclusive: a view
    /// opted into Auto Layout with no constraints describing it is the
    /// classic "everything collapses to the origin" failure.
    ///
    /// This test pins down what actually happens, inside a real key window
    /// with a real layout pass — the configuration the app runs in — so the
    /// setting is known-correct rather than known-lucky.

    @Test("rows placed by frame keep their frames through a real window layout pass")
    func framePlacedRowsSurviveWindowLayout() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        let scroller = ACPTranscriptScrollerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = scroller
        let tiling = ACPTranscriptTilingController()
        let pool = ACPTranscriptRowHostingPool()
        let reconciler = ACPTranscriptScrollerReconciler(tiling: tiling, pool: pool, scroller: scroller)
        scroller.layoutSubtreeIfNeeded()

        let specs = (0..<8).map { index in
            ACPTranscriptRowSpec(
                id: "r\(index)",
                equalityToken: ACPRowEqualityToken(0),
                build: { AnyView(Color.gray.frame(height: 100)) }
            )
        }
        reconciler.apply(specs: specs, contentWidth: 600, followsTail: false)

        window.layoutIfNeeded()
        scroller.layoutSubtreeIfNeeded()
        scroller.flippedDocumentView.displayIfNeeded()

        let placed = scroller.flippedDocumentView.subviews
        #expect(placed.count == reconciler.mountedRowIdsForTesting.count)
        #expect(placed.count == 8)
        for index in 0..<8 {
            let layout = tiling.rowLayout(at: index)
            let view = placed.first { $0 === pool.mountedView(id: layout.id) }
            #expect(view != nil)
            #expect(view?.frame.minY == layout.minY)
            #expect(view?.frame.height == layout.height)
            #expect(view?.frame.width == 600)
        }
    }
}

@MainActor
@Suite("ACPTranscriptRowHostingPool parking")
struct ACPTranscriptRowHostingPoolParkingTests {
    private func spec(_ id: String, token: Int = 0) -> ACPTranscriptRowSpec {
        ACPTranscriptRowSpec(
            id: id,
            equalityToken: ACPRowEqualityToken(token),
            build: { AnyView(Color.clear.frame(height: 100)) }
        )
    }

    @Test("release uses the latest parking policy on fresh, mounted and revived rows", arguments: [false, true])
    func releaseUsesLatestParkingPolicy(changesToken: Bool) {
        let pool = ACPTranscriptRowHostingPool()
        var liveSpec = spec("a")
        liveSpec.parksWhenReleased = false
        let initial = pool.view(for: liveSpec).view
        pool.release(id: "a")
        #expect(pool.parkedIdsForTesting.isEmpty)
        #expect(pool.view(for: spec("a")).view !== initial)

        pool.release(id: "a")
        let revived = pool.view(for: liveSpec).view
        pool.release(id: "a")
        #expect(pool.parkedIdsForTesting.isEmpty)

        let mounted = pool.view(for: spec("a")).view
        if changesToken {
            liveSpec = spec("a", token: 1)
            liveSpec.parksWhenReleased = false
        }
        #expect(pool.view(for: liveSpec).view === mounted)
        pool.release(id: "a")
        #expect(pool.parkedIdsForTesting.isEmpty)
        #expect(pool.view(for: spec("a")).view !== revived)
    }

    @Test("a mounted row compares its content once per new spec, not once per layout pass")
    func equalSpecIsComparedOnce() {
        final class Comparisons { var count = 0 }
        struct Token: Equatable {
            let comparisons: Comparisons
            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.comparisons.count += 1
                return true
            }
        }
        let comparisons = Comparisons()
        func spec() -> ACPTranscriptRowSpec {
            ACPTranscriptRowSpec(
                id: "a", equalityToken: ACPRowEqualityToken(Token(comparisons: comparisons)), build: { AnyView(Color.clear) }
            )
        }
        let pool = ACPTranscriptRowHostingPool()
        _ = pool.view(for: spec())
        let update = spec()

        for _ in 0..<5 { _ = pool.view(for: update) }

        #expect(comparisons.count == 1)
    }

    @Test("removed mounted rows cannot evict reusable parked rows")
    func removedRowsDoNotEvictReusableViews() {
        let pool = ACPTranscriptRowHostingPool(parkedCapacity: 2)
        let kept = pool.view(for: spec("kept")).view
        pool.release(id: "kept")
        _ = pool.view(for: spec("obsolete"))
        pool.release(id: "obsolete")
        for id in ["removed-a", "removed-b"] { _ = pool.view(for: spec(id)) }

        pool.updateParkingPolicies(["kept": spec("kept")])
        pool.releaseAll()

        #expect(pool.parkedIdsForTesting == ["kept"])
        #expect(pool.view(for: spec("kept")).view === kept)
    }

    @Test("a released row with unchanged content comes back as the same view, flagged for re-measure")
    func revivesSameInstance() {
        let pool = ACPTranscriptRowHostingPool()
        let (first, _) = pool.view(for: spec("a"))
        _ = first.measuredHeight(forWidth: 400)
        pool.release(id: "a")
        #expect(pool.mountedView(id: "a") == nil)

        let (again, contentChanged) = pool.view(for: spec("a"))

        #expect(again === first)
        #expect(contentChanged)
        #expect(again.needsRemeasure)
        #expect(pool.mountedView(id: "a") === first)
    }

    @Test("dropParked keeps only the listed ids")
    func dropParkedKeepsListedIds() {
        let pool = ACPTranscriptRowHostingPool()
        var views: [String: ACPTranscriptRowHostingView] = [:]
        for id in ["a", "b", "c"] {
            views[id] = pool.view(for: spec(id)).view as! ACPTranscriptRowHostingView
            pool.release(id: id)
        }

        pool.dropParked(where: { !["a", "c", "zzz"].contains($0) })

        #expect(pool.parkedIdsForTesting == ["a", "c"])
        #expect(pool.view(for: spec("a")).view === views["a"])
        #expect(pool.view(for: spec("b")).view !== views["b"])
    }

    @Test("a released row whose content changed is rebuilt")
    func changedTokenBuildsFresh() {
        let pool = ACPTranscriptRowHostingPool()
        let (first, _) = pool.view(for: spec("a", token: 1))
        pool.release(id: "a")

        let (again, _) = pool.view(for: spec("a", token: 2))

        #expect(again !== first)
        #expect(!again.needsRemeasure)
    }

    @Test("parking evicts the least recently released view beyond capacity and never touches mounted views")
    func evictsLeastRecentlyReleased() {
        let pool = ACPTranscriptRowHostingPool(parkedCapacity: 2)
        let mounted = pool.view(for: spec("m")).view
        let a = pool.view(for: spec("a")).view
        let b = pool.view(for: spec("b")).view
        let c = pool.view(for: spec("c")).view
        pool.release(id: "a")
        pool.release(id: "b")
        pool.release(id: "c")    // capacity 2: "a" is evicted

        #expect(pool.parkedIdsForTesting == ["b", "c"])
        #expect(pool.mountedView(id: "m") === mounted)
        #expect(pool.view(for: spec("a")).view !== a)
        #expect(pool.view(for: spec("b")).view === b)
        #expect(pool.view(for: spec("c")).view === c)
    }

    @Test("purging parked views makes every remount build fresh")
    func purgeBuildsFresh() {
        let pool = ACPTranscriptRowHostingPool()
        let first = pool.view(for: spec("a")).view
        pool.release(id: "a")

        pool.purgeParked()

        #expect(pool.parkedIdsForTesting.isEmpty)
        #expect(pool.view(for: spec("a")).view !== first)
    }

    @Test("capacity zero keeps today's behavior: every remount builds fresh")
    func zeroCapacityNeverParks() {
        let pool = ACPTranscriptRowHostingPool(parkedCapacity: 0)
        let first = pool.view(for: spec("a")).view
        pool.release(id: "a")

        #expect(pool.parkedIdsForTesting.isEmpty)
        #expect(pool.view(for: spec("a")).view !== first)
    }

    @Test("a parked view cannot report size changes to the transcript")
    func parkedViewIsSilent() {
        let pool = ACPTranscriptRowHostingPool()
        var invalidated: [String] = []
        pool.onRowIntrinsicSizeInvalidated = { invalidated.append($0) }
        let view = pool.view(for: spec("a")).view
        pool.release(id: "a")

        view.invalidateIntrinsicContentSize()

        #expect(invalidated.isEmpty)
        _ = pool.view(for: spec("a"))
        view.invalidateIntrinsicContentSize()
        #expect(invalidated == ["a"])
    }

    @Test("measuring clears the re-measure flag")
    func measuringClearsFlag() {
        let pool = ACPTranscriptRowHostingPool()
        let view = pool.view(for: spec("a")).view
        _ = view.measuredHeight(forWidth: 400)
        pool.release(id: "a")
        _ = pool.view(for: spec("a"))
        #expect(view.needsRemeasure)

        _ = view.measuredHeight(forWidth: 400)

        #expect(!view.needsRemeasure)
    }
}
