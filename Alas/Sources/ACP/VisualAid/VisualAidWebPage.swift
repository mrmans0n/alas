import AppKit
import SwiftUI
import WebKit

/// One visual aid's page: a WKWebView with a non-persistent data store, served
/// only by its scheme handler, plus an isolated bridge that reports height,
/// `data-choice` clicks and link clicks.
@MainActor
@Observable
final class VisualAidWebPage: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Status: Equatable {
        case loading
        case ready
        case sandboxFailed
        case stopped(canReload: Bool)
    }

    static let maxCrashes = 3
    @ObservationIgnored private static let bridgeWorld = WKContentWorld.world(name: RemoteVisualAidWebPolicy.bridgeWorldName)
    @ObservationIgnored private static var compiledRules: Task<WKContentRuleList?, Never>?
    @ObservationIgnored private static var compiledLockedRules: Task<WKContentRuleList?, Never>?

    @ObservationIgnored let webView: VisualAidWKWebView
    /// True once a question visual's network is shut; always false for visuals without a question.
    private(set) var isLocked = false
    @ObservationIgnored private let locksNetworkAfterLoad: Bool
    @ObservationIgnored private let networkLockDeadline: Duration
    @ObservationIgnored private var loadingRules: WKContentRuleList?
    @ObservationIgnored private var lockedRules: WKContentRuleList?
    @ObservationIgnored private var lockDeadline: Task<Void, Never>?
    private(set) var status: Status = .loading
    private(set) var contentHeight: CGFloat = VisualAidWebPolicy.minCardHeight
    @ObservationIgnored var onChoice: (String) -> Void = { _ in }
    @ObservationIgnored var openExternal: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// False while a question is open: a link click would otherwise reach the browser, and its URL could
    /// carry the user's choice out before they submit. The page's own links do nothing until then.
    @ObservationIgnored var externalLinksEnabled = true
    @ObservationIgnored private let visualID: UUID
    @ObservationIgnored private let schemeHandler: VisualAidSchemeHandler
    @ObservationIgnored private var crashes = 0
    @ObservationIgnored private var isClosed = false
    /// True once the document has committed. Before that the only request in flight is the document itself,
    /// which locking must not cancel.
    @ObservationIgnored private var hasCommitted = false
    /// Theme variables baked into a fragment's frame; nil for a full document, which is served unmodified.
    @ObservationIgnored private let documentThemeVariables: [String: String]?
    @ObservationIgnored private var themeVariables: [String: String]
    /// The theme the page is drawn in: the one it opened with, or the last `applyTheme`.
    @ObservationIgnored private(set) var theme: Theme

    /// `layoutVariables` (the transcript's font, from `VisualAidWebPolicy.layoutVariables`) travel with the
    /// theme's colours: baked into a fragment's frame and pushed again by `applyTheme`.
    /// `initialHeight` is the height the visual last laid out at, so a page reopened on scroll-back starts
    /// at its own size instead of growing from `minCardHeight` once it loads.
    init(
        visualID: UUID, html: String, theme: Theme, layoutVariables: [String: String] = [:],
        initialHeight: CGFloat? = nil,
        locksNetworkAfterLoad: Bool,
        presentation: ACPVisualAid.Presentation = .card,
        networkLockDeadline: Duration = RemoteVisualAidWebPolicy.networkLockDeadline
    ) {
        self.locksNetworkAfterLoad = locksNetworkAfterLoad
        self.networkLockDeadline = networkLockDeadline
        self.visualID = visualID
        if let initialHeight { contentHeight = initialHeight }
        let variables = Self.variables(theme: theme, layoutVariables: layoutVariables)
        let isFullDocument = RemoteVisualAidWebPolicy.isFullDocument(html)
        documentThemeVariables = isFullDocument ? nil : variables
        // A full document drawn over the theme background rather than WebKit's white.
        let addsDocumentDefaults = isFullDocument && presentation == .embedded
        themeVariables = variables
        self.theme = theme
        schemeHandler = VisualAidSchemeHandler(
            visualID: visualID,
            document: RemoteVisualAidWebPolicy.document(
                html: html,
                themeVariables: variables,
                frameTemplate: VisualAidFrameTemplate.html,
                presentation: presentation
            )
        )
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: RemoteVisualAidWebPolicy.scheme)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // WebKit skips user scripts in srcdoc frames, so the lockdown script alone
        // leaves `RTCPeerConnection` in them; switch WebRTC off at the engine too,
        // and never load the document if that did not take.
        let peerConnectionDisabled = Self.disablePeerConnection(on: configuration.preferences)
        let webView = VisualAidWKWebView(frame: .zero, configuration: configuration)
        webView.blocksInteraction = locksNetworkAfterLoad
        self.webView = webView
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.allowsLinkPreview = false
        if presentation == .embedded {
            // Part of the reply, not a card: nothing opaque behind the page, before or after it loads.
            webView.setValue(false, forKey: "drawsBackground")
            webView.underPageBackgroundColor = .clear
        }
        super.init()
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(
            source: RemoteVisualAidWebPolicy.pageLockdownScript,
            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        if addsDocumentDefaults {
            controller.addUserScript(WKUserScript(
                source: Self.documentDefaultsScript(variables),
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.bridgeWorld))
        }
        controller.addUserScript(WKUserScript(
            source: RemoteVisualAidWebPolicy.bridgeScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Self.bridgeWorld))
        // Removed in `close`; the controller retains its handler.
        controller.add(self, contentWorld: Self.bridgeWorld, name: RemoteVisualAidWebPolicy.bridgeHandlerName)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.onPointerMoved = { [weak self] point in self?.reportPointer(point) }
        guard peerConnectionDisabled else {
            status = .sandboxFailed
            return
        }
        Task { await load() }
    }

    /// Switches WebRTC off through WebKit's private preference and reads it back.
    /// False when the setter is missing or the value did not stick.
    static func disablePeerConnection(on preferences: WKPreferences) -> Bool {
        guard preferences.responds(to: NSSelectorFromString("_setPeerConnectionEnabled:")) else { return false }
        preferences.setValue(false, forKey: "peerConnectionEnabled")
        return preferences.value(forKey: "peerConnectionEnabled") as? Bool == false
    }

    /// Loads the document once the content rules are in place; without them it never loads. A question
    /// visual also needs the locked rules compiled up front, so locking later cannot fail halfway.
    private func load() async {
        guard let rules = await Self.contentRuleList() else {
            status = .sandboxFailed
            return
        }
        if locksNetworkAfterLoad {
            guard let locked = await Self.lockedRuleList() else {
                status = .sandboxFailed
                return
            }
            lockedRules = locked
        }
        guard !isClosed else { return }
        loadingRules = rules
        webView.configuration.userContentController.add(rules)
        if locksNetworkAfterLoad { startLockDeadline() }
        webView.load(URLRequest(url: RemoteVisualAidWebPolicy.documentURL(visualID: visualID)))
    }

    private static func contentRuleList() async -> WKContentRuleList? {
        // One decision per app run: a failed compilation is remembered, not retried by every card.
        if let compiledRules { return await compiledRules.value }
        let task = Task { @MainActor in
            try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: RemoteVisualAidWebPolicy.contentRuleListIdentifier,
                encodedContentRuleList: RemoteVisualAidWebPolicy.contentRules)
        }
        compiledRules = task
        return await task.value
    }

    private static func lockedRuleList() async -> WKContentRuleList? {
        if let compiledLockedRules { return await compiledLockedRules.value }
        let task = Task { @MainActor in
            try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: RemoteVisualAidWebPolicy.lockedContentRuleListIdentifier,
                encodedContentRuleList: RemoteVisualAidWebPolicy.lockedContentRules)
        }
        compiledLockedRules = task
        return await task.value
    }

    /// Question visuals ignore choices until the network is locked.
    private var acceptsInput: Bool { !locksNetworkAfterLoad || isLocked }

    /// After a crash the same cycle runs again: a question visual gets its loading rules back and the
    /// network lock is undone, so the reloaded page can fetch its CDN resources and is locked again after.
    func reload() {
        guard !isClosed, case .stopped(true) = status else { return }
        if locksNetworkAfterLoad {
            guard let loadingRules, let lockedRules else {
                status = .sandboxFailed
                return
            }
            let controller = webView.configuration.userContentController
            controller.remove(lockedRules)
            controller.add(loadingRules)
            isLocked = false
            webView.blocksInteraction = true
            startLockDeadline()
        }
        status = .loading
        hasCommitted = false
        webView.load(URLRequest(url: RemoteVisualAidWebPolicy.documentURL(visualID: visualID)))
    }

    /// Shuts the network for a question visual: the locked rules go in before the loading rules come out,
    /// so there is no moment without a block-all list. False when the locked rules are unavailable (fails
    /// closed with `.sandboxFailed`); idempotent, and a no-op once closed or for visuals without a question.
    /// Internal so tests can lock at a moment they choose instead of racing the deadline.
    @discardableResult
    func lockNetwork() -> Bool {
        guard locksNetworkAfterLoad, !isClosed else { return true }
        guard !isLocked else { return true }
        guard let loadingRules, let lockedRules else {
            lockDeadline?.cancel()
            status = .sandboxFailed
            return false
        }
        lockDeadline?.cancel()
        lockDeadline = nil
        let controller = webView.configuration.userContentController
        controller.add(lockedRules)
        controller.remove(loadingRules)
        // The locked rules only refuse new requests; a load already admitted would stay open as a channel the
        // page could close selectively once it sees the user's choice. After `didFinish` this is a no-op.
        if hasCommitted { webView.stopLoading() }
        isLocked = true
        webView.blocksInteraction = false
        // Cancelling the stalled loads means no `didFinish` will follow, so a committed page is ready now.
        if hasCommitted, status == .loading { markReady() }
        return true
    }

    private func startLockDeadline() {
        lockDeadline?.cancel()
        let deadline = networkLockDeadline
        lockDeadline = Task { [weak self] in
            try? await Task.sleep(for: deadline)
            guard !Task.isCancelled else { return }
            self?.lockNetwork()
        }
    }

    func setSelected(_ ids: [String]) {
        guard !isClosed, status == .ready, acceptsInput else { return }
        webView.callAsyncJavaScript(
            "alasVisualSelect(ids)", arguments: ["ids": ids], in: nil, in: Self.bridgeWorld, completionHandler: nil)
    }

    private func reportPointer(_ point: CGPoint) {
        guard !isClosed, status == .ready else { return }
        webView.callAsyncJavaScript(
            "alasVisualPointer(x, y)", arguments: ["x": point.x, "y": point.y],
            in: nil, in: Self.bridgeWorld, completionHandler: nil)
    }

    func applyTheme(_ theme: Theme, layoutVariables: [String: String] = [:]) {
        self.theme = theme
        themeVariables = Self.variables(theme: theme, layoutVariables: layoutVariables)
        guard !isClosed, status == .ready else { return }
        pushTheme()
    }

    private static func variables(theme: Theme, layoutVariables: [String: String]) -> [String: String] {
        PluginWebPolicy.cssVariables(theme).merging(layoutVariables) { _, layout in layout }
    }

    /// A full document drawn over the theme background draws its unstyled text in black. Before any of its
    /// own scripts or styles, this puts the theme variables and the theme's text colour first in `<head>`, in
    /// zero-specificity rules inside the earliest cascade layer, as iOS and RemoteWeb do: any rule of the
    /// document's own wins, layered or not, and the root's children stay as written. A document that paints
    /// its own background but sets no text colour gets one that reads on it instead
    /// (`RemoteVisualAidWebPolicy.readableTextFunction`). Later theme changes arrive through `pushTheme`,
    /// whose inline variables on the root outrank these.
    private static func documentDefaultsScript(_ variables: [String: String]) -> String {
        let declarations = variables.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value);" }.joined(separator: " ")
        let css = "@layer alas-defaults { :where(:root) { \(declarations) } :where(html) { color: var(--alas-text); } }"
        // A JSON string is a JS string literal, so the CSS reaches the page as data, never as script.
        let literal = (try? JSONEncoder().encode(css)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        // At document start the parser has made only the root; the head follows, and the style goes in once
        // it does, ahead of anything the document put there.
        return """
        (() => {
          \(RemoteVisualAidWebPolicy.readableTextFunction)
          \(RemoteVisualAidWebPolicy.installReadableTextFunction)
          const style = document.createElement('style');
          style.textContent = \(literal);
          const place = () => {
            if (!document.head) return false;
            document.head.prepend(style);
            alasInstallReadableText(style);
            return true;
          };
          if (place() || !document.documentElement) return;
          const observer = new MutationObserver(() => { if (place()) observer.disconnect(); });
          observer.observe(document.documentElement, { childList: true });
        })();
        """
    }

    private func pushTheme() {
        webView.callAsyncJavaScript(
            "alasVisualTheme(variables)", arguments: ["variables": themeVariables],
            in: nil, in: Self.bridgeWorld, completionHandler: nil)
    }

    /// The page as drawn now, with the theme it is drawn in, or nil unless it is loaded and on screen
    /// (WebKit cannot snapshot a page outside a window) and WebKit answers within `timeout`. The page is
    /// already outside the live-page budget while this runs, so a slow capture is abandoned, not awaited.
    func snapshot(timeout: Duration = .milliseconds(500)) async -> (image: NSImage, theme: Theme)? {
        guard !isClosed, status == .ready, webView.window != nil, !webView.bounds.isEmpty else { return nil }
        let theme = theme
        let webView = webView
        let image: NSImage? = await withCheckedContinuation { continuation in
            let once = VisualAidResumeOnce(continuation)
            webView.takeSnapshot(with: nil) { image, _ in once.resume(image) }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                once.resume(nil)
            }
        }
        guard let image, self.theme == theme else { return nil }
        return (image, theme)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        lockDeadline?.cancel()
        lockDeadline = nil
        let controller = webView.configuration.userContentController
        controller.removeAllScriptMessageHandlers()
        controller.removeAllUserScripts()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.onPointerMoved = { _ in }
    }

    // MARK: Bridge

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !isClosed, message.world.name == Self.bridgeWorld.name, message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any]
        else { return }
        if let height = body["height"] as? Double {
            contentHeight = max(0, CGFloat(height))
        } else if let edges = body["scrollEdges"] as? [String: Any] {
            webView.scrollEdges = .init(
                canScrollUp: edges["scrollUp"] as? Bool ?? false,
                canScrollDown: edges["scrollDown"] as? Bool ?? false)
        } else if let choice = body["choice"] as? String {
            guard acceptsInput else { return }
            onChoice(choice)
        } else if let link = body["open"] as? String, let url = PluginWebPolicy.externalLink(link) {
            openExternalLink(url)
        }
    }

    // MARK: Navigation

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = !isClosed && !navigationAction.shouldPerformDownload && RemoteVisualAidWebPolicy.allowsNavigation(
            to: navigationAction.request.url,
            mainFrame: navigationAction.targetFrame?.isMainFrame == true,
            visualID: visualID)
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        decisionHandler(!isClosed && navigationResponse.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isClosed else { return }
        if locksNetworkAfterLoad, !lockNetwork() { return }
        // Locking marks a committed page ready itself; `didFinish` then has nothing left to do.
        guard status != .ready else { return }
        markReady()
    }

    private func markReady() {
        status = .ready
        webView.reportPointer(force: true)
        // Fragments bake the theme into their frame; a full document is served unmodified, so it always gets
        // the theme pushed. Either way, replay any theme change made while it was loading or crashed.
        if themeVariables != documentThemeVariables {
            pushTheme()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        hasCommitted = true
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isClosed else { return }
        hasCommitted = false
        crashes += 1
        status = .stopped(canReload: crashes < Self.maxCrashes)
    }

    /// `target=_blank` and `window.open` never get a window; https targets open in the browser.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let text = navigationAction.request.url?.absoluteString, let url = PluginWebPolicy.externalLink(text) {
            openExternalLink(url)
        }
        return nil
    }

    /// The one exit to the browser, for both bridge link clicks and `window.open`.
    private func openExternalLink(_ url: URL) {
        guard externalLinksEnabled else { return }
        openExternal(url)
    }
}

