import AppKit
import SwiftUI

/// AppKit-backed transcript scroller. SwiftUI remains the reconciliation
/// driver: every updateNSView builds the ordered row-spec list from the
/// transcript's render window and hands it to the reconciler; AppKit owns
/// scrolling, tiling, and offset compensation.
struct ACPTranscriptScroller: NSViewRepresentable {
    @ObservedObject var session: ACPSession
    @ObservedObject var transcript: ACPTranscript
    let contentMaxWidth: CGFloat
    let typography: ACPChatTypography
    let trustedImageRoot: URL?
    let onOpenDiff: (String) -> Void
    let onLoadFullToolCallContent: (String) async -> String?
    let forkTargets: [ACPSessionForkTarget]
    var onQuote: (String) -> Void = { _ in }
    let onFork: (ACPForkMessageBoundary, String) -> Void
    var onRestoreCheckpoint: (CheckpointID) -> Void = { _ in }
    var messageMenuItems: () -> [ACPMessageMenuItem] = { [] }
    var editMessageItem: (UUID) -> ACPMessageMenuItem? = { _ in nil }

    /// The extra menu items of `message`: a user message leads with its edit item.
    func menuItems(for message: ACPMessage) -> () -> [ACPMessageMenuItem] {
        guard case .user(let id, _, _, _, _, _) = message else { return messageMenuItems }
        let editMessageItem = editMessageItem, messageMenuItems = messageMenuItems
        return { (editMessageItem(id).map { [$0] } ?? []) + messageMenuItems() }
    }
    /// Cancels a native subagent by child session id.
    var onCancelSubagent: ((String) -> Void)?
    /// Opens a link clicked in a subagent's transcript.
    var onOpenSubagentLink: ((URL, String) -> Bool)?
    let rememberedScrollAnchor: () -> String?
    let onRememberScrollAnchor: (String?, Int?, Bool) -> Void
    // Remaining ACPMessageList host inputs (ACPMessageList.swift:5-36),
    // carried through with identical names/types: ACPMessageList's own body
    // passes this struct's init the same arguments its callers build for it.
    let onOpenTranscriptLink: (URL) -> Bool
    let policy: ACPPermissionPolicy?
    let scopeKey: String
    let onUserInputResponse: (UUID, ACPUserInputAction) -> Void
    let onPlanResponse: (JSONRPCID, ACPCursorPlanResponse) -> Void
    let onOpenElicitationURL: (UUID) async -> Bool
    let onDismissElicitationURLWait: (String) -> Void
    let onQueueEdit: (QueuedPrompt) -> Void
    let onQueueForceSend: (UUID) -> Void
    let onQueuePromote: (UUID) -> Void
    let onQueueRemove: (UUID) -> Void
    let onQueueRetry: (UUID) -> Void
    let onQueueReorder: (Int, Int) -> Void
    let onQueueClearAll: () -> Void
    let onRetryContextRecovery: () -> Void
    var reconnectAvailable: Bool = true
    var onReconnect: () -> Void = {}
    let onOpenForkSource: (String) -> Void
    let agentDisplayName: (String) -> String
    var showMinimap: Bool = false
    /// Settings → Chat → "Collapse finished tool calls". See
    /// `ACPToolCallGrouping`.
    var collapsesFinishedToolCalls: Bool = false
    var upstreamReferences: ACPUpstreamReferenceStore? = nil
    var promptCardContext: ACPPromptCardContext? = nil
    var visualAidActions: ACPVisualAidActions = .readOnly
    var openArtifact: ((ACPArtifactReference) -> Void)? = nil
    var failureIncidentActions: ACPFailureIncidentActions = .readOnly
    var delegatedChildActions: ACPDelegatedChildActions?
    /// Opens a plan's file by its path on the session's host.
    var onOpenPlanFile: (String) -> Void = { _ in }
    /// Nil shows no "Reported changes" control.
    var reportedChangesActions: ACPReportedChangesActions? = nil
    /// Height of the invisible tail row that keeps the end of the transcript
    /// clear of the composer stack; see `ACPComposerMetrics.tailSpacerHeight`.
    var composerSpacerHeight: CGFloat = ACPComposerMetrics.restingTailSpacerHeight
    /// Nil shows turn changes cards without captions.
    var turnCaptions: ACPTurnCaptionStore? = nil
    var onOpenTurnDiff: ((ACPTurnDiffTabState) -> Void)?

    /// Ambient theme at the point this representable sits in the SwiftUI
    /// tree. Individual rows are hosted in their own, otherwise-disconnected
    /// `NSHostingView`s (see `ACPTranscriptRowHostingPool`), so SwiftUI's
    /// normal environment inheritance — which would carry `\.theme` down
    /// from `RootView`'s `.environment(\.theme, ...)` for free in the legacy
    /// single-ScrollView tree — does not reach them automatically. Every row
    /// spec re-applies this value explicitly (see `wrapRow`).
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var designScale
    @Environment(\.acpChatBackgroundIsMaterial) private var backgroundIsMaterial

    /// Routes markdown link taps inside message rows back through the host
    /// callback.
    private var openTranscriptURLAction: OpenURLAction {
        OpenURLAction { url in
            onOpenTranscriptLink(url) ? .handled : .systemAction
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MinimapContainerView<ACPTranscriptScrollerView> {
        let scroller = ACPTranscriptScrollerView(frame: .zero)
        context.coordinator.attach(scroller: scroller, host: self)
        return MinimapContainerView(scrollView: scroller)
    }

    func updateNSView(_ nsView: MinimapContainerView<ACPTranscriptScrollerView>, context: Context) {
        context.coordinator.update(host: self)
    }

    @MainActor
    final class Coordinator {
        // The Coordinator is the sole strong owner of both `scroller` and
        // `reconciler`. `reconciler` holds `unowned let scroller`: nothing
        // outside this Coordinator keeps `reconciler` alive (its callback
        // closures capture `self` weakly, never `scroller` directly), so
        // when the Coordinator is deallocated both references are released
        // together and the unowned pointer is never dereferenced after
        // `scroller` is gone. SwiftUI's own strong reference to the NSView
        // it placed in the AppKit hierarchy only extends `scroller`'s
        // lifetime further, which cannot violate the invariant.
        private var scroller: ACPTranscriptScrollerView?
        private var reconciler: ACPTranscriptScrollerReconciler?
        private let tiling = ACPTranscriptTilingController()
        private let pool = ACPTranscriptRowHostingPool()
        private var host: ACPTranscriptScroller?
        private var didRestoreInitialPosition = false
        /// Whether the most recently built spec list contained at least one
        /// non-synthetic (message) row id — i.e. an id not prefixed `__`.
        /// See `restoreInitialPositionIfNeeded`'s doc comment.
        private var hasNonSyntheticRow = false
        /// Set when a head step has been requested and cleared by the next
        /// `update(host:)`. See `handleScroll`'s head-step block.
        private var pendingHeadStep = false
        /// Global message index selected by a logical scrollbar release that
        /// still lies in tail-first hydration's unmaterialized prefix.
        private var pendingLogicalTargetGlobalIndex: Int?
        /// Stable id to align at the viewport top after its bounded window
        /// has been reconciled into the AppKit tiling map.
        private var pendingLogicalTargetId: String?
        private var pendingMinimapRowFraction: CGFloat = 0
        private var minimapGestureRange: (count: Int, proportion: CGFloat, layout: ACPTranscriptMinimapLayout?)?
        private var isPendingLogicalResolutionScheduled = false
        private let scrollSettleTimer: DebounceTimer
        /// Memoizes the window-sliced row list + its id → message-index
        /// lookup, keyed on (messages generation, window bounds) — the same
        /// cache the legacy list uses. `rememberCurrentAnchor` runs on every
        /// non-programmatic scroll tick while browsing history, i.e. at
        /// display refresh rate over a window that can hold thousands of
        /// rows; rebuilding that array per tick just to map one anchor id to
        /// its message index is O(window) work in exactly the state where
        /// scrolling must stay smooth.
        private let visibleRowsCache = ACPVisibleRowsCache()
        private let foldFacts = ACPTranscriptFoldFacts()
        /// The rows the reconciler last received.
        private var lastRenderRows: [ACPTranscriptRenderRow] = []
        /// Persists tool-call bundle expand state by member id across a
        /// group's row id changing (see `ACPToolCallGroupExpansionSeeds`).
        /// Lives for the Coordinator's lifetime, i.e. as long as this chat
        /// tab's transcript stays mounted.
        private let toolCallGroupExpansionSeeds = ACPToolCallGroupExpansionSeeds()
        /// Which tool calls and thoughts are expanded, so an expanded row
        /// stays SwiftUI and a collapsed one can be drawn natively.
        let rowExpansionStore = ACPTranscriptRowExpansionStore()
        /// Whether eligible rows draw natively; the flag, unless a test sets it.
        var nativeRowsEnabled = ACPTranscriptNativeRows.isEnabled
        private var hasPendingDeferredUpdate = false
        /// VoiceOver toggles message-action visibility. Full Keyboard Access
        /// has no notification, so it is read at each rebuild instead.
        private var voiceOverObservation: NSKeyValueObservation?
        /// Full Keyboard Access posts nothing when it changes, so it is
        /// re-read when the app becomes active, as `AssistiveTechnologyStatus` does.
        private var appActivationObserver: (any NSObjectProtocol)?
        private var lastShowsActionsPermanently = false
        private var minimapRenderer: ACPTranscriptMinimap?
        private var pendingMinimapUpdate: DispatchWorkItem?

        init() {
            scrollSettleTimer = DebounceTimer(
                interval: ACPTranscriptScrollerReconciler.userScrollSuppressionWindow
            )
            scrollSettleTimer.onFire = { [weak self] in
                self?.settleUserScroll()
            }
        }

        func attach(scroller: ACPTranscriptScrollerView, host: ACPTranscriptScroller) {
            self.scroller = scroller
            let reconciler = ACPTranscriptScrollerReconciler(
                tiling: tiling, pool: pool, scroller: scroller
            )
            reconciler.resolveStaleRowId = { [weak self] staleId in
                guard let self, let host = self.host else { return nil }
                guard let resolution = Self.resolveStaleRowId(
                    staleId, lookup: self.currentRowLookup(host: host),
                    groupingEnabled: host.collapsesFinishedToolCalls
                ) else { return nil }
                return (resolution.rowId, resolution.assumeHeadGrowth)
            }
            // A bundle's expanded flag lives in its row token, so a toggle
            // must produce a fresh spec list to take effect on screen.
            toolCallGroupExpansionSeeds.onChange = { [weak self] in
                guard let self, let host = self.host else { return }
                self.update(host: host)
            }
            // Same for a tool call or thought: its expanded flag decides
            // between the native row and the expanded SwiftUI card. That
            // swap removes the view whose click, accessibility press, or
            // button action is still on the stack, so it waits for the next
            // main-actor turn; toggles before then share one update.
            rowExpansionStore.onChange = { [weak self] in
                self?.scheduleDeferredUpdate()
            }
            voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.new]) { [weak self] _, _ in
                // Deferred like the expansion store: KVO can fire mid-update.
                Task { @MainActor [weak self] in
                    guard let self, let host = self.host else { return }
                    self.update(host: host)
                }
            }
            appActivationObserver = NotificationCenter.default.addMainActorObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil
            ) { [weak self] in
                guard let self, let host = self.host,
                      Self.systemShowsActionsPermanently() != self.lastShowsActionsPermanently
                else { return }
                self.update(host: host)
            }
            self.reconciler = reconciler
            scroller.onScroll = { [weak self] previousY, newY, viewportH, contentH, isProgrammatic in
                self?.handleScroll(
                    previousY: previousY, newY: newY,
                    viewportHeight: viewportH, contentHeight: contentH,
                    isProgrammatic: isProgrammatic
                )
            }
            scroller.onContentWidthChange = { [weak self] in
                self?.reconcileForContentWidthChange()
            }
            scroller.onViewportHeightChange = { [weak self] in
                self?.reconcileForViewportHeightChange()
            }
            scroller.onLogicalScrollCommit = { [weak self] value in
                self?.commitLogicalScroll(value: value)
            }
            scroller.minimap.onNavigate = { [weak self] value in
                self?.commitMinimapScroll(value: value)
            }
            scroller.minimap.onNavigationStart = { [weak self] in
                guard let self, let host = self.host, let scroller = self.scroller else { return }
                self.minimapGestureRange = (host.transcript.logicalMessageCount, scroller.minimap.proportion, self.minimapRenderer?.layout)
            }
            scroller.minimap.onNavigationEnd = { [weak self] in
                guard let self else { return }
                self.minimapGestureRange = nil
                self.updateMinimap()
                self.syncMinimapViewport()
            }
            update(host: host)
        }

        /// Re-runs `update(host:)` against the retained host when the
        /// scroller's own AppKit layout pass reports a content-width change
        /// with no accompanying SwiftUI model update — see
        /// `ACPTranscriptScrollerView.onContentWidthChange`'s doc comment.
        /// This closes the gap where `attach()`'s first `update(host:)`
        /// always runs at `contentWidth == 0` (the scroller starts at
        /// `frame: .zero`), which `reconciler.apply` defers on: without
        /// this, a fully hydrated but otherwise idle transcript could stay
        /// empty until some UNRELATED SwiftUI update happened to call
        /// `updateNSView` again. The same gap could also leave row
        /// measurements stale after a resize with no model update.
        ///
        /// Guarded by `reconciler.isApplyingSpecs`, which is true for the
        /// ENTIRE duration of `apply()` — every mutation it makes (document
        /// height, prepend/removal offset compensation, and the per-row
        /// `addSubview`/`.frame` assignments `layoutMountedRows()` performs
        /// while mounting rows) is covered, not just the scroller's own
        /// programmatic scroll/height adjustments (`performProgrammatic`'s
        /// narrower `programmaticAdjustmentDepth`, which only brackets
        /// `setScrollY`/`setDocumentHeight`/`applyPrepend`). If any of
        /// `apply()`'s mutations were to re-trigger AppKit's layout pass on
        /// the scroll view itself, the reentrant call would land here
        /// mid-`apply()`, before `orderedIds`/`specsById` finish being
        /// rewritten — recursing into `update(host:)` at that point would
        /// call `apply()` again against inconsistent reconciler state.
        /// `isApplyingSpecs` is therefore the guard that matters here, not
        /// the scroller's programmatic-adjustment counter (which doesn't
        /// span the whole call and so wouldn't catch a layout storm
        /// triggered by the row-mounting mutations specifically).
        ///
        /// In practice `ACPTranscriptScrollerView.setFrameSize` only marks
        /// `needsLayout` when the SCROLL VIEW's own outer frame changes —
        /// `apply()`'s mutations only ever touch the document view's frame
        /// and its row subviews, several levels down, which does not bubble
        /// `needsLayout` back up in this plain (non-Auto-Layout) view tree —
        /// so this reentrant path is not expected to fire under normal
        /// (overlay-scroller) conditions. The guard exists to make that
        /// true by construction rather than by accident of AppKit's
        /// internals, and covers even a legacy (non-overlay) scroller style
        /// where showing/hiding the vertical scroller in response to a
        /// document-height change could, in principle, force a width
        /// recompute.
        private func reconcileForContentWidthChange() {
            guard let host, let reconciler, !reconciler.isApplyingSpecs else { return }
            update(host: host)
        }

