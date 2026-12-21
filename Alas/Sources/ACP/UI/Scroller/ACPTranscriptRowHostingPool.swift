import AppKit
import SwiftUI

/// Owns the live `ACPTranscriptRowHostingView`s, keyed by row id. Views are
/// reused across layout passes; rootView is only replaced when the row's
/// equality token changes, mirroring the legacy `.equatable()` gating. Released
/// views are parked in an LRU cache for reuse when rows return with unchanged content.
/// Build-captured inputs must stay stable or be represented in the equality token.
@MainActor
final class ACPTranscriptRowHostingPool {
    /// How many released rows keep their built hosting view, so scrolling back
    /// to them reattaches the view instead of rebuilding its SwiftUI graph.
    /// Sized to hold a whole bounded render window (`ACPTranscript.maxVisibleRows`
    /// messages), so a full scroll back through it never rebuilds a row; rows
    /// that leave the transcript are dropped from the cache regardless.
    /// Zero disables parking entirely.
    static let parkedCapacity = 160

    var onRowIntrinsicSizeInvalidated: ((String) -> Void)?

    private struct Entry {
        let view: any ACPTranscriptRowView
        var token: ACPRowEqualityToken
        var parksWhenReleased: Bool
    }

    private let parkedCapacity: Int
    private var entries: [String: Entry] = [:]
    /// Released rows, detached and silenced, most recently released last.
    private var parked: [String: Entry] = [:]
    private var parkedOrder: [String] = []

    init(parkedCapacity: Int = ACPTranscriptRowHostingPool.parkedCapacity) {
        self.parkedCapacity = max(0, parkedCapacity)
    }

    var mountedIds: Set<String> { Set(entries.keys) }

    /// The live hosting view for `id`, or nil when the row currently has
    /// none. Unlike `view(for:)` this never CREATES one, so callers can ask
    /// "is this row's content already measured at the current width?"
    /// without paying for a hosting view they may not need.
    func mountedView(id: String) -> (any ACPTranscriptRowView)? {
        entries[id]?.view
    }

    /// The live SwiftUI hosting view for `id`, or nil when the row is absent or native.
    func mountedHostingView(id: String) -> ACPTranscriptRowHostingView? {
        mountedView(id: id) as? ACPTranscriptRowHostingView
    }

    /// Whether `view` is the kind `spec` mounts: native rows reuse native views
    /// and SwiftUI rows reuse hosting views.
    private func canReuse(_ view: any ACPTranscriptRowView, for spec: ACPTranscriptRowSpec) -> Bool {
        (spec.native != nil) != (view is ACPTranscriptRowHostingView)
    }

    func view(for spec: ACPTranscriptRowSpec) -> (view: any ACPTranscriptRowView, contentChanged: Bool) {
        if var entry = entries[spec.id] {
            entry.parksWhenReleased = spec.parksWhenReleased
            if entry.token.isEqual(to: spec.equalityToken) {
                // Later passes ask about this same spec, so they compare one token with itself.
                entry.token = spec.equalityToken
                entries[spec.id] = entry
                return (entry.view, false)
            }
            entries[spec.id] = entry
            if canReuse(entry.view, for: spec) {
                if let native = spec.native {
                    native.configure(entry.view)
                } else if let host = entry.view as? ACPTranscriptRowHostingView {
                    host.updateRootView(spec.build())
                }
                entry.token = spec.equalityToken
                entries[spec.id] = entry
                return (entry.view, true)
            }
            // The row changed kind under the same id: drop the old view.
            entry.view.onIntrinsicSizeInvalidated = nil
            entry.view.removeFromSuperview()
            entries.removeValue(forKey: spec.id)
        }
        if var parkedEntry = unpark(id: spec.id) {
            if parkedEntry.token.isEqual(to: spec.equalityToken), canReuse(parkedEntry.view, for: spec) {
                parkedEntry.parksWhenReleased = spec.parksWhenReleased
                attachCallback(to: parkedEntry.view, id: spec.id)
                parkedEntry.view.markNeedsRemeasure()
                entries[spec.id] = parkedEntry
                return (parkedEntry.view, true)
            }
            // Different content under the same id: drop the stale view.
        }
        let view: any ACPTranscriptRowView
        if let native = spec.native {
            view = native.make()
            native.configure(view)
        } else {
            view = ACPTranscriptRowHostingView(rootView: spec.build())
        }
        attachCallback(to: view, id: spec.id)
        entries[spec.id] = Entry(view: view, token: spec.equalityToken, parksWhenReleased: spec.parksWhenReleased)
        return (view, true)
    }

    func release(id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        // AppKit can retain the detached graph and invalidate it during teardown.
        // Retiring a row must end its ability to change transcript geometry.
        entry.view.onIntrinsicSizeInvalidated = nil
        entry.view.removeFromSuperview()
        if entry.parksWhenReleased { park(entry, id: id) }
    }

    /// Refresh every retained row before layout, including equal-token and
    /// off-band rows. Obsolete or newly live views must not occupy cache slots.
    func updateParkingPolicies(_ specsById: [String: ACPTranscriptRowSpec]) {
        for id in entries.keys {
            guard var entry = entries[id] else { continue }
            entry.parksWhenReleased = specsById[id]?.parksWhenReleased ?? false
            entries[id] = entry
        }
        dropParked(where: { specsById[$0]?.parksWhenReleased != true })
    }

    func releaseAll(except keep: Set<String> = []) {
        for id in entries.keys where !keep.contains(id) {
            release(id: id)
        }
    }

    /// Drops every parked view, so the next mount of each row builds fresh.
    func purgeParked() {
        parked.removeAll()
        parkedOrder.removeAll()
    }

    /// Drops parked views whose rows are no longer in the transcript: they can
    /// never be revived, so keeping them alive is pure waste.
    func dropParked(where shouldDrop: (String) -> Bool) {
        guard parked.keys.contains(where: shouldDrop) else { return }
        parked = parked.filter { !shouldDrop($0.key) }
        parkedOrder.removeAll(where: shouldDrop)
    }

    #if DEBUG
    var parkedIdsForTesting: Set<String> { Set(parked.keys) }
    #endif

    private func attachCallback(to view: any ACPTranscriptRowView, id: String) {
        view.onIntrinsicSizeInvalidated = { [weak self] in
            self?.onRowIntrinsicSizeInvalidated?(id)
        }
    }

    private func park(_ entry: Entry, id: String) {
        guard parkedCapacity > 0 else { return }
        parked[id] = entry
        parkedOrder.removeAll { $0 == id }
        parkedOrder.append(id)
        while parkedOrder.count > parkedCapacity {
            parked.removeValue(forKey: parkedOrder.removeFirst())
        }
    }

    private func unpark(id: String) -> Entry? {
        guard let entry = parked.removeValue(forKey: id) else { return nil }
        parkedOrder.removeAll { $0 == id }
        return entry
    }
}