/// Refuses every input path while a question visual still has its network open, so nothing reaches the
/// page as a trusted event: not a click (hit testing), not keyboard focus or key presses (a focused
/// link or button activates on Return or Space), and not accessibility activation (AXPress through the
/// web content's accessibility tree). `isHidden` would do the same in one switch, but it blanks the card
/// while it loads and lets WebKit pause rendering, which the height reports depend on.
final class VisualAidWKWebView: WKWebView {
    var blocksInteraction = false {
        didSet {
            guard blocksInteraction != oldValue else { return }
            if blocksInteraction {
                resignFocusIfHeld()
            }
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    override var acceptsFirstResponder: Bool {
        blocksInteraction ? false : super.acceptsFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        blocksInteraction ? false : super.becomeFirstResponder()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        blocksInteraction ? nil : super.hitTest(point)
    }

    /// Where the page can still scroll, as last reported by the bridge.
    var scrollEdges = VisualAidScrollRouting.Edges()
    /// The pointer in page coordinates, reported when the card moves under a still pointer (mounting, or the
    /// transcript scrolling it), which fires no DOM `mousemove`; the page's scroll edges depend on what is under it.
    var onPointerMoved: (CGPoint) -> Void = { _ in }
    private var lastReportedPointer: CGPoint?
    private var clipObservers: [any NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeEnclosingClipViews()
        reportPointer(force: true)
    }

    /// Block-based observers: Combine's NotificationCenter publisher retains `object`, which would form a
    /// web view -> clip view -> document view cycle.
    private func observeEnclosingClipViews() {
        removeClipObservers()
        guard window != nil else { return }
        var ancestor = superview
        while let view = ancestor {
            if let clipView = view as? NSClipView {
                clipView.postsBoundsChangedNotifications = true
                clipObservers.append(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reportPointer() }
                })
            }
            ancestor = view.superview
        }
    }