        /// Re-runs the reconciler's mount/relayout pass — NOT a full
        /// `update(host:)` — when the scroller's own AppKit layout pass
        /// reports a viewport-HEIGHT change with no accompanying width
        /// change; see `ACPTranscriptScrollerView.onViewportHeightChange`'s
        /// doc comment for why the scroller only fires this hook on a
        /// height-only change.
        ///
        /// This is deliberately the cheap response, unlike
        /// `reconcileForContentWidthChange`: the mount band
        /// (`ACPTranscriptScrollerReconciler.performLayoutPass`) is derived
        /// from `scroller.viewportHeight`, so growing or shrinking the
        /// window without a width change reveals or hides mountable rows
        /// that nothing else would recompute — but a height change never
        /// invalidates any row's MEASURED content (nothing reflows
        /// vertically because the viewport got taller or shorter). Routing
        /// this through `update(host:)`/`reconciler.apply` instead would
        /// rebuild the whole row-spec list and re-run the (cheap but O(n))
        /// unchanged-token diff on every vertical resize tick — exactly the
        /// per-tick cost the width-settle debounce exists to keep off of
        /// live resizes, just for the wrong dimension.
        ///
        /// Guarded by `reconciler.isApplyingSpecs` for the same reason
        /// `reconcileForContentWidthChange` is: it spans the ENTIRE
        /// `apply()` call, including the row-mounting mutations
        /// `layoutMountedRows()` itself performs, whereas the scroller's own
        /// `programmaticAdjustmentDepth` only brackets its narrower
        /// scroll/height primitives (see `reconcileForContentWidthChange`'s
        /// doc comment for the full argument).
        private func reconcileForViewportHeightChange() {
            guard let reconciler, !reconciler.isApplyingSpecs else { return }
            // Re-tiling alone is not enough while following the tail. A
            // height-only resize leaves `contentHeight` untouched but moves
            // the maximum legal offset: shrinking the viewport pushes the
            // bottom further down, so the unchanged `scrollY` stays legal
            // while no longer sitting at the end. Without this the newest
            // content drifts below the viewport, with tail-follow still
            // reporting true, until some unrelated model update calls
            // `apply()` and re-pins as a side effect. The legacy path's
            // height-change handler scrolls to the tail for the same reason.
            if reconciler.followsTail {
                scroller?.scrollToBottom()
            }
            reconciler.layoutMountedRows()
            syncLogicalScrollerMetrics()
        }

        /// Rebuilds the specs on the next main-actor turn; requests before
        /// then share one update.
        private func scheduleDeferredUpdate() {
            guard !hasPendingDeferredUpdate else { return }
            hasPendingDeferredUpdate = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasPendingDeferredUpdate = false
                guard let host = self.host else { return }
                self.update(host: host)
            }
        }

        func update(host: ACPTranscriptScroller) {
            self.host = host
            schedulePendingLogicalTargetResolutionIfPossible()
            // Re-apply unconditionally: `reconciler.apply` itself early-
            // returns and records nothing for a non-positive width (host
            // view not yet laid out), so skipping this call based on any
            // "already applied" memo would leave the transcript permanently
            // empty once a real width does arrive.
            guard let reconciler, let scroller else { return }
            scroller.minimapPreferred = host.showMinimap
            updateMinimap()
            let contentWidth = scroller.contentView.bounds.width
            let renderRows = currentRenderRows(host: host)
            lastRenderRows = renderRows
            let specs = Self.rowSpecs(
                host: host,
                availableRowContentWidth: Self.availableRowContentWidth(
                    contentViewWidth: contentWidth,
                    contentMaxWidth: host.contentMaxWidth
                ),
                availableTrailingGutterWidth: Self.availableTrailingGutterWidth(
                    contentViewWidth: contentWidth,
                    contentMaxWidth: host.contentMaxWidth
                ),
                expansionSeeds: toolCallGroupExpansionSeeds,
                rowExpansionStore: rowExpansionStore,
                // Same memoized fold the scroll-anchor and minimap lookups
                // read, so a width-only or expand-toggle update doesn't
                // re-slice and re-fold the whole window.
                renderRows: renderRows,
                nativeRowsEnabled: nativeRowsEnabled,
                showsActionsPermanently: currentShowsActionsPermanently(),
                // A native agent row whose growing text it can no longer draw.
                requestRespec: { [weak self] in self?.scheduleDeferredUpdate() },
                revealDelegation: { [weak self] in self?.revealDelegation($0) }
            )
            hasNonSyntheticRow = specs.contains {
                !$0.id.hasPrefix(ACPTranscriptScrollerReconciler.syntheticIdPrefix)
            }
            reconciler.apply(
                specs: specs,
                contentWidth: contentWidth,
                followsTail: host.session.followsTranscriptTail
            )
            // This update carries whatever `visibleHead` currently is, so a
            // head step requested since the last one has now been applied
            // (or, at width 0, will be re-requested by the next scroll tick).
            pendingHeadStep = false
            restoreInitialPositionIfNeeded()
            alignPendingLogicalTargetIfPossible()
            syncLogicalScrollerMetrics()
        }

        // MARK: row specs

        private func updateMinimap() {
            guard let host, let scroller else { return }
            guard host.showMinimap, scroller.showsMinimap else {
                minimapGestureRange = nil
                pendingMinimapUpdate?.cancel()
                pendingMinimapUpdate = nil
                minimapRenderer = nil
                scroller.minimap.update(drawing: MinimapDrawing())
                return
            }
            scroller.minimap.backgroundColor = host.backgroundIsMaterial ? .clear : NSColor(host.theme.color("bg-1"))
            scroller.minimap.indicatorColor = NSColor(host.theme.color("fg-muted"))
            // Keep the drawing and its navigation scale fixed throughout a drag.
            guard minimapGestureRange == nil else { return }
            if let minimapRenderer, !minimapRenderer.needsUpdate(transcript: host.transcript, theme: host.theme) { return }
            if minimapRenderer == nil {
                refreshMinimapDrawing()
                return
            }
            // Tool content replacements bump messagesGeneration too. Coalesce these
            // bursts so a running tool cannot rebuild the map on every update.
            guard pendingMinimapUpdate == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingMinimapUpdate = nil
                self.refreshMinimapDrawing()
            }
            pendingMinimapUpdate = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }

        private func refreshMinimapDrawing() {
            guard let host, host.showMinimap, let scroller, scroller.showsMinimap,
                  minimapGestureRange == nil else { return }
            if let minimapRenderer, !minimapRenderer.needsUpdate(transcript: host.transcript, theme: host.theme) { return }
            // Keep the cached map during a scroll gesture, including momentum.
            // Its viewport indicator still updates on every scroll tick.
            if minimapRenderer != nil, scroller.isUserScrollActive {
                updateMinimap()
                return
            }
            if minimapRenderer == nil { minimapRenderer = ACPTranscriptMinimap() }
            if let drawing = minimapRenderer?.drawing(transcript: host.transcript, theme: host.theme) {
                scroller.minimap.update(drawing: drawing)
            }
            syncMinimapViewport()
        }

        /// Wraps a row's content with the layout and environment values that
        /// would otherwise reach it "for free" as a child of a single shared
        /// `VStack`. In that shape, `.frame(maxWidth: contentMaxWidth,
        /// alignment: .leading).padding(.horizontal: 28 +
        /// laneWidth).frame(maxWidth: .infinity, alignment: .center)` sits
        /// on the whole stack, constraining every child — including synthetic
        /// rows — into one centered content column. `\.theme` and
        /// `\.openURL` are likewise set once at that same root. Each row
        /// here is instead hosted in its own,
        /// independently-created `NSHostingView` (see
        /// `ACPTranscriptRowHostingPool`), which SwiftUI's layout/environment
        /// propagation does not reach automatically — so both the column
        /// framing and the environment values must be re-applied per row.
        private static func wrapRow<Content: View>(
            host: ACPTranscriptScroller,
            breaksOut: Bool = false,
            @ViewBuilder _ content: () -> Content
        ) -> AnyView {
            AnyView(
                ACPTranscriptColumnLayout(readingMax: host.contentMaxWidth, role: breaksOut ? .breakout : .reading) {
                    content()
                        .environment(\.acpMarkdownProseMaxWidth, breaksOut ? host.contentMaxWidth : nil)
                }
                    .environment(\.theme, host.theme)
                    .environment(\.designScale, host.designScale)
                    .environment(\.openURL, host.openTranscriptURLAction)
                    .environment(\.acpUpstreamReferenceStore, host.upstreamReferences)
                    .environment(\.acpPromptCardContext, host.promptCardContext)
            )
        }

        /// Folds `host.theme` and `host.contentMaxWidth` into an equality
        /// token so a live theme switch or column-width change forces every
        /// mounted row to rebuild — and thus re-run `wrapRow`'s
        /// `.environment(\.theme, host.theme)` and `.frame(maxWidth:
        /// host.contentMaxWidth, ...)` with the NEW values — instead of
        /// leaving already-mounted rows on the old palette/width until some
        /// other part of their content happens to change. `wrapRow` bakes
        /// both values into the built view at construction time for EVERY
        /// row that goes through it (every synthetic spec below, plus
        /// message rows); without this, `ACPTranscriptRowHostingPool.view(
        /// for:)` only rebuilds a row when its token changes, so a bare
        /// theme switch or window resize (no other content change) would
        /// never be observed by already-mounted rows. Message rows already
        /// fold `contentMaxWidth` a second time via `equalityKey`'s own
        /// field — harmless duplication, not a correctness issue.
        /// `host.typography` is deliberately NOT folded in here: unlike
        /// `contentMaxWidth`, `wrapRow` never reads it, and most synthetic
        /// rows below never capture it either, so folding it generically
        /// would rebuild rows that don't use it on every typography change.
        /// Specs whose build closures do capture it (the queue row) fold
        /// it into their own token explicitly instead.
        private static func token<T: Equatable>(_ base: T, host: ACPTranscriptScroller) -> ACPRowEqualityToken {
            ACPRowEqualityToken(ThemedToken(theme: host.theme, designScale: host.designScale, contentMaxWidth: host.contentMaxWidth, base: base))
        }

        private struct ThemedToken<Base: Equatable>: Equatable {
            let theme: Theme
            let designScale: DesignScale
            let contentMaxWidth: CGFloat
            let base: Base
        }

        /// See the queue-bubble spec below: folds the rendering/behavior
        /// inputs its build closure captures beyond what `token(_:host:)`
        /// already covers generically (theme, contentMaxWidth).
        private struct QueueBubbleTokenInputs: Equatable {
            let item: QueuedPrompt
            let idx: Int
            let typography: ACPChatTypography
            let position: Int
            let moveUpTarget: Int?
            let moveDownTarget: Int?
            let canMoveUp: Bool
            let canMoveDown: Bool
            let isHeldByUsageLimit: Bool
        }

        /// The pending approval card's inputs: the request plus the row's
        /// diffs it previews when the request carries none (Codex).
        private struct PendingPermissionTokenInputs: Equatable {
            let pending: ACPSession.PendingPermission
            let rowDiffs: [ACPToolCallDiff]?
            let worktreeRoot: String?
            /// A plan review refreshes when its file is read, its plan is
            /// revised, the context resets or its turn ends.
            var planReviewFile: ACPPlanFileReadResult?
            var planRevision: Int?
            var contextResetCount = 0
            var foregroundTurnActive = false
        }

        private struct ConnectionRecoveryTokenInputs: Equatable {
            let state: ACPConnectionRecoveryState
            let agentState: ACPSession.AgentState
            let startedAt: Date?
            let queuedMessageCount: Int
            let uncertainQueuedMessageCount: Int
            let reconnectAvailable: Bool
            let restartInProgress: Bool
        }

        private struct StalledConnectionTokenInputs: Equatable {
            let startedAt: Date?
            let reconnectAvailable: Bool
            let restartInProgress: Bool
        }

        /// Message rows from the render window + synthetic tail rows, in the
        /// same order the legacy VStack rendered them.
        ///
        /// `renderRows` lets the coordinator hand in its memoized fold (see
        /// `currentRenderRows`); when nil, the rows are computed fresh — the
        /// same result either way, so callers without a cache (tests, the
        /// static helpers) can omit it.
        static func rowSpecs(
            host: ACPTranscriptScroller,
            availableRowContentWidth: CGFloat? = nil,
            availableTrailingGutterWidth: CGFloat? = nil,
            expansionSeeds: ACPToolCallGroupExpansionSeeds = ACPToolCallGroupExpansionSeeds(),
            rowExpansionStore: ACPTranscriptRowExpansionStore = ACPTranscriptRowExpansionStore(),
            renderRows: [ACPTranscriptRenderRow]? = nil,
            nativeRowsEnabled: Bool = ACPTranscriptNativeRows.isEnabled,
            showsActionsPermanently: Bool = Coordinator.systemShowsActionsPermanently(),
            requestRespec: @escaping @MainActor () -> Void = {},
            revealDelegation: ((ACPDelegationNavigationTarget) -> Void)? = nil
        ) -> [ACPTranscriptRowSpec] {
            let transcript = host.transcript
            var specs: [ACPTranscriptRowSpec] = []
            let availableRowContentWidth = availableRowContentWidth ?? host.contentMaxWidth
            let availableTrailingGutterWidth = availableTrailingGutterWidth ?? .infinity

            if transcript.isBackfillingOlderMessages || transcript.visibleHead > 0 {
                specs.append(ACPTranscriptRowSpec(
                    id: "__top_pagination__",
                    equalityToken: token(transcript.isBackfillingOlderMessages, host: host),
                    build: {
                        wrapRow(host: host) {
                            Spinner(lineWidth: 1.5)
                                .frame(width: 14, height: 14)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .opacity(transcript.isBackfillingOlderMessages ? 1 : 0)
                        }
                    }
                ))
            }

            // The fallback must fold with the SAME expansion state the
            // header specs below read, or a caller that passes only
            // `expansionSeeds` gets headers rendering expanded with
            // no member rows behind them.
            let rows = renderRows ?? Self.renderRows(host: host, expansionSeeds: expansionSeeds)
            let fork = Self.readyFork(host: host)
            let forkBoundaryIndex = fork.map { $0.inheritedMessageCount - 1 }
            var forkDividerEmitted = false
            // Read once: each `@Published` read goes through the property
            // wrapper, and this loop visits every row in the window.
            let snapshot = RowSnapshot(
                host: host, showsActionsPermanently: showsActionsPermanently, requestRespec: requestRespec
            )
            let messages = snapshot.messages
            let isTurnActive = transcript.streamingState != .idle
            let latestUserIndex = transcript.latestUserMessageIndex ?? 0
            for renderRow in rows {
                // The divider normally follows its boundary row (below). But
                // when the boundary message never becomes a row — a `.plan`,
                // or a replayed duplicate deduped away — no row's last index
                // equals the boundary, so the after-row emission never
                // fires. Emit it here instead, ahead of the first row that
                // starts past the boundary, so the divider still separates
                // inherited from post-fork content.
                if let fork, let boundary = forkBoundaryIndex, !forkDividerEmitted,
                   Self.firstIndex(of: renderRow) > boundary {
                    specs.append(Self.forkDividerSpec(host: host, fork: fork))
                    forkDividerEmitted = true
                }
                // Decided before the spec so a row that stays live (active
                // turn, running tool) never pays the native eligibility parse:
                // it keeps streaming into its SwiftUI graph.
                let isActiveTurnRow = isTurnActive && Self.firstIndex(of: renderRow) >= latestUserIndex
                let parks = !isActiveTurnRow && !Self.hasLiveTool(in: renderRow, messages: messages, host: host)
                let mayBeNative = nativeRowsEnabled && parks
                let lastIndex: Int
                switch renderRow {
                case .message(let row):
                    guard let spec = Self.messageRowSpec(
                        host: host, snapshot: snapshot, row: row, inToolCallGroup: false,
                        rowExpansionStore: rowExpansionStore,
                        revealDelegation: revealDelegation,
                        mayBeNative: mayBeNative,
                        availableRowContentWidth: availableRowContentWidth,
                        availableTrailingGutterWidth: availableTrailingGutterWidth
                    ) else { continue }
                    specs.append(spec)
                    lastIndex = row.index
                case .toolCallGroupMember(let row, _):
                    guard let spec = Self.messageRowSpec(
                        host: host, snapshot: snapshot, row: row, inToolCallGroup: true,
                        rowExpansionStore: rowExpansionStore,
                        revealDelegation: revealDelegation,
                        mayBeNative: mayBeNative,
                        availableRowContentWidth: availableRowContentWidth,
                        availableTrailingGutterWidth: availableTrailingGutterWidth
                    ) else { continue }
                    specs.append(spec)
                    lastIndex = row.index
                case .toolCallGroup(let group), .toolCallGroupHeader(let group):
                    specs.append(Self.toolCallGroupHeaderSpec(
                        host: host, messages: messages, group: group, expansionSeeds: expansionSeeds,
                        mayBeNative: mayBeNative
                    ))
                    if case .toolCallGroup = renderRow {
                        // A collapsed bundle stands in for every member, so
                        // the fork divider following it clears the whole run.
                        lastIndex = group.members[group.members.count - 1].index
                    } else {
                        // An EXPANDED header is followed by its own member
                        // rows, which carry the real indices. Reporting any
                        // member's index here would let the divider land
                        // between the header and its first card; the last
                        // member row emits it at the right place instead.
                        lastIndex = .min
                    }
                }
                if !parks { specs[specs.count - 1].parksWhenReleased = false }
                // A parked graph would keep the visual's web page and its process alive.
                if case .message(let row) = renderRow,
                   messages.indices.contains(row.index),
                   case .visualAid = messages[row.index] {
                    specs[specs.count - 1].parksWhenReleased = false
                }
                // The card's context is not in the row's token: a card back from the
                // park with an equal token would keep what it read before it left.
                if case .message(let row) = renderRow,
                   messages.indices.contains(row.index),
                   case .failureIncident = messages[row.index] {
                    specs[specs.count - 1].parksWhenReleased = false
                }
                // A finished turn's file changes follow its answer.
                if case .message(let row) = renderRow,
                   let changes = ACPTurnChanges.forAnswer(
                       at: row.index, in: messages, isTurnActive: isTurnActive,
                       worktreeRoot: host.trustedImageRoot?.path) {
                    specs.append(Self.turnChangesSpec(
                        host: host, answer: row, changes: changes, messages: messages))
                }
                // Fork divider follows its boundary row, as in the legacy list.
                // Grouping breaks a run at that boundary (`groupingOptions`), so
                // a bundle can end exactly there but never straddle it.
                if let fork, !forkDividerEmitted, lastIndex == forkBoundaryIndex {
                    specs.append(Self.forkDividerSpec(host: host, fork: fork))
                    forkDividerEmitted = true
                }
            }

            specs.append(contentsOf: Self.syntheticTailSpecs(host: host))
            return specs
        }

        private static func firstIndex(of renderRow: ACPTranscriptRenderRow) -> Int {
            switch renderRow {
            case .message(let row), .toolCallGroupMember(let row, _): row.index
            case .toolCallGroup(let group), .toolCallGroupHeader(let group): group.members[0].index
            }
        }

        private static func hasLiveTool(
            in renderRow: ACPTranscriptRenderRow, messages: [ACPMessage], host: ACPTranscriptScroller
        ) -> Bool {
            let indices: [Int] = switch renderRow {
            case .message(let row), .toolCallGroupMember(let row, _): [row.index]
            case .toolCallGroup(let group), .toolCallGroupHeader(let group): group.members.map(\.index)
            }
            return indices.contains { index in
                // A memoized fold can name rows past a shrunken transcript.
                guard messages.indices.contains(index), case .toolCall(let call) = messages[index] else { return false }
                return call.status == "pending" || call.status == "in_progress" || call.terminalIds.contains { id in
                    guard let terminal = host.session.terminalHost.terminal(id: id) else { return false }
                    return !terminal.released && terminal.exitStatus == nil
                }
            }
        }

        /// Transcript state every message row's key reads, captured once per
        /// spec rebuild instead of once per row.
        private struct RowSnapshot {
            let messages: [ACPMessage]
            let liveNarrationIndex: Int?
            let canFork: (Int) -> Bool
            /// VoiceOver or Full Keyboard Access: message actions stay visible.
            let showsActionsPermanently: Bool
            let requestRespec: @MainActor () -> Void

            @MainActor
            init(host: ACPTranscriptScroller, showsActionsPermanently: Bool, requestRespec: @escaping @MainActor () -> Void) {
                self.showsActionsPermanently = showsActionsPermanently
                self.requestRespec = requestRespec
                let transcript = host.transcript
                messages = transcript.messages
                liveNarrationIndex = ACPNarrationLiveness.liveIndex(
                    messages: messages,
                    isStreaming: transcript.streamingState == .streaming,
                    lastContentTouchIndex: transcript.lastContentTouchIndex
                )
                canFork = host.session.forkEligibility()
            }
        }

        /// One transcript message as its own row. `inToolCallGroup` marks it
        /// as a member of an expanded bundle, which only changes the
        /// decoration (the shared accent lane) — the row id, token inputs
        /// and card content are identical either way, which is exactly why
        /// expanding or collapsing a bundle never disturbs a member's
        /// identity.
        private static func messageRowSpec(
            host: ACPTranscriptScroller,
            snapshot: RowSnapshot,
            row: ACPTranscriptVisibleRow,
            inToolCallGroup: Bool,
            rowExpansionStore: ACPTranscriptRowExpansionStore,
            revealDelegation: ((ACPDelegationNavigationTarget) -> Void)?,
            mayBeNative: Bool,
            availableRowContentWidth: CGFloat,
            availableTrailingGutterWidth: CGFloat
        ) -> ACPTranscriptRowSpec? {
            guard snapshot.messages.indices.contains(row.index) else { return nil }
            let message = snapshot.messages[row.index]
            let expansion = Self.rowExpansion(of: message, stableId: row.stableId, store: rowExpansionStore)
            let delegationAction = revealDelegation == nil ? nil : Self.rootDelegationAction(host: host, message: message)
            let reportedChanges = Self.reportedChanges(host: host, message: message)
            let workflowCard = ACPBackgroundTaskPresentation.workflowCard(
                for: message, in: host.session.backgroundTasks)
            // `mayBeNative` is false for any row that stays live. A native row
            // has no room for the delegation button or a workflow's agents.
            let nativeContent = mayBeNative && delegationAction == nil && workflowCard == nil
                ? ACPTranscriptNativeRows.content(
                for: message,
                isLive: snapshot.liveNarrationIndex == row.index,
                isCommentary: ACPTranscriptRowContent.presentationPhase(of: message) == .commentary,
                isExpanded: expansion?.isExpanded ?? false,
                createdAt: host.transcript.createdAt(forStableId: row.stableId),
                reportedChangesTitle: reportedChanges?.title
            ) : nil
            let rowToken = token(
                MessageRowTokenInputs(
                    key: Self.messageRowKey(
                        host: host, snapshot: snapshot, row: row, message: message,
                        availableRowContentWidth: availableRowContentWidth,
                        availableTrailingGutterWidth: availableTrailingGutterWidth,
                        delegationAction: delegationAction
                    ),
                    inToolCallGroup: inToolCallGroup,
                    canCancelSubagent: host.onCancelSubagent != nil,
                    isExpanded: expansion?.isExpanded ?? false,
                    showsActionsPermanently: snapshot.showsActionsPermanently && Self.hasActionsMenu(message),
                    isNative: nativeContent != nil,
                    reportedChangesTitle: reportedChanges?.title,
                    workflowCard: workflowCard
                ),
                host: host
            )
            var spec = ACPTranscriptRowSpec(
                id: row.stableId,
                equalityToken: rowToken,
                build: {
                    wrapRow(host: host, breaksOut: Self.breaksOut(message, isExpanded: expansion?.isExpanded ?? false)) {
                        let card = Self.messageRow(
                            host: host,
                            row: row,
                            message: message,
                            availableRowContentWidth: availableRowContentWidth,
                            availableTrailingGutterWidth: availableTrailingGutterWidth,
                            isExpanded: expansion?.isExpanded ?? false,
                            onExpandedChange: expansion?.setExpanded,
                            onRevealDelegation: revealDelegation,
                            delegationAction: delegationAction,
                            reportedChanges: reportedChanges,
                            workflowCard: workflowCard
                        )
                        if inToolCallGroup {
                            ACPToolCallGroupMemberRow { card }
                        } else {
                            card
                        }
                    }
                }
            )
            if let content = nativeContent {
                spec.native = ACPTranscriptNativeRows.row(
                    content, contentMaxWidth: host.contentMaxWidth, inToolCallGroup: inToolCallGroup,
                    theme: host.theme, typography: host.typography, scale: host.designScale,
                    actions: nativeActions(
                        host: host, snapshot: snapshot, row: row, message: message,
                        toggleExpanded: expansion?.setExpanded,
                        reportedChanges: reportedChanges
                    ),
                    source: Self.followedText(of: message)
                )
            }
            return spec
        }

        /// The row's "Reported changes" control; nil for rows on a surface without its actions.
        private static func reportedChanges(host: ACPTranscriptScroller, message: ACPMessage) -> ACPReportedChangesPresentation? {
            guard host.reportedChangesActions != nil, case .user(_, _, _, let attachments, _, _) = message else { return nil }
            return host.session.reportedChangesPresentation(attachments: attachments)
        }

        /// A tool call's, thought's or prompt card's expanded flag and its setter; nil for
        /// rows that do not expand.
        private static func rowExpansion(
            of message: ACPMessage, stableId: String, store: ACPTranscriptRowExpansionStore
        ) -> (isExpanded: Bool, setExpanded: (Bool) -> Void)? {
            switch message {
            case .toolCall, .thought, .questionAnswer:
                (store.expanded.contains(stableId), { store.setExpanded($0, stableID: stableId) })
            case .user(_, _, _, _, let source, _) where ACPPromptCard.resolved(for: source) != nil:
                (store.expanded.contains(stableId), { store.setExpanded($0, stableID: stableId) })
            default:
                nil
            }
        }

        private func currentShowsActionsPermanently() -> Bool {
            lastShowsActionsPermanently = Self.systemShowsActionsPermanently()
            return lastShowsActionsPermanently
        }

        isolated deinit {
            if let appActivationObserver { NotificationCenter.default.removeObserver(appActivationObserver) }
        }

        static func systemShowsActionsPermanently() -> Bool {
            NSWorkspace.shared.isVoiceOverEnabled || NSApp.isFullKeyboardAccessEnabled
        }

        /// The same route as `openTranscriptURLAction`, with the system
        /// opener as the fallback the SwiftUI `.systemAction` provides.
        private static func openLink(host: ACPTranscriptScroller, _ url: URL) {
            if !host.onOpenTranscriptLink(url) { NSWorkspace.shared.open(url) }
        }

        /// Native-row actions mirroring what `ACPTranscriptRowContent` hands
        /// `ACPMessageGutter`. Only user and agent rows have a menu.
        private static func nativeActions(
            host: ACPTranscriptScroller,
            snapshot: RowSnapshot,
            row: ACPTranscriptVisibleRow,
            message: ACPMessage,
            toggleExpanded: ((Bool) -> Void)?,
            reportedChanges: ACPReportedChangesPresentation?
        ) -> ACPTranscriptNativeRows.Actions {
            var menu: ACPMessageActionsMenu.Input?
            let kind: ACPForkMessageBoundary.Kind?
            let markdown: (() -> String)?
            var checkpointID: CheckpointID?
            switch message {
            case .user(_, _, let text, _, _, _):
                kind = .user
                markdown = { text }
                checkpointID = ACPTranscriptRowContent.checkpointID(in: message)
            case .agent(_, _, let buffer):
                kind = .agent
                markdown = { buffer.value }
            default:
                kind = nil
                markdown = nil
            }
            if let kind, let markdown {
                let forkTargets = host.forkTargets
                let boundary = ACPMessageForkMenuPolicy.showsForkAction(
                    messageKind: message.kind,
                    isEligible: snapshot.canFork(row.index),
                    targetCount: forkTargets.count
                ) ? ACPForkMessageBoundary(stableID: row.stableId, kind: kind) : nil
                menu = .init(
                    markdown: markdown,
                    createdAt: host.transcript.createdAt(forStableId: row.stableId),
                    checkpointID: checkpointID,
                    forkBoundary: boundary,
                    forkTargets: forkTargets,
                    onQuote: host.onQuote,
                    onFork: host.onFork,
                    onRestoreCheckpoint: host.onRestoreCheckpoint,
                    messageMenuItems: host.menuItems(for: message)
                )
            }
            return .init(
                menu: menu,
                toggleExpanded: toggleExpanded,
                openURL: { url in openLink(host: host, url) },
                showsActionsPermanently: snapshot.showsActionsPermanently,
                requestRespec: snapshot.requestRespec,
                quote: host.onQuote,
                reportedChanges: host.reportedChangesActions.flatMap { actions in
                    reportedChanges.map { .init(presentation: $0, actions: actions) }
                }
            )
        }

        private static func followedText(of message: ACPMessage) -> StreamingText? {
            switch message {
            case .agent(_, _, let buffer), .thought(_, _, let buffer): buffer
            default: nil
            }
        }

        private struct MessageRowTokenInputs: Equatable {
            let key: ACPTranscriptRowContent.EqualityKey
            /// Part of the token so a row that moves into or out of a
            /// bundle re-renders with (or without) the accent lane.
            let inToolCallGroup: Bool
            /// Whether this host can cancel a subagent. The key above
            /// covers the message, not the callbacks, so a mirror taking
            /// over a session with a running child would otherwise keep
            /// its mounted row — and its hidden Cancel — until some
            /// unrelated field of that message happened to change.
            let canCancelSubagent: Bool
            /// A tool call or thought the user expanded: a toggle swaps
            /// between the native row and the expanded SwiftUI card.
            let isExpanded: Bool
            /// Assistive tech keeps the actions button visible on rows that
            /// have a menu; a change must reconfigure mounted rows.
            let showsActionsPermanently: Bool
            /// Which renderer the row uses. A row that stops being live (its
            /// turn ended) can switch to native with every other input equal;
            /// without this the mounted SwiftUI view would stay until remount.
            let isNative: Bool
            /// The message covers a report that lands, but not a turn ending
            /// without one, which turns no control into "No report received".
            let reportedChangesTitle: String?
            /// A workflow's progress lands on its own background task
            /// message, so the launching call's message never changes with it.
            let workflowCard: ACPBackgroundTaskPresentation.WorkflowCard?
        }

        private static func hasActionsMenu(_ message: ACPMessage) -> Bool {
            switch message {
            case .user, .agent: true
            default: false
            }
        }

        private static func readyFork(host: ACPTranscriptScroller) -> ACPSessionForkRecord? {
            guard let fork = host.session.forkRecord, fork.phase == .ready, fork.mechanism != nil else {
                return nil
            }
            return fork
        }

        /// Activity and completed-work bundling inputs for this host. The fork
        /// boundary is a forced run break so the divider can follow its row.
        static func groupingOptions(host: ACPTranscriptScroller) -> ACPToolCallGrouping.Options {
            ACPToolCallGrouping.Options(
                enabled: host.collapsesFinishedToolCalls,
                breakAfterIndex: readyFork(host: host).map { $0.inheritedMessageCount - 1 },
                currentTurnAnswerIndex: ACPToolCallGrouping.currentTurnAnswerIndex(
                    messages: host.transcript.messages,
                    currentTurnUserIndex: host.transcript.latestUserMessageIndex,
                    isTurnActive: host.transcript.streamingState != .idle
                ),
                priorCurrentTurnCommentaryIndices:
                    ACPToolCallGrouping.priorCurrentTurnCommentaryIndices(
                        messages: host.transcript.messages,
                        currentTurnUserIndex: host.transcript.latestUserMessageIndex,
                        visibleRange: host.transcript.visibleHead..<host.transcript.visibleTailBound
                    ),
                isTurnActive: host.transcript.streamingState != .idle
            )
        }

        /// Window-sliced, plan-filtered, deduped rows with transcript work
        /// folded per `groupingOptions`. Same builder the coordinator's
        /// memoized lookup uses, so row ids agree between the spec list and
        /// the scroll-anchor / minimap mapping.
        static func renderRows(
            host: ACPTranscriptScroller,
            expansionSeeds: ACPToolCallGroupExpansionSeeds? = nil,
            facts: ACPTranscriptFoldFacts = ACPTranscriptFoldFacts()
        ) -> [ACPTranscriptRenderRow] {
            let transcript = host.transcript
            let messages = transcript.messages
            // One link pass per build, shared by the row filter and the fold. It covers the whole
            // transcript, like the target resolver and the remote gateway: past the tail so a chip
            // does not vanish as the tail steps forward, and before the head so a visual whose call
            // lies above the window cannot claim a different call inside it.
            let head = min(transcript.visibleHead, messages.count)
            let tail = max(head, min(transcript.visibleTailBound, messages.count))
            let hiddenToolCallIds = facts.hiddenToolCallIds(in: messages, generation: transcript.messagesGeneration)
            let rows = ACPTranscriptVisibleRow.rows(
                messages: messages,
                visibleHead: head,
                visibleTail: tail,
                hiddenToolCallIds: hiddenToolCallIds,
                stableId: { transcript.stableId(for: $0) }
            )
            return ACPToolCallGrouping.fold(
                rows: rows, messages: messages,
                options: groupingOptions(host: host),
                hiddenToolCallIds: hiddenToolCallIds,
                facts: facts,
                messageCreatedAt: { transcript.createdAt(forMessageAt: $0) },
                isExpanded: { group in expansionSeeds?.isExpanded(group) ?? false },
                memberLimit: { group in expansionSeeds?.memberLimit(group) }
            )
        }

        private static func messageRowKey(
            host: ACPTranscriptScroller,
            snapshot: RowSnapshot,
            row: ACPTranscriptVisibleRow,
            message: ACPMessage,
            availableRowContentWidth: CGFloat,
            availableTrailingGutterWidth: CGFloat,
            delegationAction: ACPDelegationAction?
        ) -> ACPTranscriptRowContent.EqualityKey {
            ACPTranscriptRowContent.equalityKey(
                stableId: row.stableId, message: message,
                messageCreatedAt: host.transcript.createdAt(forStableId: row.stableId),
                messagePhase: ACPTranscriptRowContent.presentationPhase(of: message),
                contentMaxWidth: host.contentMaxWidth,
                availableRowContentWidth: availableRowContentWidth,
                availableTrailingGutterWidth: availableTrailingGutterWidth,
                typography: host.typography,
                trustedImageRoot: host.trustedImageRoot,
                isForkEligible: snapshot.canFork(row.index),
                forkTargets: host.forkTargets,
                isLiveNarration: snapshot.liveNarrationIndex == row.index,
                delegatedLabel: delegatedLabel(host: host, message: message),
                delegationAction: delegationAction,
                reviewedPlanId: reviewedPlanId(host: host, message: message)
            )
        }

        /// The plan id of the parked plan review, for a plan document row
        /// only, so the row collapses while the review card shows the plan.
        private static func reviewedPlanId(host: ACPTranscriptScroller, message: ACPMessage) -> String? {
            guard case .planDocument = message, let pending = host.transcript.pendingPermission,
                  pending.params.toolCall.isPlanReview
            else { return nil }
            return ACPPlanReviewPresentation.planId(pending.params, planFileNegotiated: host.session.planFile != nil)
        }

        /// The reveal button for a root tool call that sent a delegation
        /// message (Agent, SendMessage), once the child's view has joined it.
        /// The link shares the tool call's id.
        private static func rootDelegationAction(host: ACPTranscriptScroller, message: ACPMessage) -> ACPDelegationAction? {
            guard case .toolCall(let call) = message, ACPSubagentRowDescriptor(toolCall: call) == nil else { return nil }
            let session = host.session
            let childNames = session.subagents.mapValues(\.displayName)
            guard let link = session.delegationLink(messageId: call.toolCallId) else {
                return ACPSubagentRowPolicy.childReferenceAction(
                    childSessionIds: call.childSessionIds, childNames: childNames)
            }
            return ACPSubagentRowPolicy.delegationAction(
                link: link, viewingSessionId: session.remoteSessionId ?? session.id,
                parentToolCallIds: [], childNames: childNames)
        }

        /// The caption for a delegated prompt, resolved here because the
        /// sender's display name comes from the host, not the message.
        private static func delegatedLabel(host: ACPTranscriptScroller, message: ACPMessage) -> String? {
            guard case .user(_, _, _, _, let source?, _) = message else { return nil }
            return ACPDelegatedPromptSource.transcriptLabel(for: source, agentDisplayName: host.agentDisplayName)
        }

        /// Whether `row` is the narration the agent is writing into right
        /// now. Part of the row key (and so of its token) rather than read
        /// by the mounted view: the flag flips on the OLD tail when a new
        /// message lands after it, and nothing else about that row changes
        /// in the same update.
        private static func isLiveNarration(
            host: ACPTranscriptScroller,
            row: ACPTranscriptVisibleRow
        ) -> Bool {
            ACPNarrationLiveness.liveIndex(
                messages: host.transcript.messages,
                isStreaming: host.transcript.streamingState == .streaming,
                lastContentTouchIndex: host.transcript.lastContentTouchIndex
            ) == row.index
        }

        /// The toggle row for an activity or completed-work run. Collapsed or
        /// expanded, it is the same row
        /// id, so toggling updates it in place while its member rows are
        /// inserted or removed around it.
        ///
        /// The token includes the summary, expansion state, and member ids.
        /// It deliberately does not include the members' own row keys. When
        /// expanded, each member is its own row and re-renders itself. Verb
        /// counts, failures, and liveness are part of `summary`; hidden tool
        /// output does not refresh the header.
        private static func toolCallGroupHeaderSpec(
            host: ACPTranscriptScroller,
            messages: [ACPMessage],
            group: ACPTranscriptToolCallGroup,
            expansionSeeds: ACPToolCallGroupExpansionSeeds,
            mayBeNative: Bool
        ) -> ACPTranscriptRowSpec {
            let toolCalls: [ACPMessage.ToolCall] = group.members.compactMap { row in
                guard messages.indices.contains(row.index),
                      case .toolCall(let toolCall) = messages[row.index]
                else { return nil }
                return toolCall
            }
            let summary = ACPToolCallGroupSummary(toolCalls: toolCalls, kind: group.kind, isLive: group.isLive)
            let memberStableIds = group.members.map(\.stableId)
            // Folds any member not yet tagged (e.g. newly revealed by
            // backfill) into the run's existing lineage before reading it,
            // so a later collapse from whichever subset happens to be
            // visible still clears the whole run — see
            // `ACPToolCallGroupExpansionSeeds.syncLineage`.
            expansionSeeds.syncLineage(members: memberStableIds)
            // Same growth problem, for an explicit collapse of a still-live
            // group: without this, a live group the user collapsed would
            // silently re-expand once the window trims past the members
            // that were actually passed to `setExpanded(false, ...)`.
            expansionSeeds.syncCollapsed(members: memberStableIds)
            let expanded = expansionSeeds.isExpanded(group)
            // Same limit `renderRows` applied, so the count matches the
            // member rows actually tiled below this header.
            let hiddenMemberCount = expanded
                ? max(0, memberStableIds.count - (expansionSeeds.memberLimit(group) ?? memberStableIds.count))
                : 0
            let isNativeHeader = mayBeNative && !group.isLive && hiddenMemberCount == 0
            var spec = ACPTranscriptRowSpec(
                id: group.id,
                equalityToken: token(
                    ToolCallGroupTokenInputs(
                        summary: summary,
                        expanded: expanded,
                        hiddenMemberCount: hiddenMemberCount,
                        memberStableIds: memberStableIds,
                        isNative: isNativeHeader
                    ),
                    host: host
                ),
                build: {
                    wrapRow(host: host) {
                        ACPToolCallGroupHeaderRow(
                            summary: summary,
                            expanded: expanded,
                            hiddenMemberCount: hiddenMemberCount,
                            onToggle: { expansionSeeds.setExpanded($0, members: memberStableIds) }
                        )
                    }
                }
            )
            // The native header has no "Show N earlier" button.
            if isNativeHeader {
                spec.native = ACPTranscriptNativeRows.row(
                    .toolGroupHeader(
                        label: summary.label, iconSystemName: summary.iconSystemName, expanded: expanded, failure: summary.failureLabel
                    ),
                    contentMaxWidth: host.contentMaxWidth, inToolCallGroup: false,
                    theme: host.theme, typography: host.typography, scale: host.designScale,
                    actions: .init(
                        menu: nil,
                        toggleExpanded: { expansionSeeds.setExpanded($0, members: memberStableIds) },
                        openURL: { url in openLink(host: host, url) },
                        showsActionsPermanently: false
                    )
                )
            }
            return spec
        }

        private struct ToolCallGroupTokenInputs: Equatable {
            let summary: ACPToolCallGroupSummary
            let expanded: Bool
            let hiddenMemberCount: Int
            // Thinking can extend a group without changing its tool count.
            // Refresh the toggle closure so expansion includes those members.
            let memberStableIds: [String]
            /// Which renderer the header uses, so a group that stops being
            /// live swaps its mounted SwiftUI header for the native one.
            let isNative: Bool
        }

        static func messageRow(
            host: ACPTranscriptScroller,
            row: ACPTranscriptVisibleRow,
            message: ACPMessage,
            availableRowContentWidth: CGFloat? = nil,
            availableTrailingGutterWidth: CGFloat? = nil,
            isExpanded: Bool = false,
            onExpandedChange: ((Bool) -> Void)? = nil,
            onRevealDelegation: ((ACPDelegationNavigationTarget) -> Void)? = nil,
            delegationAction: ACPDelegationAction? = nil,
            reportedChanges: ACPReportedChangesPresentation? = nil,
            workflowCard: ACPBackgroundTaskPresentation.WorkflowCard? = nil
        ) -> some View {
            ACPTranscriptRowContent(
                stableId: row.stableId,
                messageIndex: row.index,
                message: message,
                messageCreatedAt: host.transcript.createdAt(forStableId: row.stableId),
                messagePhase: ACPTranscriptRowContent.presentationPhase(of: message),
                contentMaxWidth: host.contentMaxWidth,
                availableRowContentWidth: availableRowContentWidth ?? host.contentMaxWidth,
                availableTrailingGutterWidth: availableTrailingGutterWidth ?? .infinity,
                typography: host.typography,
                trustedImageRoot: host.trustedImageRoot,
                isLiveNarration: isLiveNarration(host: host, row: row),
                transcript: host.transcript,
                session: host.session,
                onOpenDiff: host.onOpenDiff,
                onLoadFullToolCallContent: host.onLoadFullToolCallContent,
                isForkEligible: host.session.canForkMessage(at: row.index),
                forkTargets: host.forkTargets,
                onQuote: host.onQuote,
                onFork: host.onFork,
                onRestoreCheckpoint: host.onRestoreCheckpoint,
                messageMenuItems: host.menuItems(for: message),
                onCancelSubagent: host.onCancelSubagent,
                onOpenSubagentLink: host.onOpenSubagentLink,
                onRevealDelegation: onRevealDelegation,
                delegatedLabel: delegatedLabel(host: host, message: message),
                delegationAction: delegationAction,
                reviewedPlanId: reviewedPlanId(host: host, message: message),
                visualAidActions: host.visualAidActions,
                openArtifact: host.openArtifact,
                failureIncidentActions: host.failureIncidentActions,
                delegatedChildActions: host.delegatedChildActions,
                isExpanded: isExpanded,
                onExpandedChange: onExpandedChange,
                onOpenPlanFile: host.onOpenPlanFile,
                reportedChanges: reportedChanges,
                reportedChangesActions: host.reportedChangesActions,
                workflowCard: workflowCard
            )
            // Column framing (max width / horizontal padding / centering)
            // is applied uniformly to every row by `wrapRow`, not here —
            // see its doc comment.
        }

        static func availableRowContentWidth(
            contentViewWidth: CGFloat,
            contentMaxWidth: CGFloat
        ) -> CGFloat {
            let horizontalPadding = 2 * rowHorizontalPadding
            return max(0, min(contentMaxWidth, contentViewWidth - horizontalPadding))
        }

        static func availableTrailingGutterWidth(
            contentViewWidth: CGFloat,
            contentMaxWidth: CGFloat
        ) -> CGFloat {
            contentViewWidth - ACPChatLayout.transcriptColumns(rowWidth: contentViewWidth, readingMax: contentMaxWidth).breakoutMaxX
        }

        private static var rowHorizontalPadding: CGFloat { ACPChatLayout.transcriptRowInset }

        /// Whether a message row takes the breakout width: agent prose may hold
        /// code and tables, and an open tool call or file edit shows a diff.
        private static func breaksOut(_ message: ACPMessage, isExpanded: Bool) -> Bool {
            switch message {
            case .agent, .fileEdit: true
            case .toolCall: isExpanded
            default: false
            }
        }

        private static func lastAgentText(in messages: ArraySlice<ACPMessage>) -> String? {
            for message in messages.reversed() {
                if case .agent(_, _, let buffer) = message { return buffer.value }
            }
            return nil
        }

        /// Beyond `fork` (and theme/contentMaxWidth folded by
        /// `token(_:host:)`), the fork divider's build closure also derives
        /// `sourceAgentName` by CALLING `host.agentDisplayName(fork
        /// .sourceAgentID)` — a resolved `String`, not the closure itself,
        /// baked into the built view at construction time. Unlike a direct
        /// host property (`contentMaxWidth`, `typography`), this value isn't
        /// anywhere in `fork` or `host`'s stored properties for `token(_:
        /// host:)` to pick up automatically: a live rename of the source
        /// agent's display name — with the `fork` record and every other
        /// input unchanged — must still be folded in explicitly, or the
        /// pool's token comparison stays equal and an already-mounted
        /// divider keeps showing the stale name forever.
        private struct ForkDividerTokenInputs: Equatable {
            let fork: ACPSessionForkRecord
            let sourceAgentDisplayName: String
            let boundaryText: String?
        }

        static func turnChangesSpec(
            host: ACPTranscriptScroller,
            answer: ACPTranscriptVisibleRow,
            changes: ACPTurnChanges,
            messages: [ACPMessage]
        ) -> ACPTranscriptRowSpec {
            let worktreeRoot = host.trustedImageRoot?.path
            let onOpenDiff: ((String?) -> Void)? = host.onOpenTurnDiff.map { open in
                { filePath in
                    let files = changes.recordedDiffs(before: answer.index, filePath: filePath, worktreeRoot: worktreeRoot) {
                        switch messages[$0] {
                        case .fileEdit(_, let edit): .fileEdit(edit)
                        case .toolCall(let call): .toolCall(call)
                        default: nil
                        }
                    }
                    open(ACPTurnDiffTabState(
                        sessionID: host.session.id, answerID: answer.stableId, filePath: filePath, files: files))
                }
            }
            let caption = host.turnCaptions.map { store in
                ACPTurnChangesCard.Caption(
                    store: store,
                    // Changes to the turn ask again, so a caption never describes an older set of edits.
                    // Saved by the answer's place in the whole transcript: a long one first mounts its tail.
                    key: .init(
                        sessionId: host.session.id, answerIndex: host.session.transcript.messageIndexOffset + answer.index,
                        digest: changes.digest),
                    input: { changes.captionInput(messages: messages, answerIndex: answer.index, worktreeRoot: worktreeRoot) }
                )
            }
            return ACPTranscriptRowSpec(
                id: "__turn_changes__" + answer.stableId,
                equalityToken: token(changes, host: host),
                build: {
                    wrapRow(host: host) {
                        ACPTurnChangesCard(changes: changes, caption: caption, onOpenDiff: onOpenDiff)
                    }
                }
            )
        }

        /// Verbatim port of the fork divider inserted right after the fork
        /// boundary row in the legacy `ForEach`.
        static func forkDividerSpec(
            host: ACPTranscriptScroller,
            fork: ACPSessionForkRecord
        ) -> ACPTranscriptRowSpec {
            let boundaryText = fork.forkPoint == nil ? nil : lastAgentText(
                in: host.transcript.messages.prefix(fork.inheritedMessageCount)
            )
            return ACPTranscriptRowSpec(
                id: "__fork_divider__",
                equalityToken: token(
                    ForkDividerTokenInputs(
                        fork: fork,
                        sourceAgentDisplayName: host.agentDisplayName(fork.sourceAgentID),
                        boundaryText: boundaryText
                    ),
                    host: host
                ),
                build: {
                    wrapRow(host: host) {
                        Group {
                            if let mechanism = fork.mechanism {
                                ACPSessionForkDivider(
                                    presentation: .init(
                                        sourceAgentName: host.agentDisplayName(fork.sourceAgentID),
                                        mechanism: mechanism,
                                        via: fork.via,
                                        forkPoint: fork.forkPoint,
                                        boundaryText: boundaryText
                                    ),
                                    onOpenSource: { host.onOpenForkSource(fork.sourceSessionID) }
                                )
                            }
                        }
                    }
                }
            )
        }

        /// Verbatim ports of the trailing elements of the legacy `VStack`:
        /// pending permission prompt, pending user-input prompt,
        /// URL-elicitation waits, streaming caret, queue header, queued
        /// bubbles, context-recovery row, and the invisible composer
        /// spacer. Same ids the legacy list used. Equality tokens carry
        /// the same values the legacy `scrollSignature` hashed for each
        /// element.
        static func syntheticTailSpecs(host: ACPTranscriptScroller) -> [ACPTranscriptRowSpec] {
            let transcript = host.transcript
            let session = host.session
            var specs: [ACPTranscriptRowSpec] = []

            if let pendingPermission = transcript.pendingPermission, let policy = host.policy {
                // The prompt observes only the session, so a Codex row's
                // diffs landing after the request must rebuild it from here.
                let planCounters = session.planReviewCounters(forSession: pendingPermission.params.sessionId)
                let rowDiffs = session.toolCall(
                    id: pendingPermission.params.toolCall.toolCallId,
                    sessionId: pendingPermission.params.sessionId
                )?.diffs
                specs.append(ACPTranscriptRowSpec(
                    id: "__pending_perm__",
                    equalityToken: token(
                        PendingPermissionTokenInputs(
                            pending: pendingPermission,
                            rowDiffs: rowDiffs,
                            worktreeRoot: host.trustedImageRoot?.path,
                            planReviewFile: session.planReviewFiles[pendingPermission.params.toolCall.toolCallId],
                            planRevision: ACPPlanReviewPresentation.planId(
                                pendingPermission.params, planFileNegotiated: session.planFile != nil
                            ).map { planCounters.planRevisions[$0] ?? 0 },
                            contextResetCount: planCounters.contextResetCount,
                            foregroundTurnActive: session.foregroundTurnActive()
                        ),
                        host: host
                    ),
                    build: {
                        wrapRow(host: host) {
                            ACPPermissionPrompt(
                                session: session, policy: policy, scopeKey: host.scopeKey,
                                worktreeRoot: host.trustedImageRoot?.path,
                                typography: host.typography,
                                onOpenPlanFile: host.onOpenPlanFile
                            )
                        }
                    }
                ))
            }

            if let pendingPlan = transcript.pendingPlan {
                specs.append(ACPTranscriptRowSpec(
                    id: "__pending_plan_\(pendingPlan.id)",
                    equalityToken: token(pendingPlan, host: host),
                    build: {
                        wrapRow(host: host) {
                            ACPPlanApprovalPrompt(plan: pendingPlan.params) { response in
                                host.onPlanResponse(pendingPlan.id, response)
                            }
                        }
                    },
                    keepsMountedOffscreen: true
                ))
            }

            // The agent waits on one blocking question at a time; optional
            // ones stack, each in its own row, so a new one never replaces a
            // form the user is typing into.
            let presentedInputs = Array(transcript.blockingUserInputs.prefix(1)) + transcript.optionalUserInputs
            for request in presentedInputs {
                specs.append(ACPTranscriptRowSpec(
                    id: "__pending_user_input_\(request.id)",
                    equalityToken: token(request.id, host: host),
                    build: {
                        wrapRow(host: host) {
                            ACPUserInputPrompt(
                                request: request,
                                onRespond: host.onUserInputResponse,
                                onOpenURL: host.onOpenElicitationURL
                            )
                        }
                    },
                    // `ACPUserInputPrompt` holds live `@State`/`@FocusState`
                    // form data (see `ACPTranscriptRowSpec.keepsMountedOffscreen`).
                    // Scrolling this prompt out of the mount band must not
                    // destroy its hosting view — that would silently discard
                    // whatever the user has already typed.
                    keepsMountedOffscreen: true
                ))
            }

            for wait in transcript.urlElicitationWaits {
                specs.append(ACPTranscriptRowSpec(
                    id: "__elicitation_wait_\(wait.id)",
                    equalityToken: token(wait, host: host),
                    build: {
                        wrapRow(host: host) {
                            ACPURLElicitationWaitView(
                                wait: wait,
                                onOpenAgain: { NSWorkspace.shared.open($0) },
                                onDismiss: host.onDismissElicitationURLWait
                            )
                        }
                    }
                ))
            }

            if transcript.streamingState == .streaming {
                specs.append(ACPTranscriptRowSpec(
                    id: "__streaming_caret__",
                    equalityToken: token(transcript.streamingState, host: host),
                    build: {
                        wrapRow(host: host) {
                            StreamingCaret().frame(width: 8, height: 14)
                        }
                    },
                    parksWhenReleased: false
                ))
            }

            let queueHeaderCount = ACPTranscriptQueuePolicy.queueHeaderCount(queue: session.queue)
            let canClearQueue = session.queue.contains { $0.isShownToUser && $0.canRemoveFromQueue }
            if queueHeaderCount > 0 {
                specs.append(ACPTranscriptRowSpec(
                    id: "__queue_header__",
                    equalityToken: token([queueHeaderCount, canClearQueue ? 1 : 0], host: host),
                    build: {
                        wrapRow(host: host) {
                            ACPQueueHeader(count: queueHeaderCount, canClear: canClearQueue, onClear: host.onQueueClearAll)
                        }
                    }
                ))
            }

            for (idx, item) in session.queue.enumerated()
            where ACPTranscriptQueuePolicy.shouldRenderQueueBubble(item) {
                let position = ACPTranscriptQueuePolicy.queuePosition(at: idx, queue: session.queue)
                let moveUpTarget = ACPTranscriptQueuePolicy.adjacentRenderedIndex(
                    from: idx, step: -1, queue: session.queue
                )
                let moveDownTarget = ACPTranscriptQueuePolicy.adjacentRenderedIndex(
                    from: idx, step: 1, queue: session.queue
                )
                let canMoveUp = moveUpTarget.map {
                    ACPTranscriptQueuePolicy.canMoveQueueItem(from: idx, to: $0, queue: session.queue)
                } ?? false
                let canMoveDown = moveDownTarget.map {
                    ACPTranscriptQueuePolicy.canMoveQueueItem(from: idx, to: $0, queue: session.queue)
                } ?? false
                let isHeldByUsageLimit = item.isHeld(by: session.usageLimit)
                specs.append(ACPTranscriptRowSpec(
                    id: "__queue_\(item.id)",
                    // Beyond `item` (and theme/contentMaxWidth folded by
                    // `token(_:host:)`), this row's build closure also
                    // captures `host.typography` (passed straight into
                    // `ACPQueueItemRow`) and `idx` (captured by the
                    // `.dropDestination` handler below as the reorder
                    // target). All of these — plus the derived `position`,
                    // `canMoveUp`, `canMoveDown` — must be in the token: a
                    // typography change would otherwise leave the mounted
                    // row measured with stale text metrics, and a stale
                    // `idx` (or derived value, like the move targets) after the queue reorders
                    // would send a subsequent action on this retained row
                    // to the wrong slot or show a stale affordance.
                    equalityToken: token(
                        QueueBubbleTokenInputs(
                            item: item, idx: idx, typography: host.typography,
                            position: position,
                            moveUpTarget: moveUpTarget, moveDownTarget: moveDownTarget,
                            canMoveUp: canMoveUp, canMoveDown: canMoveDown,
                            isHeldByUsageLimit: isHeldByUsageLimit
                        ),
                        host: host
                    ),
                    build: {
                        wrapRow(host: host) {
                            ACPQueueItemRow(
                                item: item,
                                position: position,
                                contentMaxWidth: host.contentMaxWidth,
                                typography: host.typography,
                                canMoveUp: canMoveUp,
                                canMoveDown: canMoveDown,
                                isHeldByUsageLimit: isHeldByUsageLimit,
                                onPromote: { host.onQueuePromote(item.id) },
                                onSendNow: { host.onQueueForceSend(item.id) },
                                onEdit: { host.onQueueEdit(item) },
                                onRemove: { host.onQueueRemove(item.id) },
                                onRetry: { host.onQueueRetry(item.id) },
                                onMoveUp: { moveUpTarget.map { host.onQueueReorder(idx, $0) } },
                                onMoveDown: { moveDownTarget.map { host.onQueueReorder(idx, $0) } }
                            )
                            .dropDestination(for: String.self) { items, _ in
                                guard let s = items.first,
                                      let uuid = UUID(uuidString: s),
                                      let src = session.queue.firstIndex(where: { $0.id == uuid })
                                else { return false }
                                guard ACPTranscriptQueuePolicy.canDropQueuedItem(
                                    sourceStatus: session.queue[src].status,
                                    targetStatus: item.status
                                ) else { return false }
                                host.onQueueReorder(src, idx)
                                return true
                            }
                        }
                    }
                ))
            }

            if let recoveryState = session.connectionRecoveryState {
                let queuedMessageCount = session.visibleQueueCount
                let uncertainQueuedMessageCount = session.queue.filter(\.deliveryUncertain).count
                specs.append(ACPTranscriptRowSpec(
                    id: "__connection_recovery__",
                    equalityToken: token(
                        ConnectionRecoveryTokenInputs(
                            state: recoveryState,
                            agentState: session.agentState,
                            startedAt: session.connectionAttemptStartedAt,
                            queuedMessageCount: queuedMessageCount,
                            uncertainQueuedMessageCount: uncertainQueuedMessageCount,
                            reconnectAvailable: host.reconnectAvailable,
                            restartInProgress: session.connectionRestartInProgress
                        ),
                        host: host
                    ),
                    build: {
                        wrapRow(host: host) {
                            ACPConnectionRecoveryCard(
                                state: recoveryState,
                                agentState: session.agentState,
                                startedAt: session.connectionAttemptStartedAt,
                                queuedMessageCount: queuedMessageCount,
                                uncertainQueuedMessageCount: uncertainQueuedMessageCount,
                                reconnectAvailable: host.reconnectAvailable,
                                restartInProgress: session.connectionRestartInProgress,
                                onReconnect: host.onReconnect
                            )
                        }
                    }
                ))
            } else if session.agentState == .spawning, !session.transcript.messages.isEmpty {
                let startedAt = session.connectionAttemptStartedAt
                let restartInProgress = session.connectionRestartInProgress
                specs.append(ACPTranscriptRowSpec(
                    id: "__stalled_connection__",
                    equalityToken: token(
                        StalledConnectionTokenInputs(
                            startedAt: startedAt,
                            reconnectAvailable: host.reconnectAvailable,
                            restartInProgress: restartInProgress
                        ),
                        host: host
                    ),
                    build: {
                        wrapRow(host: host) {
                            ACPStalledConnectionButton(
                                startedAt: startedAt,
                                reconnectAvailable: host.reconnectAvailable,
                                restartInProgress: restartInProgress,
                                onRestart: host.onReconnect
                            )
                        }
                    }
                ))
            }

            if let status = session.contextRecoveryStatus {
                specs.append(ACPTranscriptRowSpec(
                    id: "__context_recovery__",
                    equalityToken: token(status, host: host),
                    build: {
                        wrapRow(host: host) {
                            ContextRecoveryRow(status: status, onRetry: host.onRetryContextRecovery)
                        }
                    }
                ))
            }

            // The card's loading state, under the row id its prompt lands
            // with. A queued prompt's card shows in the queue instead.
            if let preparing = session.preparingAppAction,
               !session.queue.contains(where: { preparing.isDelivered(by: $0.delegatedSource) }) {
                let status = preparing.status
                specs.append(ACPTranscriptRowSpec(
                    id: preparing.stableId,
                    equalityToken: token(status, host: host),
                    build: {
                        wrapRow(host: host) {
                            PreparingAppActionRow(status: status)
                        }
                    }
                ))
            }

            // Invisible tail spacer the tail-follow scroll pins to the
            // viewport bottom; guarantees the streaming caret / last
            // message sits above the composer pill. Its content is a
            // `Color.clear` of a given height that reads neither theme nor
            // openURL, so its height alone is the equality token.
            // Still routed through `wrapRow` for the same column framing
            // every other row gets, matching the legacy VStack where this
            // spacer was a plain child of the same constrained stack.
            // The host measures everything stacked on the composer (banner,
            // tray, pill, a docked /btw card); the token is that height.
            let spacerHeight = host.composerSpacerHeight
            specs.append(ACPTranscriptRowSpec(
                id: "__composer_spacer__",
                equalityToken: ACPRowEqualityToken(spacerHeight),
                build: {
                    wrapRow(host: host) {
                        Color.clear.frame(height: spacerHeight)
                    }
                }
            ))

            return specs
        }

        // MARK: scroll handling

        private func handleScroll(
            previousY: CGFloat?, newY: CGFloat,
            viewportHeight: CGFloat, contentHeight: CGFloat,
            isProgrammatic: Bool
        ) {
            guard let host, let scroller, let reconciler else { return }
            // Reconciliation may move the clip view while row geometry is only
            // partly installed. Ignore intent until its trailing layout pass.
            if isProgrammatic || reconciler.isApplyingSpecs {
                if !reconciler.isApplyingSpecs {
                    reconciler.layoutMountedRowsForScroll()
                }
                syncLogicalScrollerMetrics()
                return
            }

            let event = NSApp.currentEvent
            let eventIsFresh = ACPUserScrollEvent.isFresh(
                eventTimestamp: event?.timestamp,
                now: ProcessInfo.processInfo.systemUptime
            )
            let currentEventType = eventIsFresh ? event?.type : nil
            // Responsive scrolling often replaces NSApp.currentEvent with a
            // tracking event. Live-scroll notifications cover those gestures;
            // the fresh-event fallback also covers scrollbar track clicks.
            let isScrollbarTrackHit = ACPUserScrollEvent.isScrollbarTrackMouseDown(eventIsFresh ? event : nil)
            let isHeadPaginationDriven = scroller.isUserScrollActive
                || ACPUserScrollEvent.isHeadPaginationDriven(
                    currentEventType,
                    previousMinY: previousY,
                    newMinY: newY,
                    isScrollbarTrackHit: isScrollbarTrackHit
                )
            let hasUserScrollInput = scroller.isUserScrollActive
                || ACPUserScrollEvent.isScrollInput(
                    currentEventType, isScrollbarTrackHit: isScrollbarTrackHit
                )

            guard hasUserScrollInput else {
                // Idle layout must neither disarm tail-follow nor strand it
                // above the newest content until another model update arrives.
                if host.session.followsTranscriptTail {
                    scroller.scrollToBottom()
                }
                reconciler.layoutMountedRowsForScroll()
                syncLogicalScrollerMetrics()
                return
            }

            // A wheel/trackpad move after a logical release is newer user
            // intent. Do not let a queued jump into not-yet-materialized
            // history revive when a later backfill makes its target
            // available and teleport the viewport away from this position.
            pendingLogicalTargetGlobalIndex = nil
            pendingLogicalTargetId = nil

            // This tick is the user moving the viewport, not us. Two things
            // follow from that: a row that vanished from an earlier update is
            // no longer worth restoring to if it comes back (see
            // `PendingAnchorRestore`), and an update landing in the next
            // moment must not re-pin the tail out from under the gesture (see
            // `repinsToTail(followsTail:wasFollowingTail:)`).
            reconciler.invalidatePendingAnchorRestore()
            reconciler.noteUserScroll()
            scrollSettleTimer.poke()

            let decision = ACPScrollDirectionClassifier.decide(
                previousOffsetY: previousY,
                newOffsetY: newY,
                viewportHeight: viewportHeight,
                contentHeight: contentHeight,
                isRestoring: false,
                isUserDriven: isHeadPaginationDriven
            )
            switch decision {
            case .userScrolledUp:
                pauseTailFollow()
            case .userAtBottom:
                if host.transcript.visibleTailBound >= host.transcript.messages.count {
                    resumeTailFollow()
                }
            case .noChange:
                break
            }

            // Deliberately after the classification above. Mounting a newly
            // exposed row can synchronously invalidate its intrinsic size,
            // which lands in `remeasureRow` and re-pins to the bottom while
            // the reconciler still believes tail-follow is on. Pausing
            // first means that belief is already correct by the time any
            // row is mounted.
            if !reconciler.isApplyingSpecs {
                reconciler.layoutMountedRowsForScroll()
            }

            let threshold = ACPTranscriptScroller.headStepThreshold(viewportHeight: viewportHeight)
            if ACPTranscriptScroller.shouldStepHeadBack(
                visibleHead: host.transcript.visibleHead,
                scrollY: newY, threshold: threshold,
                hasPendingHeadStep: pendingHeadStep
            ) {
                // `stepHeadBack` mutates `visibleHead` synchronously, but the
                // rows it exposes — and the compensating prepend that keeps
                // them from shoving the reading position down — only arrive
                // on the NEXT SwiftUI update. Until then every scroll tick
                // still sees a positive `visibleHead` and a `scrollY` under
                // threshold, so without this latch one flick near the head
                // queues several steps that land together as a single
                // 60-150 row insertion measured in one synchronous pass.
                pendingHeadStep = true
                host.transcript.stepHeadBack(boundTail: false)
                trimWindow(leaving: .newer)
            }
            if ACPTranscriptScroller.shouldStepTailForward(
                visibleTail: host.transcript.visibleTailBound,
                messageCount: host.transcript.messages.count,
                distanceFromBottom: scroller.distanceFromBottom,
                threshold: threshold,
                previousScrollY: previousY, newScrollY: newY
            ) {
                host.transcript.stepTailForward(preserving: nil, boundHead: false)
                trimWindow(leaving: .older)
            }

            if !host.session.followsTranscriptTail {
                rememberCurrentAnchor()
            }
            syncLogicalScrollerMetrics()
        }

        private enum WindowSide { case older, newer }

        /// Drops rows far behind a scroll through history. Every page rebuilds
        /// the specs of the whole window, so a long fling would otherwise get
        /// slower with each page until `settleUserScroll` compacts it.
        private func trimWindow(leaving side: WindowSide) {
            guard let host, let scroller, !host.session.followsTranscriptTail,
                  host.transcript.pendingUserInputs.isEmpty else { return }
            // The rows on screen before this step; the page it revealed is not folded yet.
            let rows = lastRenderRows
            guard rows.count > Self.scrollingRowLimit,
                  let topId = tiling.nearestNonSyntheticRowId(
                    to: scroller.scrollY,
                    syntheticIdPrefix: ACPTranscriptScrollerReconciler.syntheticIdPrefix
                  ),
                  let top = rows.firstIndex(where: { $0.id == topId })
            else { return }
            var head = host.transcript.visibleHead
            var tail = host.transcript.visibleTailBound
            switch side {
            case .newer:
                let end = top + Self.scrollingRowMargin
                if end < rows.count { tail = Self.firstIndex(of: rows[end]) }
            case .older:
                let start = top - Self.scrollingRowMargin
                if start > 0 { head = Self.firstIndex(of: rows[start]) }
            }
            host.transcript.setVisibleWindow(head: head, tail: tail)
        }

        /// Rows a scrolling window may reach before `trimWindow` cuts it, and
        /// how many it keeps past the viewport's top on the side left behind.
        /// The gap between them makes trimming rare; the margin outreaches the
        /// overscan and the paging threshold, so a trim never pages right back.
        static let scrollingRowLimit = 300
        static let scrollingRowMargin = 150

        private func commitLogicalScroll(value: Double) {
            pendingMinimapRowFraction = 0
            guard let host, let scroller, host.transcript.logicalMessageCount > 0 else { return }
            if value >= 1 - Double.ulpOfOne {
                pendingLogicalTargetGlobalIndex = nil
                pendingLogicalTargetId = nil
                host.session.followsTranscriptTail = true
                reconciler?.setFollowsTail(true)
                host.transcript.resetWindowToTail()
                host.onRememberScrollAnchor(nil, nil, true)
                update(host: host)
                scroller.scrollToBottom()
                syncLogicalScrollerMetrics()
                return
            }

            if host.session.followsTranscriptTail {
                pauseTailFollow()
            } else {
                reconciler?.setFollowsTail(false)
                host.transcript.freezeVisibleTail()
            }
            let target = ACPTranscriptLogicalScrollModel.targetGlobalIndex(
                value: value,
                totalCount: host.transcript.logicalMessageCount,
                viewportHeight: scroller.viewportHeight
            )
            pendingLogicalTargetGlobalIndex = target
            if resolvePendingLogicalTargetIfPossible() {
                update(host: host)
            } else {
                syncLogicalScrollerMetrics()
            }
        }

        private func commitMinimapScroll(value: Double) {
            guard let host, let scroller, host.transcript.logicalMessageCount > 0 else { return }
            if value >= 1 {
                commitLogicalScroll(value: 1)
                return
            }
            pauseTailFollow()
            reconciler?.setFollowsTail(false)
            host.transcript.freezeVisibleTail()
            let count = host.transcript.logicalMessageCount
            // Keep the drag's mapping stable while rows of different heights enter the viewport.
            let range = minimapGestureRange ?? (count: count, proportion: scroller.minimap.proportion, layout: minimapRenderer?.layout)
            let fraction = CGFloat(value) * (1 - range.proportion)
            let position = min(CGFloat(count) - 0.000_001,
                               max(0, range.layout?.messagePosition(at: fraction) ?? fraction * CGFloat(range.count)))
            pendingLogicalTargetGlobalIndex = Int(position)
            pendingMinimapRowFraction = position - floor(position)
            if resolvePendingLogicalTargetIfPossible() { update(host: host) }
        }

        /// Returns true when the pending global target is materialized and a
        /// bounded local window has been selected for the next reconcile.
        @discardableResult
        private func resolvePendingLogicalTargetIfPossible() -> Bool {
            guard let host, let target = pendingLogicalTargetGlobalIndex else { return false }
            let count = host.transcript.logicalMessageCount
            guard count > 0 else {
                pendingLogicalTargetGlobalIndex = nil
                return false
            }
            let clampedTarget = min(max(0, target), count - 1)
            pendingLogicalTargetGlobalIndex = clampedTarget
            guard var localIndex = host.transcript.localIndex(forGlobalIndex: clampedTarget) else {
                return false
            }
            // Hidden messages never become rows; land on the nearest message that does.
            let messages = host.transcript.messages
            let hiddenToolCallIds = ACPToolCallPresentation.hiddenToolCallIds(in: messages)
            func isHidden(_ index: Int) -> Bool {
                ACPTranscriptVisibleRow.isHidden(messages[index], hiddenToolCallIds: hiddenToolCallIds)
            }
            if isHidden(localIndex) {
                let original = localIndex
                while localIndex < messages.count, isHidden(localIndex) { localIndex += 1 }
                if localIndex == messages.count {
                    localIndex = original - 1
                    while localIndex >= 0, isHidden(localIndex) { localIndex -= 1 }
                }
                pendingMinimapRowFraction = 0
                guard localIndex >= 0 else {
                    pendingLogicalTargetGlobalIndex = nil
                    pendingLogicalTargetId = nil
                    return false
                }
            }
            pendingLogicalTargetGlobalIndex = nil
            pendingLogicalTargetId = host.transcript.stableId(
                for: host.transcript.messages[localIndex]
            )
            host.transcript.setVisibleWindow(around: localIndex)
            return true
        }

        /// `update(host:)` is called from `updateNSView`; selecting a new
        /// published render window synchronously inside that boundary would
        /// mutate SwiftUI-observed state during view reconciliation. Once
        /// backfill makes a queued target available, resolve it on the next
        /// main-actor turn instead.
        private func schedulePendingLogicalTargetResolutionIfPossible() {
            guard !isPendingLogicalResolutionScheduled,
                  let host,
                  let target = pendingLogicalTargetGlobalIndex,
                  host.transcript.localIndex(forGlobalIndex: target) != nil
            else { return }
            isPendingLogicalResolutionScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPendingLogicalResolutionScheduled = false
                guard let host = self.host,
                      self.resolvePendingLogicalTargetIfPossible()
                else { return }
                self.update(host: host)
            }
        }

        /// Scrolls to the other side of a delegation message. A row inside a
        /// child transcript is reached through that child's row, which is
        /// expanded first; its top does not move when it grows, so it can be
        /// revealed right away. Rows outside the hydrated window are left alone.
        func revealDelegation(_ target: ACPDelegationNavigationTarget) {
            guard let host, let reconciler else { return }
            let toolCallId: String
            switch target {
            case .parentToolCall(let id):
                toolCallId = id
            case .subagentRow(let childId):
                toolCallId = ACPSubagentRowDescriptor.toolCallId(subagentSessionId: childId)
            case .childMessage(let childId, _):
                toolCallId = ACPSubagentRowDescriptor.toolCallId(subagentSessionId: childId)
            }
            let stableId = ACPMessage.stableId(for: .toolCall(toolCallId))
            let rowId = currentRowLookup(host: host).rowId(forStableId: stableId) ?? stableId
            guard tiling.row(withId: rowId) != nil else { return }
            if case .childMessage = target {
                rowExpansionStore.setExpanded(true, stableID: stableId)
            }
            // The tail-follow pass would otherwise snap straight back down.
            pauseTailFollow()
            reconciler.revealRow(stableId: rowId)
            rememberCurrentAnchor()
        }

        private func alignPendingLogicalTargetIfPossible() {
            // The target is a message stable id; when that message is folded
            // into a tool-call bundle the tiled row is the bundle's.
            guard let host,
                  let id = pendingLogicalTargetId,
                  let scroller
            else { return }
            let lookup = currentRowLookup(host: host)
            let rowId = lookup.rowId(forStableId: id) ?? id
            guard let row = tiling.row(withId: rowId) else { return }
            let fraction = Self.groupAwareRowFraction(
                targetStableId: id, rowId: rowId, fallbackFraction: pendingMinimapRowFraction,
                lookup: lookup, transcript: host.transcript
            )
            pendingMinimapRowFraction = 0
            scroller.setScrollY(row.minY + row.height * fraction)
            pendingLogicalTargetId = nil
            rememberCurrentAnchor()
        }

        /// `pendingMinimapRowFraction` is the fractional remainder of the
        /// original drag target's GLOBAL position (e.g. 0.3 of the way
        /// through message 15's own one-unit slot). When that message is a
        /// plain row, that remainder already IS the row fraction. When it's
        /// bundled into a group, the row's physical height represents every
        /// member, so the same 0.3 has to be re-expressed relative to the
        /// group's full span — reconstructing the original global position
        /// (15.3) and re-deriving the fraction across `[first, last]` rather
        /// than always landing at the group's top.
        private static func groupAwareRowFraction(
            targetStableId: String,
            rowId: String,
            fallbackFraction: CGFloat,
            lookup: ACPTranscriptVisibleRowLookup,
            transcript: ACPTranscript
        ) -> CGFloat {
            guard let targetLocalIndex = lookup.transcriptIndex(for: targetStableId),
                  let targetGlobalIndex = transcript.globalIndex(forLocalIndex: targetLocalIndex),
                  let localSpan = lookup.localIndexSpan(forRowId: rowId),
                  let globalFirst = transcript.globalIndex(forLocalIndex: localSpan.lowerBound)
            else { return fallbackFraction }
            let globalLast = transcript.globalIndex(forLocalIndex: localSpan.upperBound) ?? globalFirst
            let targetGlobalPosition = CGFloat(targetGlobalIndex) + fallbackFraction
            return rowFraction(
                forGlobalMessagePosition: targetGlobalPosition,
                globalIndexSpan: globalFirst...max(globalFirst, globalLast)
            )
        }

        private func syncLogicalScrollerMetrics() {
            guard let host, let scroller else { return }
            let topGlobalPosition = pendingLogicalTargetGlobalIndex.map(CGFloat.init)
                ?? globalMessagePosition(at: scroller.scrollY)
                ?? host.transcript.globalIndex(forLocalIndex: host.transcript.visibleHead).map(CGFloat.init)
                ?? 0
            scroller.setLogicalScrollerMetrics(ACPTranscriptLogicalScrollModel.metrics(
                totalCount: host.transcript.logicalMessageCount,
                viewportHeight: scroller.viewportHeight,
                topGlobalIndex: topGlobalPosition,
                isAtTail: host.session.followsTranscriptTail
            ))
            syncMinimapViewport()
        }

        private func syncMinimapViewport() {
            guard let host, host.showMinimap, let scroller, scroller.showsMinimap,
                  host.transcript.logicalMessageCount > 0,
                  pendingLogicalTargetGlobalIndex == nil else { return }
            let count = CGFloat(host.transcript.logicalMessageCount)
            let top = globalMessagePosition(at: scroller.scrollY) ?? 0
            let bottom = globalMessagePosition(at: scroller.scrollY + scroller.viewportHeight) ?? count
            let layout = minimapGestureRange?.layout ?? minimapRenderer?.layout
            let topFraction = layout?.fraction(at: top) ?? top / count
            let bottomFraction = layout?.fraction(at: bottom) ?? bottom / count
            let proportion = min(1, max(0.000_001, bottomFraction - topFraction))
            scroller.minimap.proportion = proportion
            scroller.minimap.value = host.session.followsTranscriptTail ? 1 : Double(min(1, topFraction / max(0.000_001, 1 - proportion)))
        }

        /// Memoized id → transcript-index mapping for the rows currently
        /// tiled — the same `renderRows` the spec list is built from, so
        /// group ids resolve exactly as `rowSpecs` emitted them.
        private func currentRowLookup(host: ACPTranscriptScroller) -> ACPTranscriptVisibleRowLookup {
            visibleRowsCache.lookup(
                generation: host.transcript.messagesGeneration,
                head: host.transcript.visibleHead,
                tail: host.transcript.visibleTailBound,
                grouping: Self.groupingOptions(host: host),
                expansion: toolCallGroupExpansionSeeds.generation,
                build: { Self.renderRows(host: host, expansionSeeds: self.toolCallGroupExpansionSeeds, facts: self.foldFacts) }
            )
        }

        /// The memoized render rows themselves, for `rowSpecs` — same cache
        /// entry `currentRowLookup` derives its mapping from.
        private func currentRenderRows(host: ACPTranscriptScroller) -> [ACPTranscriptRenderRow] {
            visibleRowsCache.rows(
                generation: host.transcript.messagesGeneration,
                head: host.transcript.visibleHead,
                tail: host.transcript.visibleTailBound,
                grouping: Self.groupingOptions(host: host),
                expansion: toolCallGroupExpansionSeeds.generation,
                build: { Self.renderRows(host: host, expansionSeeds: self.toolCallGroupExpansionSeeds, facts: self.foldFacts) }
            )
        }

        private func globalMessagePosition(at y: CGFloat) -> CGFloat? {
            guard let host,
                  let id = tiling.nearestNonSyntheticRowId(to: y, syntheticIdPrefix: ACPTranscriptScrollerReconciler.syntheticIdPrefix),
                  let row = tiling.row(withId: id) else { return nil }
            let lookup = currentRowLookup(host: host)
            guard let localSpan = lookup.localIndexSpan(forRowId: id) else {
                // A row with an anchor index but no span of its own: an
                // expanded bundle's header, which stands for no message.
                // It holds the position of the member that follows rather
                // than advancing across its own height — otherwise the
                // logical position would walk forward by one while
                // scrolling the header and then jump BACK on entering the
                // first member row, which owns that same index.
                guard let anchorIndex = lookup.transcriptIndex(for: id),
                      let globalAnchor = host.transcript.globalIndex(forLocalIndex: anchorIndex)
                else { return nil }
                return CGFloat(globalAnchor)
            }
            guard let globalFirst = host.transcript.globalIndex(forLocalIndex: localSpan.lowerBound)
            else { return nil }
            // A folded tool-call group's row displays `localSpan.count`
            // messages in the height of one row; scale the within-row
            // fraction across that many global-index units instead of
            // always advancing by one, or dragging through most of an
            // expanded bundle would barely move the minimap and then jump
            // by (count - 1) at the next row. `globalLast` falls back to
            // `globalFirst` (a span of 1) rather than propagating nil, since
            // a missing upper bound (e.g. trimmed history) shouldn't make
            // the whole position lookup fail for an otherwise-resolvable row.
            let globalLast = host.transcript.globalIndex(forLocalIndex: localSpan.upperBound) ?? globalFirst
            return Self.globalMessagePosition(
                rowFraction: (y - row.minY) / max(1, row.height),
                globalIndexSpan: globalFirst...max(globalFirst, globalLast)
            )
        }

        struct StaleRowIdResolution: Equatable {
            let rowId: String
            let assumeHeadGrowth: Bool
        }

        /// Resolves a scroll anchor's row id that no longer exists in the
        /// current geometry to whatever row currently displays the same
        /// message — the seam `ACPTranscriptScrollerReconciler.resolveStaleRowId`
        /// consults. `staleId` may be either a plain message's own stable
        /// id (if it has since been folded into a group) or a tool-call
        /// group id whose first member changed (see
        /// `ACPTranscriptToolCallGroup.id`) — tried in that order, since
        /// only a message stable id is a valid key into `lookup`'s member
        /// map, while a group id must first be decoded back to one.
        ///
        /// `assumeHeadGrowth` tells the reconciler whether the replacement
        /// row is taller because content was prepended at its head (true —
        /// see `ACPTranscriptScrollerReconciler.restoreScrollAnchor`'s doc
        /// comment) or not.
        ///
        /// A resolved GROUP id implies head growth only when it resolves to
        /// ANOTHER BUNDLE ROW and collapsing stays enabled: decoding one
        /// succeeds because its first member changed WITHIN an ongoing
        /// collapsed group, which is the case where the replacement really
        /// did grow at its head. When the decoded member is tiled as its own
        /// row instead — the run is expanded, so a stale header resolves to
        /// a member CARD — see the guard at the bottom of the
        /// implementation. If grouping was disabled
        /// instead, the group id vanished because grouping stopped entirely
        /// — a short collapsed bundle can become a much taller plain tool
        /// card, the opposite of "grew a little at the head" — so
        /// restoration must not assume bottom-relative there.
        ///
        /// A resolved PLAIN id (a card that has since been folded into a
        /// bundle) NEVER implies head growth. A member's own stale id only
        /// ever arises from a COLLAPSED bundle, which is the only kind that
        /// swallows its members' row ids — an expanded bundle tiles each
        /// member as its own row keyed by its own stable id (see
        /// `ACPTranscriptRenderRow`), so expanding, collapsing or disabling
        /// the setting while parked on one of its cards leaves that card's
        /// row id untouched. And a collapsed bundle is a one-line "Ran N
        /// tools" header whose height does not depend on how many calls it
        /// holds: the card's content is gone from the document, not moved
        /// into a taller row. The replacement therefore did not grow at its
        /// head (or anywhere), and the only honest restoration is the same
        /// one every row that shrinks in place gets: tops aligned, offset
        /// capped at the new height.
        ///
        /// This used to report head growth when the card was the bundle's
        /// LAST member, on the reasoning that its bottom edge coincided with
        /// the bundle's. That holds only when the bundle row contains the
        /// card's rendered height, which a collapsed header never does.
        /// Bottom-relative restoration from the OLD card's height, clamped
        /// to the NEW header's, pinned the viewport to within one line of the
        /// header's bottom — i.e. jumped the reader up to wherever the run of
        /// tools began, which on a long live turn is far above the tail.
        /// That was the "transcript scrolls up when a tool call collapses"
        /// bug, and it recurred on every fold while a scroll gesture kept
        /// the tail re-pin suppressed.
        ///
        /// A stale GROUP id can still arise for a collapsed OR expanded
        /// bundle, since a bundle's id follows its first member and two runs
        /// merging re-keys the later one — handled below.
        static func resolveStaleRowId(
            _ staleId: String, lookup: ACPTranscriptVisibleRowLookup, groupingEnabled: Bool
        ) -> StaleRowIdResolution? {
            if let resolved = lookup.rowId(forStableId: staleId) {
                return StaleRowIdResolution(rowId: resolved, assumeHeadGrowth: false)
            }
            guard let staleStableId = ACPTranscriptToolCallGroup.firstMemberStableId(forGroupId: staleId),
                  let resolved = lookup.rowId(forStableId: staleStableId)
            else { return nil }
            // The decoded member is tiled as its own row, so the run is
            // EXPANDED (or grouping stopped): the replacement is that member
            // CARD, not another bundle row. The stale header sat immediately
            // above the card, so align tops. Bottom-relative here would drop
            // the viewport to the bottom of a card that can be many
            // viewports tall — the header is short, the card need not be.
            guard resolved != staleStableId else {
                return StaleRowIdResolution(rowId: resolved, assumeHeadGrowth: false)
            }
            return StaleRowIdResolution(rowId: resolved, assumeHeadGrowth: groupingEnabled)
        }

        /// Pure scaling math behind `globalMessagePosition(at:)`, split out
        /// for direct unit testing: a row-relative fraction (0 at its top, 1
        /// at its bottom) mapped onto the global-index span the row
        /// represents on screen.
        static func globalMessagePosition(rowFraction: CGFloat, globalIndexSpan: ClosedRange<Int>) -> CGFloat {
            let span = CGFloat(globalIndexSpan.upperBound - globalIndexSpan.lowerBound + 1)
            return CGFloat(globalIndexSpan.lowerBound) + min(1, max(0, rowFraction)) * span
        }

        /// Inverse of `globalMessagePosition(rowFraction:globalIndexSpan:)`:
        /// given a target global message position and the on-screen row's
        /// global-index span, the fraction (0...1) into that row's physical
        /// height where the target sits. Used to scroll a minimap-drag
        /// target to the right place within a folded tool-call group instead
        /// of always the group's top, regardless of which member was
        /// targeted.
        static func rowFraction(forGlobalMessagePosition position: CGFloat, globalIndexSpan: ClosedRange<Int>) -> CGFloat {
            let span = CGFloat(globalIndexSpan.upperBound - globalIndexSpan.lowerBound + 1)
            guard span > 0 else { return 0 }
            return min(1, max(0, (position - CGFloat(globalIndexSpan.lowerBound)) / span))
        }

        private func pauseTailFollow() {
            guard let host, host.session.followsTranscriptTail else { return }
            host.session.followsTranscriptTail = false
            // Mirror the pause into the reconciler now rather than waiting
            // for the `apply()` one update later. Between those two points
            // the scroll handler mounts newly exposed rows, and a row whose
            // intrinsic size invalidates on mount would otherwise re-pin
            // this user to the bottom — see `remeasureRow`'s doc comment.
            reconciler?.setFollowsTail(false)
            host.transcript.freezeVisibleTail()
            rememberCurrentAnchor()
        }

        private func resumeTailFollow() {
            guard let host, !host.session.followsTranscriptTail else { return }
            host.session.followsTranscriptTail = true
            reconciler?.setFollowsTail(true)
            // Follow new messages now, but keep older rows through the rebound.
            // Trimming them changes document geometry while AppKit is scrolling.
            host.transcript.visibleTail = nil
            host.onRememberScrollAnchor(nil, nil, true)
        }

        /// Once a fling has stopped moving, restore the bounded render window
        /// around the row being read. While it is active we deliberately keep
        /// both edges so AppKit never has to reconcile a moving viewport with
        /// rows disappearing behind it.
        private func settleUserScroll() {
            guard let host, let scroller else { return }
            guard !scroller.isUserScrollActive else {
                scrollSettleTimer.poke()
                return
            }
            if host.session.followsTranscriptTail {
                host.transcript.resetWindowToTail()
                update(host: host)
                return
            }
            // ponytail: keep the grow-only window while an input form is open;
            // restore anchor-based compaction if the retained window becomes a memory issue.
            guard host.transcript.pendingUserInputs.isEmpty else { return }
            // Compact rendered rows, not raw messages: hundreds of messages
            // may occupy one disclosure with readable text immediately after it.
            let rows = currentRenderRows(host: host)
            guard rows.count > ACPTranscript.maxVisibleRows,
                  let topId = tiling.nearestNonSyntheticRowId(
                    to: scroller.scrollY,
                    syntheticIdPrefix: ACPTranscriptScrollerReconciler.syntheticIdPrefix
                  ),
                  let topIndex = rows.firstIndex(where: { $0.id == topId })
            else { return }
            let head = min(max(0, topIndex - ACPTranscript.tailWindow), rows.count - ACPTranscript.maxVisibleRows)
            let tail = head + ACPTranscript.maxVisibleRows
            host.transcript.setVisibleWindow(
                head: Self.firstIndex(of: rows[head]),
                tail: tail < rows.count ? Self.firstIndex(of: rows[tail]) : host.transcript.visibleTailBound
            )
            update(host: host)
        }

        private func rememberCurrentAnchor() {
            guard let host, let scroller else { return }
            // Finds the nearest real message rather than discarding the
            // update when a synthetic row is on top. Both directions matter:
            // scrolling to the head of a paginated transcript puts the
            // pagination spinner on top, and stopping inside the synthetic
            // tail (queued prompts, composer spacer) has nothing but
            // synthetic rows below. Recording nothing in either case pauses
            // tail-follow with no anchor at all, and restoration reads a
            // missing anchor as "go to the bottom" — undoing the very scroll
            // that caused it.
            guard let anchorId = tiling.nearestNonSyntheticRowId(
                to: scroller.scrollY,
                syntheticIdPrefix: ACPTranscriptScrollerReconciler.syntheticIdPrefix
            ) else { return }
            // O(1) per tick: the row list is rebuilt only when the window
            // itself changes, and the id → index map is derived once per
            // rebuild. Same rows, same builder, same lookup the legacy list
            // uses.
            let globalIndex = currentRowLookup(host: host).transcriptIndex(for: anchorId)
                .flatMap { host.transcript.globalIndex(forLocalIndex: $0) }
            // Remember a bundle by its first tool call's stable id, not the
            // bundle row id: `restoreInitialPositionIfNeeded` re-resolves
            // whichever row shows that message, bundled or not.
            let rememberedId = ACPTranscriptToolCallGroup.firstMemberStableId(forGroupId: anchorId) ?? anchorId
            host.onRememberScrollAnchor(rememberedId, globalIndex, false)
        }

        /// Runs once per Coordinator lifetime, but only actually latches
        /// (`didRestoreInitialPosition = true`) once the outcome is
        /// definite. `__composer_spacer__` and other synthetic rows are
        /// unconditionally present in `rowSpecs`, so `tiling.rowCount > 0`
        /// alone is true on the very first `apply()` even with zero
        /// messages — gating on `hasNonSyntheticRow` too avoids latching
        /// before there's any real content to restore a position within.
        /// Both checks are required: `hasNonSyntheticRow` alone is not
        /// enough, because `makeNSView` builds the scroller at `frame:
        /// .zero` and `attach` calls `update(host:)` immediately, so the
        /// very first `update` always runs with `contentWidth == 0` — a
        /// width `reconciler.apply` deliberately defers on, leaving the
        /// tiling map empty even though `hasNonSyntheticRow` is already
        /// true from the spec list. Without also requiring
        /// `tiling.rowCount > 0`, a non-tail-following session with no
        /// remembered anchor would hit the "nothing to restore" branch
        /// below on that width-0 pass, latch, and call `scrollToBottom()`
        /// on an empty (zero-height) document — a no-op — permanently
        /// skipping the real restore once actual rows exist.
        /// Beyond that: tail-follow and "no remembered anchor" are definite
        /// outcomes (latch immediately); a remembered anchor that isn't yet
        /// in the tiling map (e.g. the render window hasn't reached it yet)
        /// is NOT definite — don't latch, so the next `update(host:)` (which
        /// runs on every relevant transcript/session change, mirroring the
        /// legacy path's retries on appear / viewport change / scroll
        /// signature / visibleHead) gets another chance to resolve it,
        /// instead of permanently falling back to `scrollToBottom()`.
        private func restoreInitialPositionIfNeeded() {
            guard !didRestoreInitialPosition, let host, let scroller,
                  hasNonSyntheticRow, tiling.rowCount > 0
            else { return }
            if host.session.followsTranscriptTail {
                didRestoreInitialPosition = true
                scroller.scrollToBottom()
                return
            }
            guard let anchor = host.rememberedScrollAnchor() else {
                // Nothing to restore — this is a definite final state.
                didRestoreInitialPosition = true
                scroller.scrollToBottom()
                return
            }
            // An anchor remembered as a tool call's own id may now be tiled
            // inside a bundle; align on the bundle row in that case.
            let anchorStableId = ACPTranscriptToolCallGroup.firstMemberStableId(forGroupId: anchor) ?? anchor
            let anchorRowId = currentRowLookup(host: host).rowId(forStableId: anchorStableId) ?? anchor
            guard let row = tiling.row(withId: anchorRowId) else {
                // Anchor exists but isn't resolvable yet; retry later
                // instead of latching onto a wrong fallback.
                return
            }
            didRestoreInitialPosition = true
            scroller.setScrollY(row.minY)
        }

        #if DEBUG
        /// Re-measures every mounted row, reproducing what streaming content
        /// does continuously (`acp-thought:`/`tc-*` rows invalidating their
        /// intrinsic size). This is the path that used to yank a scrolled-away
        /// reader back to the bottom.
        func remeasureMountedRowsForTesting() {
            guard let reconciler else { return }
            for id in reconciler.mountedRowIdsForTesting {
                reconciler.remeasureRow(id: id)
            }
        }

        func mountedRowViewForTesting(id: String) -> (any ACPTranscriptRowView)? {
            pool.mountedView(id: id)
        }

        var mountedRowCountForTesting: Int {
            reconciler?.mountedRowIdsForTesting.count ?? 0
        }

        var pendingLogicalTargetGlobalIndexForTesting: Int? {
            pendingLogicalTargetGlobalIndex
        }

        var topVisibleMessageIdForTesting: String? {
            guard let scroller else { return nil }
            return tiling.nearestNonSyntheticRowId(
                to: scroller.scrollY,
                syntheticIdPrefix: ACPTranscriptScrollerReconciler.syntheticIdPrefix
            )
        }

        /// Writes tool-call bundle expand state exactly as the row's own
        /// disclosure button does, so a test can exercise an expanded (and
        /// therefore tall) group without simulating a real click. Works
        /// both before the first `attach` (seeding) and after (the store's
        /// `onChange` re-tiles the mounted row).
        func setToolCallGroupExpandedForTesting(_ expanded: Bool, memberStableIds: [String]) {
            toolCallGroupExpansionSeeds.setExpanded(expanded, members: memberStableIds)
        }

        /// Invokes the debounce-timer-driven window-compaction path
        /// synchronously, so a test doesn't have to wait out a real
        /// `scrollSettleTimer` interval.
        func settleUserScrollForTesting() {
            settleUserScroll()
        }

        /// A mounted row's exact on-screen frame, so a test can compute a
        /// precise scroll target inside it (e.g. a fraction through a
        /// folded tool-call group's real measured height) instead of
        /// guessing from assumed row sizes.
        func rowFrameForTesting(id: String) -> (minY: CGFloat, height: CGFloat)? {
            tiling.row(withId: id).map { ($0.minY, $0.height) }
        }

        /// The logical (fractional global message) position the minimap and
        /// logical scrollbar would report for a scroll offset, so a test can
        /// sweep a range of offsets and assert the mapping stays monotonic.
        func globalMessagePositionForTesting(at y: CGFloat) -> CGFloat? {
            globalMessagePosition(at: y)
        }
        #endif
    }
}