    private func removeClipObservers() {
        for observer in clipObservers { NotificationCenter.default.removeObserver(observer) }
        clipObservers.removeAll()
    }

    isolated deinit {
        removeClipObservers()
    }

    /// Reports where the pointer is over the page, when it is and has changed since the last report.
    func reportPointer(force: Bool = false) {
        guard let window else { return }
        var point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !isFlipped { point.y = bounds.height - point.y }
        guard bounds.contains(point), force || point != lastReportedPointer else { return }
        lastReportedPointer = point
        onPointerMoved(point)
    }
    private var scrollRouting = VisualAidScrollRouting()
    /// The undecided gesture's start (`.mayBegin`, `.began`), held until its owner is known.
    private var pendingScrollEvents: [NSEvent] = []

    /// The page scrolls only the gestures it can move; the rest go to the transcript, so a capped card
    /// never traps the transcript's scroll once its own content is at an edge.
    override func scrollWheel(with event: NSEvent) {
        let route = scrollRouting.route(
            phase: event.phase, momentumPhase: event.momentumPhase,
            deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY, edges: scrollEdges,
            timestamp: event.timestamp)
        guard case .deliver(let owner, let includingHeld) = route else {
            // Only the start is held, so the owner always receives it however long the touch stays still:
            // zero-motion stationary events carry nothing. A new start drops whatever an abandoned gesture
            // left held; `.began` legitimately follows its own `.mayBegin`.
            if event.phase.contains(.mayBegin) {
                pendingScrollEvents = [event]
            } else if event.phase.contains(.began) {
                if pendingScrollEvents.last?.phase.contains(.mayBegin) != true { pendingScrollEvents.removeAll() }
                pendingScrollEvents.append(event)
            }
            return
        }
        let events = (includingHeld ? pendingScrollEvents : []) + [event]
        pendingScrollEvents.removeAll()
        for pending in events {
            switch owner {
            case .page: super.scrollWheel(with: pending)
            case .transcript: nextResponder?.scrollWheel(with: pending)
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if !blocksInteraction { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        if !blocksInteraction { super.keyUp(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        if !blocksInteraction { super.flagsChanged(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        blocksInteraction ? false : super.performKeyEquivalent(with: event)
    }

    override func isAccessibilityElement() -> Bool {
        blocksInteraction ? false : super.isAccessibilityElement()
    }

    override func accessibilityChildren() -> [Any]? {
        blocksInteraction ? [] : super.accessibilityChildren()
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        blocksInteraction ? nil : super.accessibilityHitTest(point)
    }

    private func resignFocusIfHeld() {
        guard let window, let responder = window.firstResponder as? NSView,
              responder === self || responder.isDescendant(of: self)
        else { return }
        window.makeFirstResponder(nil)
    }
}

/// Decides who scrolls a wheel gesture over a visual aid: the page or the transcript around it. A phased
/// (trackpad) gesture is decided by its first non-zero delta and keeps that owner through momentum, so
/// no gesture is split between the two; a phaseless mouse wheel decides per event.
struct VisualAidScrollRouting: Equatable {
    enum Owner: Equatable { case page, transcript }

    struct Edges: Equatable {
        var canScrollUp = false
        var canScrollDown = false
    }

    enum Route: Equatable {
        /// A phased gesture that has not moved yet: hold the event until the gesture is decided.
        case hold
        /// Deliver the event to `owner`, after the held ones unless they belong to an abandoned gesture.
        case deliver(Owner, includingHeld: Bool)
    }

    private var owner: Owner?
    /// The start this view saw for the current gesture. A gesture that started over the transcript and slid
    /// onto the card belongs to the transcript for the rest of its life.
    private var seenStart: NSEvent.Phase?
    /// Who owned the gesture that just ended here, and when; only momentum that begins right after it inherits it.
    private var endedOwner: Owner?
    private var endedAt: TimeInterval = 0
    /// A gesture's momentum begins right after its `.ended`; momentum that begins later is another gesture's.
    static let momentumHandoff: TimeInterval = 0.1
    /// Who owns the momentum in flight. Momentum this view did not see begin (content scrolling the card
    /// under a still pointer) belongs to the transcript.
    private var momentumOwner: Owner?

    mutating func route(
        phase: NSEvent.Phase, momentumPhase: NSEvent.Phase, deltaX: CGFloat, deltaY: CGFloat, edges: Edges,
        timestamp: TimeInterval = 0
    ) -> Route {
        let moved = deltaX != 0 || deltaY != 0
        guard !phase.isEmpty || !momentumPhase.isEmpty else {
            endedOwner = nil
            return .deliver(moved ? Self.decide(deltaX: deltaX, deltaY: deltaY, edges: edges) : .transcript, includingHeld: true)
        }
        guard !phase.isEmpty else {
            if momentumPhase.contains(.began) {
                momentumOwner = timestamp - endedAt <= Self.momentumHandoff ? endedOwner : nil
            }
            endedOwner = nil
            let owner = momentumOwner ?? .transcript
            if momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled) { momentumOwner = nil }
            return .deliver(owner, includingHeld: true)
        }
        endedOwner = nil
        momentumOwner = nil
        let route = gestureRoute(phase: phase, moved: moved, deltaX: deltaX, deltaY: deltaY, edges: edges)
        if phase.contains(.ended) || phase.contains(.cancelled), case .deliver(let owner, _) = route {
            endedOwner = owner
            endedAt = timestamp
        }
        return route
    }

    private mutating func gestureRoute(
        phase: NSEvent.Phase, moved: Bool, deltaX: CGFloat, deltaY: CGFloat, edges: Edges
    ) -> Route {
        if phase.contains(.began) || phase.contains(.mayBegin) {
            owner = nil
            seenStart = phase.contains(.began) ? .began : .mayBegin
            return moved ? decided(deltaX: deltaX, deltaY: deltaY, edges: edges) : .hold
        }
        // A `.mayBegin` is only followed by `.began` or `.cancelled` here; any other phase means the touch
        // that sent it left the card and another gesture arrived mid-way.
        let foreign = seenStart == nil || (seenStart == .mayBegin && !phase.contains(.cancelled))
        if phase.contains(.ended) || phase.contains(.cancelled) { seenStart = nil }
        if foreign {
            seenStart = nil
            owner = .transcript
            return .deliver(.transcript, includingHeld: false)
        }
        if let owner { return .deliver(owner, includingHeld: true) }
        if moved { return decided(deltaX: deltaX, deltaY: deltaY, edges: edges) }
        // Stationary or changed without moving yet: keep waiting for the first movement.
        guard phase.contains(.ended) || phase.contains(.cancelled) else { return .hold }
        // Ended or cancelled without ever moving: let the transcript pair its begin and end.
        owner = .transcript
        return .deliver(.transcript, includingHeld: true)
    }

    private mutating func decided(deltaX: CGFloat, deltaY: CGFloat, edges: Edges) -> Route {
        let owner = Self.decide(deltaX: deltaX, deltaY: deltaY, edges: edges)
        self.owner = owner
        return .deliver(owner, includingHeld: true)
    }

    /// Sideways movement stays with the page; vertical goes to the page only while it can move that way.
    /// A positive `deltaY` scrolls toward the top.
    private static func decide(deltaX: CGFloat, deltaY: CGFloat, edges: Edges) -> Owner {
        if abs(deltaX) > abs(deltaY) { return .page }
        return (deltaY > 0 ? edges.canScrollUp : edges.canScrollDown) ? .page : .transcript
    }
}

/// Resumes a continuation with the first answer only: the snapshot or its timeout, whichever comes first.
@MainActor
private final class VisualAidResumeOnce {
    private var continuation: CheckedContinuation<NSImage?, Never>?

    init(_ continuation: CheckedContinuation<NSImage?, Never>) {
        self.continuation = continuation
    }

    func resume(_ image: NSImage?) {
        continuation?.resume(returning: image)
        continuation = nil
    }
}

/// What a visual looked like when its page last closed: its height, and an image when the page budget
/// evicted it while on screen. Shown in place of a paused page, and used to size a page that reopens.
@MainActor
final class VisualAidSnapshotStore {
    static let shared = VisualAidSnapshotStore()

    struct Entry {
        let height: CGFloat
        let image: NSImage?
        /// The theme the image was drawn in; an image from another theme is not shown.
        let theme: Theme
    }

    private let cache = NSCache<NSUUID, Box>()
    /// An evicted page stays live while its picture is taken, outside the page budget, so only this many
    /// captures run at once; other evictions close their page straight away and keep just its height.
    static let maxPendingCaptures = 1
    private var pendingCaptures = 0

    /// Claims a capture slot, or false when `maxPendingCaptures` are already running.
    func beginCapture() -> Bool {
        guard pendingCaptures < Self.maxPendingCaptures else { return false }
        pendingCaptures += 1
        return true
    }

    func endCapture() {
        pendingCaptures = max(0, pendingCaptures - 1)
    }

    private final class Box {
        let entry: Entry
        init(_ entry: Entry) { self.entry = entry }
    }

    init() {
        cache.countLimit = 64
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func entry(for visualID: UUID) -> Entry? {
        cache.object(forKey: visualID as NSUUID)?.entry
    }

    /// The image, only when it was drawn in `theme`.
    func image(for visualID: UUID, theme: Theme) -> NSImage? {
        guard let entry = entry(for: visualID), entry.theme == theme else { return nil }
        return entry.image
    }

    /// Keeps an earlier image when `image` is nil and the theme still matches, so closing a page that is
    /// already off screen does not drop the picture taken while it was visible.
    @discardableResult
    func record(_ visualID: UUID, height: CGFloat, image: NSImage?, theme: Theme) -> Entry {
        let kept = image ?? self.image(for: visualID, theme: theme)
        let entry = Entry(height: height, image: kept, theme: theme)
        // Retina backing: about 4 bytes per pixel at 2x.
        let cost = kept.map { Int($0.size.width * $0.size.height) * 16 } ?? 0
        cache.setObject(Box(entry), forKey: visualID as NSUUID, cost: cost)
        return entry
    }
}

@MainActor
private final class VisualAidSchemeHandler: NSObject, WKURLSchemeHandler {
    let visualID: UUID
    let document: Data

    init(visualID: UUID, document: Data) {
        self.visualID = visualID
        self.document = document
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let response = VisualAidWebPolicy.response(for: url, visualID: visualID, document: document)
        guard let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers)
        else {
            task.didFailWithError(URLError(.badServerResponse))
            return
        }
        task.didReceive(http)
        task.didReceive(response.body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

struct VisualAidWebSurface: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