extension ACPTranscriptScroller {
    nonisolated static func headStepThreshold(viewportHeight: CGFloat) -> CGFloat {
        max(1500, viewportHeight * 2)
    }

    /// `hasPendingHeadStep` is the caller's latch for "a step was already
    /// requested and its compensating update hasn't landed yet" — see the
    /// call site in `Coordinator.handleScroll`.
    ///
    /// Deliberately NOT gated on `ACPUserScrollEvent.isUserDriven`, unlike the
    /// tail-follow pause decision next to it. `NSApp.currentEvent` is only the
    /// scroll event while the bounds change is happening inside event
    /// dispatch, and with `NSScrollView`'s responsive scrolling most of them
    /// are not: measured against the live app, 1176 of 1209 scroll ticks
    /// during ordinary trackpad paging (97%) classified as NOT user-driven.
    /// Gating pagination on that flag meant reaching the top of the render
    /// window and then waiting — a second or more — for a tick to coincide
    /// with a recognizable fresh event before older messages loaded at all.
    ///
    /// The gate is right for PAUSING tail-follow, where a false positive
    /// stops the follow mid-stream and is user-visible (see
    /// `ACPUserScrollEvent`'s doc comment), and it stays there. It buys
    /// nothing here: the worst a false positive can do is widen the render
    /// window slightly early, which is the direction this wants to err in
    /// anyway. What actually bounds the work is geometry — a step only fires
    /// while the viewport is within `threshold` of the window's top, and each
    /// step's compensation pushes the offset back down by the height it
    /// grafted in, so the window stops growing as soon as there is
    /// `threshold`-worth of loaded history above the viewport. The legacy
    /// path paginated from a geometry sentinel coming into view for the
    /// same reason.
    nonisolated static func shouldStepHeadBack(
        visibleHead: Int, scrollY: CGFloat, threshold: CGFloat,
        hasPendingHeadStep: Bool = false
    ) -> Bool {
        visibleHead > 0 && scrollY < threshold && !hasPendingHeadStep
    }

    /// Mirrors the legacy path's bottom-geometry rule: a bounds change
    /// within the bottom threshold only pages the hidden tail
    /// while the viewport is actually moving DOWN through the document (in
    /// this flipped, top-down coordinate space, that means `newScrollY`
    /// increasing past `previousScrollY`). Without this, browsing upward
    /// while near the bottom threshold — e.g. a non-tail-following session
    /// with hidden newer messages — would advance `visibleTail` and
    /// synchronously measure another chunk of rows on every tick, which is
    /// exactly the unnecessary synchronous work this scroller exists to
    /// avoid. `previousScrollY` is `nil` only before the first reported
    /// scroll offset, in which case direction is unknown and paging is
    /// withheld.
    ///
    /// Like `shouldStepHeadBack`, this is not gated on
    /// `ACPUserScrollEvent.isUserDriven` — see that method's doc comment for
    /// why the flag is close to useless under responsive scrolling. The
    /// downward-movement requirement below is the intent signal here, and it
    /// is a geometric one: a viewport that is not moving down through the
    /// document does not page in newer messages, whatever the event stream
    /// happened to look like.
    nonisolated static func shouldStepTailForward(
        visibleTail: Int, messageCount: Int, distanceFromBottom: CGFloat,
        threshold: CGFloat,
        previousScrollY: CGFloat?, newScrollY: CGFloat
    ) -> Bool {
        guard visibleTail < messageCount, distanceFromBottom < threshold,
              let previousScrollY
        else { return false }
        return newScrollY > previousScrollY + ACPScrollDirectionClassifier.upwardEpsilon
    }
}

// MARK: - Synthetic row content

/// Verbatim port of the legacy transcript path's streaming caret.
private struct StreamingCaret: View {
    @State private var on = false
    @Environment(\.theme) private var theme
    var body: some View {
        RoundedRectangle(cornerRadius: 1) // design-literal: 2pt-wide streaming caret
            .fill(theme.color("accent"))
            .opacity(on ? 1 : 0)
            .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

/// Verbatim port of the legacy transcript path's context-recovery row.
private struct ContextRecoveryRow: View {
    let status: ACPSession.ContextRecoveryStatus
    let onRetry: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: 8) {
            switch status {
            case .restoring, .sendingTranscript:
                Spinner(lineWidth: 1.5)
                    .frame(width: 12, height: 12)
            case .restored:
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(theme.color("accent"))
            case .failed:
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                    .foregroundStyle(theme.color("warn"))
            }

            Text(Self.text(for: status))
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-muted"))

            if case .failed = status {
                Button("Retry") {
                    onRetry()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .background(
            RoundedRectangle(cornerRadius: scale.radius.medium, style: .continuous)
                .fill(theme.color("bg-2").opacity(0.5))
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func text(for status: ACPSession.ContextRecoveryStatus) -> String {
        switch status {
        case .restoring:
            return "Restoring model context..."
        case .sendingTranscript:
            return "Restoring model context from transcript..."
        case .restored:
            return "Transcript restored as model context."
        case .failed(let message):
            return message
        }
    }
}

/// The loading state of an Alas action's prompt card, such as Ship reading
/// the branch or stack before its prompt is sent.
private struct PreparingAppActionRow: View {
    let status: String
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(spacing: 8) {
            Spinner(lineWidth: 1.5)
                .frame(width: 12, height: 12)
            Text(status)
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-muted"))
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .background(
            RoundedRectangle(cornerRadius: scale.radius.medium, style: .continuous)
                .fill(theme.color("bg-2").opacity(0.5))
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
