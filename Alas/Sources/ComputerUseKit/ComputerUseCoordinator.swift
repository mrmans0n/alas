import AlasCore
import CoreGraphics
import Foundation
import Observation
import os

/// An approval card: one per (session, app), shared by every call that waits on it.
public struct ComputerUsePendingApproval: Identifiable, Equatable {
    public let id: UUID
    public let sessionID: String
    public let app: ComputerUseAppIdentity
}

/// The drawn agent cursor the coordinator moves before each pointer input; `.none` draws nothing.
public struct ComputerUseCursor: Sendable {
    public var present: @MainActor @Sendable (ComputerUseWindow) -> Void
    /// Plays a cue and returns when its motion has finished.
    public var perform: @MainActor @Sendable (ComputerUseCursorCue) async -> Void
    /// Starts a cue and returns at once; a later cue or a dismiss ends it where it is.
    public var begin: @MainActor @Sendable (ComputerUseCursorCue) -> Void
    public var dismiss: @MainActor @Sendable () -> Void

    public init(
        present: @escaping @MainActor @Sendable (ComputerUseWindow) -> Void,
        perform: @escaping @MainActor @Sendable (ComputerUseCursorCue) async -> Void,
        begin: @escaping @MainActor @Sendable (ComputerUseCursorCue) -> Void,
        dismiss: @escaping @MainActor @Sendable () -> Void
    ) {
        self.present = present
        self.perform = perform
        self.begin = begin
        self.dismiss = dismiss
    }

    public static let none = ComputerUseCursor(present: { _ in }, perform: { _ in }, begin: { _ in }, dismiss: {})
}

/// Serves `computer_*` calls from ACP sessions: readiness, per-app approval,
/// the machine-wide driver lock, and the stop/turn/session lifecycle.
@MainActor
@Observable
public final class ComputerUseCoordinator {
    public private(set) var pendingApprovals: [ComputerUsePendingApproval] = []
    /// This process's active driver: published once a call holds the lock, so Stop shows
    /// during the first capture; kept by a successful screenshot or inspect.
    public private(set) var driver: (sessionID: String, app: ComputerUseAppIdentity)?
    /// Sessions the user stopped; only a resume clears them, not a session end or reconnect.
    public private(set) var stoppedSessions: Set<String> = []

    /// Finds a session's transcript, so a pending approval shows as awaiting permission.
    @ObservationIgnored public var transcript: (String) -> ACPTranscript? = { _ in nil }
    /// Whether a session has auto-run on: it then allows an app for the session instead of a card.
    @ObservationIgnored public var autoRun: (String) -> Bool = { _ in false }
    /// Tells a session which app auto-run allowed, where the card would have shown.
    @ObservationIgnored public var autoRunAllowed: (String, ComputerUseAppIdentity) -> Void = { _, _ in }

    /// `expired`: the turn ended with the card still up, so no answer can apply to it.
    private enum ApprovalOutcome { case answered, stopped, timedOut, cancelled, expired }

    private struct Waiter {
        var continuation: CheckedContinuation<ApprovalOutcome, Never>
        var timeout: Task<Void, Never>?
    }

    private let system: ComputerUseSystem
    private let access: ComputerUseAccess
    private let readiness: @MainActor () -> ComputerUseReadiness
    private let sessionLabel: @MainActor (String) -> String
    private let persistAlwaysAllowed: @MainActor (String) -> Void
    private let interrupt: @MainActor (String) async -> Void
    private let lockURL: URL
    private let approvalWait: Duration
    /// Takeover polling, the post-action settle and wait polling; tests drive time through it.
    private let sleep: @Sendable (Duration) async -> Void
    private let cursor: ComputerUseCursor
    /// Asks the user to look at Alas (the Dock icon bounces) for a pending approval card, which
    /// shows in its session and may be out of sight (`ComputerUseApprovalNudge`).
    private let attention: @MainActor () -> Void
    private let appIsActive: @MainActor () -> Bool
    private let now: @MainActor () -> Date
    /// Whether successful replies carry `timing_ms`, and an action's `settle_by`, read once per call.
    private let reportsTimings: @MainActor () -> Bool
    /// How long a batch's steps may take, given how long the call had run before them.
    private let stepsBudget: @MainActor (Duration) -> Duration
    /// When each card still up last asked for attention.
    @ObservationIgnored private var lastNudges: [UUID: Date] = [:]
    /// The session that last presented the cursor; its stop, turn end or session end dismisses it.
    @ObservationIgnored private var cursorSession: String?

    @ObservationIgnored private var lock: ComputerUseDriverLock?
    /// The session the lock was taken for; set before the system call, like `driver`.
    @ObservationIgnored private var lockSession: String?
    /// Calls per session past the lock and inside their system call, so a failing
    /// call never drops the lock under a sibling that is still capturing.
    @ObservationIgnored private var lockedCalls: [String: Int] = [:]
    /// A release asked for while the holder still had calls capturing: it happens when
    /// the last one exits, so nobody else captures while a stopped call still reads the screen.
    @ObservationIgnored private var deferredRelease: ComputerUseDriverLock?
    /// The app of the lock holder's last successful call; a failed call falls back to it.
    @ObservationIgnored private var confirmedApp: ComputerUseAppIdentity?
    @ObservationIgnored private var waiters: [UUID: [UUID: Waiter]] = [:]
    /// Bumped on stop and session end, so an in-flight call notices it was overtaken.
    @ObservationIgnored private var epochs: [String: Int] = [:]
    /// Streaming states replaced by `.awaitingPermission` while a card is up.
    @ObservationIgnored private var priorStreamingStates: [String: ACPSession.StreamingState] = [:]
    /// Calls the MCP bridge tagged with a call id, so its cancellation can stop them.
    @ObservationIgnored private var calls: [CallKey: Task<AlasCLIResponse, Never>] = [:]

    private struct CallKey: Hashable {
        var sessionID: String
        var callID: String
    }

    /// What the agent last saw of a window in a session: element refs and the screenshot geometry.
    @ObservationIgnored private var snapshots: [SnapshotKey: Snapshot] = [:]
    /// Bumped at turn end, stop and session end: refs and screenshots from before count as missing,
    /// and a call still in flight from then can't write them back.
    @ObservationIgnored private var generations: [String: Int] = [:]
    /// Cancellation flags of the inputs being delivered, set by a stop or session end.
    @ObservationIgnored private var inputFlags: [String: [CancelFlag]] = [:]
    /// Windows of background apps an input made key, per session and window id: each is handed
    /// back once its action settled, or at the stop, turn end or session end that cut it short.
    @ObservationIgnored private var backgroundKeyed: [String: [UInt32: ComputerUseWindow]] = [:]
    /// What the first contact of Chromium and Electron processes came to
    /// (`ComputerUseWebContent.FirstContact`). A relaunched app that got its old pid back is
    /// another process.
    @ObservationIgnored private var wokenWebContent: [WokenProcess: ComputerUseWebContent.FirstContact] = [:]
    /// Per session, the apps whose AXEnhancedUserInterface Alas turned on: turned off again at its
    /// stop, turn end or session end.
    @ObservationIgnored private var enhancedUserInterface: [String: [Int32: ComputerUseAppIdentity]] = [:]
    /// Per session, the pids of the apps whose notifications its reads had recorded: no longer
    /// recorded after the stop, turn end or session end of the last session using the app.
    @ObservationIgnored private var observedApps: [String: Set<Int32>] = [:]
    /// Per pid, when recent inputs were being delivered and settled, whichever session sent them:
    /// what the app posted then doesn't count as background for the next one's settle. Forgotten
    /// when the app is no longer observed.
    @ObservationIgnored private var inputActivity: [Int32: [ClosedRange<ContinuousClock.Instant>]] = [:]

    /// A process by pid and start time (`ComputerUseSystem.processStart`), nil when unreadable.
    private struct WokenProcess: Hashable {
        var pid: Int32
        var start: TimeInterval?
    }

    private struct SnapshotKey: Hashable {
        var sessionID: String
        var windowID: UInt32
    }

    private struct Snapshot {
        var generation: Int
        /// A recycled window id belongs to another app; its old refs don't apply.
        var pid: Int32
        var refs: [String: ElementRef] = [:]
        var handles = ComputerUseAXHandles()
        /// Which ref each element of `handles` goes by, so a later read gives it the same one.
        var refTable = ComputerUseRefTable()
        var lastScreenshot: (frame: CGRect, scale: CGFloat)?
        /// A read of the window showed web content, a recorded one or not (the read before an
        /// input counts): a later read without it lacks it (`ComputerUseWebContent.mayLackContent`).
        var showedWebContent = false
        /// The agent's picture of the window: each ref it was sent, with a hash of the element as
        /// last sent. Only a reply that reached the agent adds to it (`withDriverLock`), never a
        /// read. Dropping the window's refs empties it (`dropRefs`), which is always safe: the next
        /// action then lists the window whole.
        var sent: [String: Int] = [:]
        /// Counts the writes of `sent`: a call it moved under can't answer with changes.
        var sentVersion = 0
    }

    /// An element as read: an action re-checks it before using the handle, since an app may
    /// reuse a row's element for different content.
    private struct ElementRef {
        var handle: Int
        var role: String
        var title: String?
        /// Where the element was when read, relative to its window's origin, so the cursor finds it
        /// after the window moved.
        var localFrame: CGRect
        /// The frame of its nearest scroll area at read time, window-relative too, which clips
        /// where pointer input lands on it.
        var localScrollArea: CGRect?
        /// Its depth in the window's tree, and whether it is a list or table row or inside one,
        /// for `ComputerUseBackgroundDrag.startsInItem`.
        var depth = 0
        var inRow = false
        /// Listed to the agent at some point: a later read that doesn't list it must still find
        /// the element the agent saw there, not whatever took its place.
        var shown: Bool
        /// The table `handle` indexes when it isn't its snapshot's: set for a candidate kept from
        /// the read before (`readState`).
        var ownHandles: ComputerUseAXHandles?

        /// The element's frame in global points, with its window where it is now.
        func frame(in window: ComputerUseWindow) -> CGRect {
            localFrame.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        }

        /// What shows of the element, as the event route clips it: the window and its scroll area.
        func clips(in window: ComputerUseWindow) -> [CGRect] {
            [window.frame] + [localScrollArea?.offsetBy(dx: window.frame.minX, dy: window.frame.minY)].compactMap { $0 }
        }
    }

    /// The session state a call started in.
    private struct CallContext {
        var sessionID: String
        var epoch: Int
        var generation: Int
        /// Where the call's time went, when `reportsTimings` is on; nil otherwise.
        var timings: TimingsBox?
        var baselines: BaselineBox
        /// When the call began, on the host for a batch in a VM (`ComputerUseCommand.elapsedMS`).
        var began = ContinuousClock.now
        /// What the refs of a batch's steps named when it began; nil for every other call.
        var pins: PinBox?
        /// Whether a depth-limited read's warning says how to read deeper; off in a batch, whose
        /// steps take neither a max_depth nor a query.
        var depthHints = true
    }

    /// The elements a batch's steps name by ref, held for the whole call: the read after each step
    /// replaces the window's refs, and may not reach an element the agent got from a deeper one.
    @MainActor
    private final class PinBox {
        var elements: [String: (handles: ComputerUseAXHandles, element: ElementRef)] = [:]
    }

    /// One call's phase timings, shared by the copies of its context.
    @MainActor
    private final class TimingsBox {
        let start = ContinuousClock.now
        var timings = ComputerUsePhaseTimings()

        /// The reply's `timing_ms`, with `total` measured from the call's start.
        func payload() -> [String: Int] { timings.payload(total: ContinuousClock.now - start) }
    }

    /// What the agent will have been sent about each window once the call's reply reaches it, by
    /// window id, shared by the copies of the call's context.
    @MainActor
    private final class BaselineBox {
        var pending: [UInt32: (window: ComputerUseWindow, sent: [String: Int])] = [:]
    }

    static let resultLimit = 12 * 1024 * 1024

    public init(
        system: ComputerUseSystem,
        access: ComputerUseAccess,
        readiness: @escaping @MainActor () -> ComputerUseReadiness,
        sessionLabel: @escaping @MainActor (String) -> String,
        persistAlwaysAllowed: @escaping @MainActor (String) -> Void,
        interrupt: @escaping @MainActor (String) async -> Void,
        lockURL: URL = ComputerUseDriverLock.defaultURL,
        approvalWait: Duration = .seconds(50),
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        cursor: ComputerUseCursor = .none,
        attention: @escaping @MainActor () -> Void = {},
        appIsActive: @escaping @MainActor () -> Bool = { false },
        now: @escaping @MainActor () -> Date = { Date() },
        reportsTimings: @escaping @MainActor () -> Bool = { false },
        stepsBudget: @escaping @MainActor (Duration) -> Duration = { ComputerUseSteps.budget(elapsedBeforeSteps: $0) }
    ) {
        self.system = system
        self.access = access
        self.readiness = readiness
        self.sessionLabel = sessionLabel
        self.persistAlwaysAllowed = persistAlwaysAllowed
        self.interrupt = interrupt
        self.lockURL = lockURL
        self.approvalWait = approvalWait
        self.sleep = sleep
        self.cursor = cursor
        self.attention = attention
        self.appIsActive = appIsActive
        self.now = now
        self.reportsTimings = reportsTimings
        self.stepsBudget = stepsBudget
    }

    /// A launched Chromium or Electron app's first contact (`wakeWebContent`), when its front
    /// window shows no web content yet; true when it waited.
    private func awaitWebContent(afterOpening window: ComputerUseWindow, context: CallContext) async throws -> Bool {
        observeEvents(of: window.app, context: context)
        return try await wakeWebContent(window, shown: nil, context: context)
    }

    /// Whether the window shows a web area with content, as the wait for it looks
    /// (`ComputerUseSystem.showsWebContent`, else a tree read); a look cut short counts for what
    /// it found.
    private func probeWebContent(_ window: ComputerUseWindow) async throws -> Bool {
        if let shows = system.showsWebContent { return try await shows(window) }
        return ComputerUseWebContent.hasWebContent(try await system.axTree(
            window, ComputerUseCommand.maxDepthLimit, ComputerUseWebContent.probeNodes, Self.webContentReadLimit).root)
    }

    /// A Chromium or Electron app's first contact, when its window (`shown`, as the call read it;
    /// nil to probe it) has no web content and the process is due a try
    /// (`ComputerUseWebContent.needsWake`). A probe that finds content ends it there. Otherwise it
    /// asks for the tree with `AXManualAccessibility`, or, a Chromium browser without that
    /// attribute, with `AXEnhancedUserInterface`, which is turned off again at the turn's end, and
    /// probes every `webContentPoll` until a web area has content, for at most `contentDeadline`,
    /// setting the attribute again halfway and once the content shows, which then gets a moment
    /// to fill in. True when it waited, or when the probe found content the call's read lacked:
    /// either way the caller reads again.
    private func wakeWebContent(_ window: ComputerUseWindow, shown: ComputerUseAXNode?, context: CallContext) async throws -> Bool {
        let app = window.app
        let process = WokenProcess(pid: app.pid, start: system.processStart(app.pid))
        func due(_ showsContent: Bool) -> Bool {
            ComputerUseWebContent.needsWake(
                acceptsManualAccessibility: system.usesManualAccessibility(app.pid), bundleID: app.bundleID,
                wakesAgain: ComputerUseWebContent.wakesAgain(after: wokenWebContent[process], now: now()),
                showsContent: showsContent)
        }
        if let shown, !due(ComputerUseWebContent.hasWebContent(shown)) { return false }
        // The call's own read can stop in the browser's toolbar; the probe looks for the content.
        var found = try await probeWebContent(window)
        guard due(found) else {
            guard found else { return false }
            wokenWebContent[process] = .complete
            // Content that showed since the call's read gets read again with the call's caps.
            return shown != nil
        }
        // The attribute being asked with, and once one took, the one the wait asks again with.
        var pending = ComputerUseWebContent.manualAccessibility
        var accepted: String?
        var asking = true
        let clock = ContinuousClock()
        let start = clock.now
        var slept = Duration.zero
        var reasserted = false
        while true {
            // A set that failed in a way that may pass (an app still starting) is tried at every
            // poll, within the deadline; an attribute the app lacks falls back at once.
            while asking, accepted == nil {
                let wake = try await setWebContent(pending, of: app, context: context)
                Self.log.notice("web content wake: pid \(app.pid, privacy: .public) \(app.bundleID ?? "-", privacy: .public) \(pending, privacy: .public) \(String(describing: wake.result), privacy: .public) error \(Int(wake.error ?? 0), privacy: .public) turnedOn \(wake.turnedOn, privacy: .public)")
                switch ComputerUseWebContent.next(after: wake.result, of: pending, bundleID: app.bundleID) {
                case .accepted: accepted = pending
                case .fallBack(let attribute):
                    pending = attribute
                    continue
                case .waitOnly: asking = false
                case .retry: break
                }
                break
            }
            let waited = max(slept, clock.now - start)
            guard ComputerUseWebContent.keepsWaiting(showsContent: found, waited: waited) else { break }
            if let accepted, ComputerUseWebContent.reasserts(waited: waited, reasserted: reasserted) {
                reasserted = true
                _ = try await setWebContent(accepted, of: app, context: context)
            }
            await sleep(Self.webContentPoll)
            slept += Self.webContentPoll
            try checkStillActive(context)
            found = try await probeWebContent(window)
        }
        Self.log.notice("web content wait: pid \(app.pid, privacy: .public) content \(found, privacy: .public) after \((clock.now - start).description, privacy: .public)")
        if found {
            // Asked once more as the content shows, and given a moment to fill in.
            if let accepted { _ = try await setWebContent(accepted, of: app, context: context) }
            await sleep(ComputerUseWebContent.contentSettle)
            try checkStillActive(context)
            wokenWebContent[process] = .complete
        } else {
            let attempts = if case .timedOut(let attempts, _) = wokenWebContent[process] { attempts } else { 0 }
            wokenWebContent[process] = .timedOut(attempts: attempts + 1, at: now())
        }
        return true
    }

    /// Sets a web content attribute, the first time and every time after: never once the call
    /// was stopped, and an `AXEnhancedUserInterface` Alas turned on is recorded for the turn's
    /// end, or, the call stopped during the set, turned off again at once.
    private func setWebContent(
        _ attribute: String, of app: ComputerUseAppIdentity, context: CallContext
    ) async throws -> ComputerUseWebContent.Wake {
        try checkStillActive(context)
        let wake = await system.wakeWebContent(app, attribute)
        if wake.turnedOn, attribute == ComputerUseWebContent.enhancedUserInterface {
            // A stop, turn end or session end during the set already restored what it found:
            // this one is turned off at once instead of waiting for a lifecycle hook that ran.
            guard (try? checkStillActive(context)) != nil else {
                await system.restoreWebContent(app, attribute)
                try checkStillActive(context)
                throw CancellationError()
            }
            enhancedUserInterface[context.sessionID, default: [:]][app.pid] = app
        }
        try checkStillActive(context)
        return wake
    }

    /// The approval card's reason line: one approval covers seeing and operating the app.
    public static func approvalReason(appName: String) -> String {
        "It can see and operate \(appName): read its controls, click, type and press keys."
    }

    /// The transcript line that stands in for the card auto-run answered.
    public static func autoRunNotice(appName: String) -> String {
        "Allowed \(appName) for this session (auto-run)"
    }

    // MARK: - Errors

    enum Message {
        static let stopped = "computer_stopped: The user stopped computer use for this session. Ask them to resume it from the session's computer use badge."
        static let cancelled = "computer_cancelled: The call was cancelled."
        static let limit = "computer_limit: The result exceeds the response limit. Inspect with a query or a smaller limit."
        static func blocked(_ app: ComputerUseAppIdentity) -> String { "computer_blocked: \(app.name) can't be used by agents." }
        static func credentialPrompt(_ app: ComputerUseAppIdentity) -> String {
            "computer_blocked: A system password prompt is showing in \(app.name); ask the user to answer it."
        }
        static func credentialPromptAfterInput(_ app: ComputerUseAppIdentity) -> String {
            "The input was delivered, and now a system password prompt is showing in \(app.name), so its elements are "
                + "withheld; ask the user to answer it."
        }
        static func denied(_ app: ComputerUseAppIdentity) -> String { "computer_denied: The user denied access to \(app.name) for this turn." }
        static func approvalPending(_ app: ComputerUseAppIdentity) -> String {
            "computer_approval_pending: Waiting for the user to approve \(app.name). Try again after they answer."
        }
        static func busy(_ label: String) -> String {
            "computer_busy: Another session is using the computer (\(label)). Try again when it finishes."
        }
        static func windowUnreadable(_ id: UInt32) -> String {
            "computer_window_not_found: Window \(id) isn't a window agents can use; it may be a sheet. Inspect its parent "
                + "window, which holds the sheet's elements."
        }
        static func windowNotFound(_ id: UInt32) -> String {
            "computer_window_not_found: No on-screen window \(id). Call computer_apps again."
        }
        static func captureFailed(_ reason: String) -> String { "computer_capture_failed: \(reason)" }
        static func stale(_ ref: String, windowID: UInt32) -> String {
            "computer_stale: The element ref \(ref) is no longer valid. Call computer_inspect on window \(windowID) again."
        }
        static func needsScreenshot(_ windowID: UInt32) -> String {
            "computer_needs_screenshot: x/y are pixels in a screenshot of window \(windowID). Call computer_screenshot first."
        }
        static func outOfBounds(_ windowID: UInt32) -> String { "computer_out_of_bounds: The point is outside window \(windowID)." }
        static func screenshotMoved(_ windowID: UInt32) -> String {
            "computer_out_of_bounds: Window \(windowID) moved or resized since its screenshot. Call computer_screenshot again."
        }
        static func userActive(_ app: ComputerUseAppIdentity) -> String {
            "computer_user_active: The user is using \(app.name) right now. Try again in a moment."
        }
        /// Everything may really be hidden or minimized, so it's a warning, not an error.
        static let noVisibleWindows =
            "No app windows are visible. If macOS is showing a Screen Recording prompt, ask the user to answer it, then retry."
        static let userActiveElsewhere = "computer_user_active: You're using the Mac right now. Try again in a moment."
        static func userTookOver(_ app: ComputerUseAppIdentity, typed: Int, of total: Int) -> String {
            "computer_user_active: The user started using \(app.name); stopped after typing \(typed) of \(total) characters."
        }
        static func userHoldsKeys(_ keys: String) -> String {
            let (verb, pronoun) = keys.contains(" and ") ? ("are", "them") : ("is", "it")
            return "computer_user_active: \(keys) \(verb) held down; release \(pronoun) and try again."
        }
        static let userTookOverDrag =
            "computer_user_active: You started using the Mac, so the drag was cancelled mid-way; nothing was dropped."
        static func actionFailed(_ reason: String) -> String { "computer_action_failed: \(reason)" }
        static let noQuitting = "Agents can't quit apps."
        static let noCrossAppDrag = "Dragging between different apps isn't supported yet."
        static func openFailed(_ reason: String) -> String { "computer_open_failed: \(reason)" }
        static func waitTimeout(_ query: String, _ condition: ComputerUseCommand.WaitCondition, windowID: UInt32, ms: Int) -> String {
            let verb = condition == .appear ? "appeared" : "disappeared"
            return "computer_wait_timeout: Nothing matching \"\(query)\" \(verb) in window \(windowID) within \(ms) ms."
        }
        static func waitInconclusive(_ query: String, windowID: UInt32, ms: Int) -> String {
            "computer_wait_timeout: Couldn't confirm that \"\(query)\" disappeared from window \(windowID) within \(ms) ms: "
                + "the window's accessibility tree couldn't be read completely, so it may still be there."
        }
        static func notFound(_ text: String, windowID: UInt32) -> String {
            "computer_not_found: No enabled element matches \"\(text)\" in window \(windowID)."
        }
        static func ambiguous(_ text: String, count: Int, windowID: UInt32) -> String {
            "computer_ambiguous: \(count) enabled elements match \"\(text)\" in window \(windowID); "
                + "use the ref of one of the candidates."
        }
        static func findUnsure(_ text: String, windowID: UInt32) -> String {
            "computer_ambiguous: Window \(windowID) couldn't be read completely, so \"\(text)\" may match more than "
                + "the candidates; use a ref."
        }
        static func notFoundUnsure(_ text: String, windowID: UInt32) -> String {
            "computer_not_found: Window \(windowID) couldn't be read completely, and no enabled element matching "
                + "\"\(text)\" was found in what was read; inspect and use a ref."
        }
    }

    // MARK: - Calls

    public func perform(_ command: ComputerUseCommand, sessionID: String) async -> AlasCLIResponse {
        if command.action == .cancel {
            // Only the session's own calls: another session's call id is ignored.
            if let callID = command.callID { calls[CallKey(sessionID: sessionID, callID: callID)]?.cancel() }
            return .ok
        }
        guard let callID = command.callID else { return await execute(command, sessionID: sessionID) }
        let key = CallKey(sessionID: sessionID, callID: callID)
        let task = Task { await self.execute(command, sessionID: sessionID) }
        calls[key] = task
        let response = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if calls[key] == task { calls[key] = nil }
        return response
    }

    private func execute(_ command: ComputerUseCommand, sessionID: String) async -> AlasCLIResponse {
        let timings = reportsTimings() ? TimingsBox() : nil
        if let error = readiness().toolError { return .error(error) }
        if access.isStopped(session: sessionID) { return .error(Message.stopped) }
        if command.action == .apps { return await listApps(sessionID: sessionID, timings: timings) }
        let context = CallContext(
            sessionID: sessionID, epoch: epochs[sessionID, default: 0], generation: generations[sessionID, default: 0],
            timings: timings, baselines: BaselineBox(), began: ContinuousClock.now - .milliseconds(command.elapsedMS))
        if command.action == .openApp { return await openApp(command, context: context) }

        guard let windowID = command.windowID else { return .error(Message.windowNotFound(0)) }
        let epoch = context.epoch
        guard var window = await timed(.resolve, context, { await system.window(windowID) }) else {
            return .error(Message.windowNotFound(windowID))
        }
        if let overtaken = overtaken(sessionID, since: epoch) { return overtaken }
        let input = Self.isInput(command.action)
        // A blocked app is refused as blocked, prompt or not, and costs no probe.
        if await timed(.resolve, context, { access.access(for: window.app, session: sessionID, input: input) }) == .blocked {
            return .error(Message.blocked(window.app))
        }
        // Before any card: the prompt's text and field show in the app's own windows.
        if await timed(.credentialProbe, context, { await system.credentialPrompt(window.app.pid) }) {
            return .error(Message.credentialPrompt(window.app))
        }
        // A drop into another window of the same app; another app's window is refused before any card.
        var toWindow: ComputerUseWindow?
        if command.action == .drag, let toID = command.toWindowID, toID != windowID {
            guard let end = await timed(.resolve, context, { await system.window(toID) }) else {
                return .error(Message.windowNotFound(toID))
            }
            guard end.app.pid == window.app.pid else { return .error(Message.actionFailed(Message.noCrossAppDrag)) }
            toWindow = end
        }

        switch await timed(.approvalWait, context, {
            await approval(for: window.app, sessionID: sessionID, epoch: epoch, input: input)
        }) {
        case .refused(let response):
            return response
        case .allowed:
            break
        case .answered:
            // The window may have closed or moved while the card was up, or its id gone to another app.
            guard let current = await timed(.resolve, context, { await system.window(windowID) }),
                  current.app.pid == window.app.pid else {
                return .error(Message.windowNotFound(windowID))
            }
            window = current
            if let overtaken = overtaken(sessionID, since: epoch) { return overtaken }
            if let refused = await timed(.resolve, context, {
                accessAfterAnswer(for: window.app, sessionID: sessionID, input: input)
            }) { return refused }
            if await timed(.credentialProbe, context, { await system.credentialPrompt(window.app.pid) }) {
                return .error(Message.credentialPrompt(window.app))
            }
            if let end = toWindow {
                guard let current = await timed(.resolve, context, { await system.window(end.windowID) }),
                      current.app.pid == end.app.pid else {
                    return .error(Message.windowNotFound(end.windowID))
                }
                toWindow = current
            }
        }

        return await withDriverLock(app: window.app, context: context) { [toWindow] in
            (try await run(command, window: window, toWindow: toWindow, context: context), window.app)
        }
    }

    /// Runs `body` holding the driver lock, with the driver published before the system call.
    /// `body` returns the payload and the app the call ended up driving.
    private func withDriverLock(
        app: ComputerUseAppIdentity, context: CallContext,
        _ body: () async throws -> (payload: [String: Any], app: ComputerUseAppIdentity)
    ) async -> AlasCLIResponse {
        let sessionID = context.sessionID
        let epoch = context.epoch
        if case .failure(let failure) = takeDriverLock(for: sessionID) { return .error(failure.message) }
        let heldLock = lock
        lockedCalls[sessionID, default: 0] += 1
        driver = (sessionID, app)

        let result: (payload: [String: Any], app: ComputerUseAppIdentity)
        do {
            try Task.checkCancellation()
            result = try await body()
            // A cancelled call discards what it captured.
            try Task.checkCancellation()
        } catch {
            // The last call out releases, unless one already claimed the role. Only the
            // lock these calls ran under: a later turn may hold a fresh one by now.
            if endLockedCall(of: sessionID) == 0, let heldLock, lock === heldLock {
                if let confirmedApp { driver = (sessionID, confirmedApp) } else { releaseDriver() }
            }
            if let overtaken = overtaken(sessionID, since: epoch) { return overtaken }
            return .error(Self.message(for: error))
        }
        endLockedCall(of: sessionID)
        // Stopped or ended mid-call: the lock is released (or about to be); don't reclaim the role.
        if let overtaken = overtaken(sessionID, since: epoch) { return overtaken }
        // A turn end (or a failed sibling call) may have released the lock; the
        // result still stands, but the role is only claimed while the lock is held.
        if lockSession == sessionID {
            driver = (sessionID, result.app)
            confirmedApp = result.app
        }
        var payload = result.payload
        if let timings = context.timings { payload["timing_ms"] = timings.payload() }
        let response = Self.serialize(payload)
        // Only here is the reply sure to go out: every other way out leaves the agent's picture as
        // it was. No await since `run` compared it, so no other call can have moved it meanwhile.
        if case .text = response { commitBaselines(of: context) }
        return response
    }

    private func commitBaselines(of context: CallContext) {
        for (window, sent) in context.baselines.pending.values where snapshot(of: window, context: context) != nil {
            updateSnapshot(of: window, context: context) {
                $0.sent = sent
                $0.sentVersion += 1
            }
        }
    }

    /// Runs `body`, adding how long it took to `phase` when the call reports timings. A phase
    /// entered more than once adds up; one that throws still counts.
    private func timed<T>(
        _ phase: ComputerUsePhaseTimings.Phase, _ context: CallContext, _ body: () async throws -> T
    ) async rethrows -> T {
        try await timed(phase, context.timings, body)
    }

    private func timed<T>(
        _ phase: ComputerUsePhaseTimings.Phase, _ timings: TimingsBox?, _ body: () async throws -> T
    ) async rethrows -> T {
        guard let timings else { return try await body() }
        let start = ContinuousClock.now
        defer { timings.timings.add(phase, ContinuousClock.now - start) }
        return try await body()
    }

    /// Adds a screenshot's capture and encode times, when it measured them.
    private func recordTimings(of shot: ComputerUseScreenshot, context: CallContext) {
        guard let timings = context.timings else { return }
        if let capture = shot.captureTime { timings.timings.add(.capture, capture) }
        if let encode = shot.encodeTime { timings.timings.add(.encode, encode) }
    }

    private enum ApprovalGate {
        case allowed
        /// The user answered a card; the caller re-resolves its target and re-checks access.
        case answered
        case refused(AlasCLIResponse)
    }

    /// Calls that drive the app rather than look at it; other Alas builds refuse them.
    private static func isInput(_ action: ComputerUseCommand.Action) -> Bool {
        switch action {
        case .click, .type, .key, .scroll, .drag, .openApp, .steps, .menu: true
        case .apps, .screenshot, .inspect, .wait, .cancel: false
        }
    }

    private func approval(
        for app: ComputerUseAppIdentity, sessionID: String, epoch: Int, input: Bool
    ) async -> ApprovalGate {
        switch access.access(for: app, session: sessionID, input: input) {
        case .blocked:
            return .refused(.error(Message.blocked(app)))
        case .denied:
            return .refused(.error(Message.denied(app)))
        case .allowed:
            return .allowed
        case .needsApproval:
            if autoRun(sessionID), access.grantForAutoRun(app, session: sessionID, input: input) {
                autoRunAllowed(sessionID, app)
                return .allowed
            }
            let id = access.pendingApproval(session: sessionID, app: app)
            syncPending()
            // A new card, or one a later call waits on while still up.
            let time = now()
            if ComputerUseApprovalNudge.shouldNudge(lastNudgeAt: lastNudges[id], now: time, appIsActive: appIsActive()) {
                lastNudges[id] = time
                attention()
            }
            switch await waitForAnswer(id) {
            case .timedOut: return .refused(.error(Message.approvalPending(app)))
            case .stopped: return .refused(.error(Message.stopped))
            case .cancelled, .expired: return .refused(.error(Message.cancelled))
            case .answered: break
            }
            if let overtaken = overtaken(sessionID, since: epoch) { return .refused(overtaken) }
            return .answered
        }
    }

    private func accessAfterAnswer(for app: ComputerUseAppIdentity, sessionID: String, input: Bool) -> AlasCLIResponse? {
        switch access.access(for: app, session: sessionID, input: input) {
        case .allowed: nil
        case .denied: .error(Message.denied(app))
        case .blocked: .error(Message.blocked(app))
        case .needsApproval: .error(Message.approvalPending(app))
        }
    }

    /// Approval and the blocklist apply to the resolved app before anything launches.
    private func openApp(_ command: ComputerUseCommand, context: CallContext) async -> AlasCLIResponse {
        let sessionID = context.sessionID
        guard let identity = await timed(.resolve, context, { await system.resolveApp(command.name, command.bundleID) }) else {
            let reason = command.name.map { "No app named \"\($0)\"." }
                ?? "No app with bundle id \"\(command.bundleID ?? "")\"."
            return .error(Message.openFailed(reason))
        }
        if let overtaken = overtaken(sessionID, since: context.epoch) { return overtaken }
        if identity.pid > 0, await timed(.credentialProbe, context, { await system.credentialPrompt(identity.pid) }) {
            return .error(Message.credentialPrompt(identity))
        }
        switch await timed(.approvalWait, context, {
            await approval(for: identity, sessionID: sessionID, epoch: context.epoch, input: true)
        }) {
        case .refused(let response): return response
        case .allowed: break
        case .answered: if let refused = accessAfterAnswer(for: identity, sessionID: sessionID, input: true) { return refused }
        }
        return await withDriverLock(app: identity, context: context) {
            let running = try await system.openApp(identity)
            // What launched may not be what was approved; a blocked app's windows stay private.
            if access.access(for: running, session: sessionID, input: true) == .blocked {
                throw Refusal(Message.blocked(running))
            }
            var windows = await listedWindows(of: running.pid, otherwise: [])
            // A launched Chromium or Electron app shows its window before its web content: the
            // agent's first read would come back empty. The wait is a courtesy: a window that
            // can't be read doesn't fail an open that succeeded.
            if let front = windows.first {
                let waited: Bool
                do { waited = try await awaitWebContent(afterOpening: front, context: context) } catch is ComputerUseSystemError {
                    waited = false
                }
                if waited { windows = await listedWindows(of: running.pid, otherwise: windows) }
            }
            var payload: [String: Any] = ["version": 1, "app": Self.app(running)]
            // It may have been showing one before it was unhidden.
            if await timed(.credentialProbe, context, { await system.credentialPrompt(running.pid) }) {
                payload["credential_prompt"] = true
                windows = []
            }
            let displays = system.displays()
            payload["windows"] = windows.map { Self.windowEntry($0, displays: displays) }
            return (payload, running)
        }
    }

    /// The app's windows front to back, less the untitled ones backing a sheet (its parent's
    /// tree holds the sheet, and no AX window answers for them); `otherwise` if it's gone.
    private func listedWindows(of pid: Int32, otherwise: [ComputerUseWindow]) async -> [ComputerUseWindow] {
        let windows = await system.runningApps().first { $0.app.pid == pid }?.windows ?? otherwise
        guard windows.contains(where: { $0.title == nil }) else { return windows }
        let sheets = await system.sheetFrames([pid])[pid] ?? []
        return windows.filter { !ComputerUseInputGeometry.isSheetBacking(title: $0.title, frame: $0.frame, sheetFrames: sheets) }
    }

    public func answer(_ id: UUID, _ choice: ComputerUseApprovalChoice) {
        guard let resolved = access.resolvePending(id) else { return }
        let app = resolved.app
        access.record(choice, for: app, session: resolved.session)
        if choice == .alwaysAllow, let bundleID = app.bundleID { persistAlwaysAllowed(bundleID) }
        resumeWaiters(of: id, with: .answered)
        syncPending()
    }

    /// The error a stopped session's calls answer, for sessions whose calls run elsewhere.
    public static var stoppedMessage: String { Message.stopped }
    /// The error a cancelled call answers, for calls that run elsewhere.
    public static var cancelledMessage: String { Message.cancelled }

    public func isStopped(sessionID: String) -> Bool { stoppedSessions.contains(sessionID) }

    public func stop(sessionID: String) async {
        access.stop(session: sessionID)
        stoppedSessions.insert(sessionID)
        endActivity(of: sessionID)
        cancelCalls(of: sessionID)
        for entry in access.pending where entry.session == sessionID {
            _ = access.resolvePending(entry.id)
            resumeWaiters(of: entry.id, with: .stopped)
        }
        syncPending()
        let release = releaseBackgroundFocus(of: sessionID)
        let restore = restoreWebContent(of: sessionID)
        stopObservingEvents(of: sessionID)
        await interrupt(sessionID)
        await release.value
        await restore.value
    }

    public func resume(sessionID: String) {
        access.resume(session: sessionID)
        stoppedSessions.remove(sessionID)
    }

    /// A card still up from this turn expires with it: answering it later would grant the next turn.
    public func turnEnded(sessionID: String) {
        access.turnEnded(session: sessionID)
        // An input from the ended turn stops between its events.
        for flag in inputFlags[sessionID] ?? [] { flag.set() }
        forgetSnapshots(of: sessionID)
        releaseLock(of: sessionID)
        dismissCursor(of: sessionID)
        for entry in access.pending where entry.session == sessionID {
            _ = access.resolvePending(entry.id)
            resumeWaiters(of: entry.id, with: .expired)
        }
        syncPending()
        releaseBackgroundFocus(of: sessionID)
        restoreWebContent(of: sessionID)
        stopObservingEvents(of: sessionID)
    }

    /// Idempotent: the manager may report a runtime end more than once (detach, reconnect).
    /// A stop outlives it, so a reconnected session stays stopped until the user resumes.
    public func sessionEnded(sessionID: String) {
        let ids = access.pending.filter { $0.session == sessionID }.map(\.id)
        access.sessionEnded(session: sessionID)
        endActivity(of: sessionID)
        cancelCalls(of: sessionID)
        for id in ids { resumeWaiters(of: id, with: .stopped) }
        syncPending()
        releaseBackgroundFocus(of: sessionID)
        restoreWebContent(of: sessionID)
        stopObservingEvents(of: sessionID)
    }

    /// Turns AXEnhancedUserInterface off again in the apps the session's reads turned it on in.
    /// Their next first contact may wake them again.
    @discardableResult
    private func restoreWebContent(of sessionID: String) -> Task<Void, Never> {
        let apps = enhancedUserInterface.removeValue(forKey: sessionID).map { Array($0.values) } ?? []
        // Another session may still rely on it.
        let stillUsed = Set(enhancedUserInterface.values.flatMap(\.keys))
        let restored = apps.filter { !stillUsed.contains($0.pid) }
        let restoredPIDs = Set(restored.map(\.pid))
        // Their next first contact may set it again; a timeout's count carries over (`keepsAfterRestore`).
        wokenWebContent = wokenWebContent.filter {
            !restoredPIDs.contains($0.key.pid) || ComputerUseWebContent.keepsAfterRestore($0.value)
        }
        let system = system
        return Task {
            for app in restored {
                await system.restoreWebContent(app, ComputerUseWebContent.enhancedUserInterface)
            }
        }
    }

    /// Has the app's notifications recorded from the session's first read of it in a turn, for the
    /// settle after an input. Returns at once: an app not observed yet settles by the clock.
    private func observeEvents(of app: ComputerUseAppIdentity, context: CallContext) {
        // A call whose turn ended may still read; nothing would stop what it started.
        guard (try? checkStillActive(context)) != nil,
              observedApps[context.sessionID, default: []].insert(app.pid).inserted else { return }
        system.observeEvents(app)
    }

    /// Stops recording the apps the session read, except those another session still uses.
    private func stopObservingEvents(of sessionID: String) {
        let pids = observedApps.removeValue(forKey: sessionID) ?? []
        let stillUsed = Set(observedApps.values.flatMap { $0 })
        for pid in pids.subtracting(stillUsed) {
            system.stopObservingEvents(pid)
            inputActivity[pid] = nil
        }
    }

    /// Records that an input on the app was being delivered and settled from `start` until now,
    /// and drops what is too old to matter to a later one.
    private func recordInputActivity(on pid: Int32, since start: ContinuousClock.Instant, context: CallContext) {
        // A call whose turn ended must not bring back what its end forgot.
        guard context.generation == generations[context.sessionID, default: 0] else { return }
        let oldest = start - ComputerUseSettlePolicy.backgroundLookback
        inputActivity[pid, default: []].removeAll { $0.upperBound < oldest }
        inputActivity[pid, default: []].append(start ... ContinuousClock.now)
    }

    /// Hands back the key windows the session's inputs still hold. They are taken out at once,
    /// so the action that keyed one doesn't release it a second time.
    @discardableResult
    private func releaseBackgroundFocus(of sessionID: String) -> Task<Void, Never> {
        let windows = backgroundKeyed.removeValue(forKey: sessionID).map { Array($0.values) } ?? []
        let system = system
        return Task {
            for window in windows {
                await system.releaseBackgroundFocus(window)
            }
        }
    }

    private func releaseBackgroundFocus(of window: ComputerUseWindow, sessionID: String) async {
        guard backgroundKeyed[sessionID]?.removeValue(forKey: window.windowID) != nil else { return }
        if backgroundKeyed[sessionID]?.isEmpty == true { backgroundKeyed[sessionID] = nil }
        await system.releaseBackgroundFocus(window)
    }

    // MARK: - Lifecycle helpers

    private func endActivity(of sessionID: String) {
        epochs[sessionID, default: 0] += 1
        for flag in inputFlags[sessionID] ?? [] { flag.set() }
        forgetSnapshots(of: sessionID)
        releaseLock(of: sessionID)
        dismissCursor(of: sessionID)
    }

    private func dismissCursor(of sessionID: String) {
        guard cursorSession == sessionID else { return }
        cursorSession = nil
        cursor.dismiss()
    }

    /// Shows the cursor over `window` and plays `cue`; a stop or turn end by the time it returns
    /// delivers nothing. Without `waits` the cue only starts: the input goes while the cursor is
    /// still on its way, and the later checks catch a stop meanwhile.
    private func moveCursor(
        _ cue: ComputerUseCursorCue, over window: ComputerUseWindow, context: CallContext, waits: Bool
    ) async throws {
        cursorSession = context.sessionID
        cursor.present(window)
        if waits {
            await cursor.perform(cue)
        } else {
            cursor.begin(cue)
        }
        try checkStillActive(context)
    }

    /// A click or scroll lands where the glide is heading, so it needn't wait for it. A drag's
    /// cue hides the cursor before the button goes down, and a type or key cue is instant.
    private static func cursorWaits(for input: ComputerUseInput) -> Bool {
        switch input {
        case .click, .pointerClick, .scroll: false
        case .type, .key, .drag, .menu: true
        }
    }

    /// An element's cue goes to the part of it inside its clips in `window`.
    private static func cursorCue(
        for input: ComputerUseInput, element: ElementRef?, in window: ComputerUseWindow
    ) -> ComputerUseCursorCue {
        let kind: ComputerUseCursorInputKind
        let target: ComputerUseInputTarget?
        switch input {
        case .click(let at, _, _), .pointerClick(let at): (kind, target) = (.click, at)
        case .scroll(let at, _, _): (kind, target) = (.scroll, at)
        case .type(_, let at, _): (kind, target) = (.type, at)
        case .key, .menu: (kind, target) = (.key, nil)
        case .drag(let from, _, _, _): (kind, target) = (.drag, from)
        }
        var point: CGPoint?
        if case .point(let at) = target { point = at }
        return ComputerUseCursorCue.cue(
            for: kind, point: point, elementFrame: element?.frame(in: window), clips: element?.clips(in: window) ?? [window.frame])
    }

    private func forgetSnapshots(of sessionID: String) {
        generations[sessionID, default: 0] += 1
        snapshots = snapshots.filter { $0.key.sessionID != sessionID }
    }

    /// Releases the session's lock now, or once its last capturing call exits.
    private func releaseLock(of sessionID: String) {
        guard lockSession == sessionID else { return }
        if lockedCalls[sessionID, default: 0] > 0 {
            deferredRelease = lock
            driver = nil
        } else {
            releaseDriver()
        }
    }

    private func cancelCalls(of sessionID: String) {
        for (key, task) in calls where key.sessionID == sessionID { task.cancel() }
    }

    private func overtaken(_ sessionID: String, since epoch: Int) -> AlasCLIResponse? {
        if epochs[sessionID, default: 0] != epoch || access.isStopped(session: sessionID) {
            return .error(Message.stopped)
        }
        return nil
    }

    @discardableResult
    private func endLockedCall(of sessionID: String) -> Int {
        let remaining = max(lockedCalls[sessionID, default: 0] - 1, 0)
        lockedCalls[sessionID] = remaining == 0 ? nil : remaining
        if remaining == 0, lockSession == sessionID, let deferred = deferredRelease {
            deferredRelease = nil
            // Only the lock the release was asked for.
            if lock === deferred { releaseDriver() }
        }
        return remaining
    }

    private func releaseDriver() {
        lock?.release()
        lock = nil
        lockSession = nil
        driver = nil
        deferredRelease = nil
        confirmedApp = nil
    }

    /// The lock this call took, or nil when the session already held it.
    private func takeDriverLock(for sessionID: String) -> Result<ComputerUseDriverLock?, LockFailure> {
        if lockSession == sessionID {
            // A new call keeps the lock a turn end was about to drop.
            deferredRelease = nil
            return .success(nil)
        }
        if let holder = lockSession { return .failure(LockFailure(Message.busy(sessionLabel(holder)))) }
        do {
            let taken = try ComputerUseDriverLock.acquire(at: lockURL, label: sessionLabel(sessionID))
            lock = taken
            lockSession = sessionID
            return .success(taken)
        } catch {
            switch error {
            case .held(let label):
                return .failure(LockFailure(Message.busy(label ?? "another Alas session")))
            case .unavailable(let reason):
                return .failure(LockFailure(Message.captureFailed("The computer use lock is unavailable: \(reason)")))
            }
        }
    }

    private struct LockFailure: Error {
        var message: String
        init(_ message: String) { self.message = message }
    }

    /// A call the coordinator itself refuses, carrying its exact tool error.
    private struct Refusal: Error {
        var message: String
        init(_ message: String) { self.message = message }
    }

    /// A step's `find` that named no single element; `candidates` are the ones it may mean, nil
    /// when nothing matched.
    private struct FindFailure: Error {
        var message: String
        var candidates: [ComputerUseInspectElement]?
    }

    // MARK: - Approvals

    /// Calls currently waiting on an approval card.
    var waitingCallCount: Int { waiters.values.reduce(0) { $0 + $1.count } }

    private func waitForAnswer(_ id: UUID) async -> ApprovalOutcome {
        let token = UUID()
        let wait = approvalWait
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ApprovalOutcome, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                let timeout = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: wait)
                    guard !Task.isCancelled else { return }
                    self?.resumeWaiter(token, of: id, with: .timedOut)
                }
                waiters[id, default: [:]][token] = Waiter(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeWaiter(token, of: id, with: .cancelled) }
        }
    }

    private func resumeWaiter(_ token: UUID, of id: UUID, with outcome: ApprovalOutcome) {
        guard let waiter = waiters[id]?.removeValue(forKey: token) else { return }
        if waiters[id]?.isEmpty == true { waiters[id] = nil }
        waiter.timeout?.cancel()
        waiter.continuation.resume(returning: outcome)
    }

    private func resumeWaiters(of id: UUID, with outcome: ApprovalOutcome) {
        guard let entries = waiters.removeValue(forKey: id) else { return }
        for waiter in entries.values {
            waiter.timeout?.cancel()
            waiter.continuation.resume(returning: outcome)
        }
    }

    private func syncPending() {
        let before = Set(pendingApprovals.map(\.sessionID))
        let next = access.pending.map { ComputerUsePendingApproval(id: $0.id, sessionID: $0.session, app: $0.app) }
        if next != pendingApprovals { pendingApprovals = next }
        let ids = Set(next.map(\.id))
        lastNudges = lastNudges.filter { ids.contains($0.key) }
        let after = Set(next.map(\.sessionID))
        for sessionID in after.subtracting(before) {
            guard let transcript = transcript(sessionID),
                  transcript.streamingState == .sending || transcript.streamingState == .streaming
            else { continue }
            priorStreamingStates[sessionID] = transcript.streamingState
            transcript.streamingState = .awaitingPermission
        }
        for sessionID in before.subtracting(after) {
            guard let prior = priorStreamingStates.removeValue(forKey: sessionID),
                  let transcript = transcript(sessionID),
                  transcript.streamingState == .awaitingPermission,
                  transcript.pendingPermission == nil // an agent permission card still needs the user
            else { continue }
            transcript.streamingState = prior
        }
    }

    // MARK: - System calls and results

    private func listApps(sessionID: String, timings: TimingsBox?) async -> AlasCLIResponse {
        let regular = await timed(.resolve, timings, { await system.runningApps() })
        let listed = Set(regular.map(\.app.pid))
        // Menu-bar apps stay out, except blocked ones (a password manager): computer_open_app
        // refuses them, and the listing shows why.
        let blockedAccessory = await timed(.resolve, timings, {
            await system.accessoryApps().filter {
                !listed.contains($0.pid) && access.access(for: $0, session: sessionID) == .blocked
            }
        })
        let apps = (regular + blockedAccessory.map { (app: $0, windows: [ComputerUseWindow]()) })
            .sorted { $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending }
        let accesses = apps.map { access.access(for: $0.app, session: sessionID) }
        // One read for the whole listing; a blocked app's windows aren't listed either way.
        let withWindows = zip(apps, accesses).filter { $1 != .blocked && !$0.windows.isEmpty }.map(\.0.app.pid)
        let prompts = withWindows.isEmpty ? [:] : await timed(.credentialProbe, timings, { await system.credentialPrompts(withWindows) })
        // A sheet's backing window is untitled; its sheet shows in its parent's tree.
        let untitled = zip(apps, accesses).filter { $1 != .blocked && $0.windows.contains { $0.title == nil } }.map(\.0.app.pid)
        let sheets = untitled.isEmpty ? [:] : await system.sheetFrames(untitled)
        let displays = system.displays()
        var entries: [[String: Any]] = []
        for (entry, appAccess) in zip(apps, accesses) {
            var object = Self.app(entry.app)
            object["approval"] = Self.approvalName(appAccess)
            // A blocked app's window titles and frames stay private, and so do an app's while a
            // system password prompt shows in it, or may: one the probe budget didn't reach is
            // "unchecked", not claimed to show one.
            var windows = appAccess == .blocked ? [] : entry.windows.filter {
                !ComputerUseInputGeometry.isSheetBacking(title: $0.title, frame: $0.frame, sheetFrames: sheets[entry.app.pid] ?? [])
            }
            switch prompts[entry.app.pid] {
            case .showing?:
                object["credential_prompt"] = true
                windows = []
            case .unchecked?:
                object["credential_prompt"] = ComputerUseCredentialPrompt.Listing.unchecked.rawValue
                windows = []
            case .clear?, nil:
                break
            }
            object["windows"] = windows.map { Self.windowEntry($0, displays: displays) }
            entries.append(object)
        }
        var payload: [String: Any] = ["version": 1, "apps": entries]
        // While macOS shows its Screen Recording prompt, other apps' windows aren't listed; Alas's
        // own may still be, so they don't count.
        let others = regular.filter { !access.isAlas($0.app) }
        if !others.isEmpty, others.allSatisfy({ $0.windows.isEmpty }) { payload["warning"] = Message.noVisibleWindows }
        if let timings { payload["timing_ms"] = timings.payload() }
        return Self.serialize(payload)
    }

    private func run(
        _ command: ComputerUseCommand, window: ComputerUseWindow, toWindow: ComputerUseWindow? = nil, context: CallContext
    ) async throws -> [String: Any] {
        var payload: [String: Any] = [
            "version": 1,
            "window_id": Int(window.windowID),
            "app": Self.app(window.app),
        ]
        let sentVersion = snapshot(of: window, context: context)?.sentVersion ?? 0
        switch command.action {
        case .apps, .cancel, .openApp:
            preconditionFailure("computer_apps, computer_cancel and computer_open_app return before window resolution")
        case .screenshot:
            let shot = try await system.screenshot(window)
            recordTimings(of: shot, context: context)
            try record(screenshot: shot, of: window, context: context)
            var windowInfo: [String: Any] = ["frame": Self.frame(window.frame)]
            windowInfo["title"] = window.title
            payload["window"] = windowInfo
            payload["image_size"] = ["width": Int(shot.pixelSize.width), "height": Int(shot.pixelSize.height)]
            payload["scale"] = Double(shot.scale)
            payload["captured_at"] = ISO8601DateFormatter().string(from: Date())
            payload["image"] = Self.image(shot)
        case .inspect:
            let read = try await timed(.read, context) {
                try await readElements(
                    window, query: command.query, limit: command.limit, maxDepth: command.maxDepth, context: context)
            }
            Self.report(read, for: command, into: &payload)
        case .wait:
            let read = try await timed(.read, context) { try await waitFor(command, in: window, context: context) }
            Self.report(read, for: command, into: &payload)
        case .click, .type, .key, .scroll, .drag, .menu:
            try await act(command, in: window, toWindow: toWindow, context: context, payload: &payload)
        case .steps:
            payload.merge(try await runSteps(command, window: window, context: context)) { $1 }
        }
        switch command.action {
        case .apps, .cancel, .openApp, .screenshot:
            break
        case .menu where command.list != nil:
            // Nothing of the window was read or sent: the agent's picture of it stands.
            break
        case .inspect, .wait, .drag:
            noteBaseline(after: Self.listing(of: payload), of: window, context: context)
            // Not reported when the start window's read failed first: the agent's picture stands.
            if let toWindow, let end = payload["to_window"] as? [String: Any] {
                noteBaseline(after: Self.listing(of: end), of: toWindow, context: context)
            }
        case .click, .type, .key, .scroll, .steps, .menu:
            let listing = Self.listing(of: payload)
            // A failed `find`'s candidates are elements the agent is sent too, with refs that work.
            let candidates = (payload["steps"] as? [[String: Any]] ?? [])
                .flatMap { $0["candidates"] as? [[String: Any]] ?? [] }
            noteBaseline(after: listing, candidates: Self.listed(candidates), of: window, context: context)
            if let listing {
                reportChanges(
                    listing, in: window, for: command, since: sentVersion, context: context, payload: &payload)
            }
        }
        return payload
    }

    /// Notes what the agent will have been sent about a window once the reply goes out: nothing
    /// without a `listing`, for the window was withheld or couldn't be read, which cleared its refs.
    private func noteBaseline(
        after listing: [ComputerUseReplyDiff.Listed]?, candidates: [ComputerUseReplyDiff.Listed] = [],
        of window: ComputerUseWindow, context: CallContext
    ) {
        var sent: [String: Int] = [:]
        if let listing {
            let snapshot = snapshot(of: window, context: context)
            // The listing is the later read, so it has the last word on an element in both.
            sent = ComputerUseReplyDiff.baseline(
                after: candidates + listing, sent: snapshot?.sent ?? [:], valid: Set((snapshot?.refs ?? [:]).keys))
        }
        context.baselines.pending[window.windowID] = (window, sent)
    }

    /// Replaces an action's `elements`, hashed in `listing`, with what changed since the agent last
    /// heard of the window. The list stays when it was cut short, when more than half of it
    /// changed, or when an overlapping call got in between: its reply moved the agent's picture
    /// since this call began (`sentVersion`), or its read dropped a ref listed here, which the
    /// changes would pass over as an element that is as it was. `partial` when the read left some of
    /// the window out, where a change would not show.
    private func reportChanges(
        _ listing: [ComputerUseReplyDiff.Listed], in window: ComputerUseWindow, for command: ComputerUseCommand,
        since sentVersion: Int, context: CallContext, payload: inout [String: Any]
    ) {
        guard [nil, "limit"].contains(payload["truncated_by"] as? String),
              let elements = payload["elements"] as? [[String: Any]],
              let snapshot = snapshot(of: window, context: context), snapshot.sentVersion == sentVersion,
              listing.allSatisfy({ snapshot.sent[$0.ref] == nil || snapshot.refs[$0.ref] != nil }),
              let changes = ComputerUseReplyDiff.changes(
                listing: listing, sent: snapshot.sent, valid: Set(snapshot.refs.keys))
        else { return }
        var reply: [String: Any] = [
            "added": changes.added.map { elements[$0] },
            "changed": changes.changed.map { elements[$0] },
            "removed": changes.removed,
        ]
        if payload["truncated"] as? Bool == true || payload["depth_limited"] as? Bool == true
            || command.query?.isEmpty == false {
            reply["partial"] = true
        }
        payload["elements"] = nil
        payload["changes"] = reply
    }

    // MARK: - Batches

    /// What a step's payload says about the input itself, kept in its entry of the reply.
    private static let stepKeys: Set<String> = [
        "delivery", "menu_item", "button", "warning", "retried", "retry_error", "settle_by",
    ]
    /// What a payload says about the window, reported once for the batch.
    private static let stateKeys: Set<String> = [
        "elements", "truncated", "truncated_by", "depth_limited", "credential_prompt", "post_state_error",
    ]
    private static let maxCandidates = 20

    /// Runs a batch's steps in order, each through `act` or `waitFor` like the single action it is,
    /// until one fails, leaves something to look at (`ComputerUseSteps.stop`) or the budget is
    /// spent. The reply has an entry per step and the window's state once.
    private func runSteps(
        _ command: ComputerUseCommand, window: ComputerUseWindow, context: CallContext
    ) async throws -> [String: Any] {
        var context = context
        context.pins = try preflight(command.steps, in: window, context: context)
        context.depthHints = false
        var window = window
        let budget = stepsBudget(ContinuousClock.now - context.began)
        let start = ContinuousClock.now
        let total = command.steps.count
        var entries: [[String: Any]] = []
        // The window after the last step, when that one completed; a wait lists only its matches.
        var state: [String: Any]?
        var candidates: [String] = []
        // Why the batch ended before its last step, or that the last one failed.
        var ending: String?

        for (index, step) in command.steps.enumerated() {
            try checkStillActive(context)
            let elapsed = ContinuousClock.now - start
            guard elapsed < budget else {
                ending = index == 0
                    ? "The call had no time left when the steps could start; nothing was run. Send the batch again."
                    : "The time budget ran out after step \(index) of \(total)."
                break
            }
            var entry: [String: Any] = ["action": step.action.rawValue]
            // Scratch: what an action reports is split between the step's entry and the window's state.
            var result: [String: Any] = [:]
            let outcome: ComputerUseSteps.Outcome
            do {
                if index > 0 {
                    window = try await drivableWindow(window, context: context)
                    if await timed(.credentialProbe, context, { await system.credentialPrompt(window.app.pid) }) {
                        throw Refusal(Message.credentialPrompt(window.app))
                    }
                }
                outcome = try await run(
                    step: step, in: window, remaining: budget - elapsed, context: context, payload: &result)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A turn end refuses the step too, but ends the whole call.
                try checkStillActive(context)
                let message = Self.message(for: error)
                entry["status"] = "failed"
                entry["error"] = message
                if let found = (error as? FindFailure)?.candidates {
                    entry["candidates"] = found.map(Self.element)
                    candidates = found.map(\.ref)
                }
                entries.append(entry)
                state = nil
                ending = "Step \(index + 1) of \(total) failed: \(message)" + (message.hasSuffix(".") ? "" : ".")
                break
            }
            entry["status"] = "ok"
            entry.merge(result.filter { Self.stepKeys.contains($0.key) }) { $1 }
            state = step.action == .wait ? nil : result.filter { Self.stateKeys.contains($0.key) }
            let stop = ComputerUseSteps.stop(after: Self.stepKind(step.action), outcome: outcome)
            entry["stopped"] = stop?.rawValue
            entries.append(entry)
            if let stop {
                if index + 1 < total { ending = "Stopped after step \(index + 1) of \(total) (\(stop.rawValue))." }
                break
            }
        }
        // The turn may have ended after the last check a step makes.
        try checkStillActive(context)

        let reached = entries.count
        entries += command.steps.dropFirst(reached).map { ["action": $0.action.rawValue, "status": "not_run"] }
        if reached > 0, reached < total {
            let unrun = total - reached == 1 ? " Step \(total) was not run." : " Steps \(reached + 1)-\(total) were not run."
            ending = ending.map { $0 + unrun }
        }

        var payload: [String: Any]
        if let state {
            payload = state
        } else {
            payload = try await readState(of: window, for: command, keeping: candidates, context: context)
        }
        if command.includeScreenshot, payload["credential_prompt"] == nil, payload["post_state_error"] == nil {
            do {
                let current = try await drivableWindow(window, context: context)
                if await timed(.credentialProbe, context, { await system.credentialPrompt(current.app.pid) }) {
                    withholdElements(of: current, toWindow: nil, context: context, payload: &payload)
                } else {
                    try await attachScreenshot(of: current, context: context, payload: &payload)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try checkStillActive(context)
                payload["screenshot_error"] = Self.message(for: error)
            }
        }
        payload["action"] = command.action.rawValue
        payload["steps"] = entries
        // Also over the warning a withheld window came with: `credential_prompt` says that.
        payload["warning"] = ending
        return payload
    }

    /// What can be told to fail before anything is sent: a chord, a ref or a point no step could
    /// use. Returns the elements the steps' refs name now.
    private func preflight(
        _ steps: [ComputerUseCommand], in window: ComputerUseWindow, context: CallContext
    ) throws -> PinBox {
        let pins = PinBox()
        for (index, step) in steps.enumerated() {
            do {
                if step.action == .key { _ = try Self.chord(of: step) }
                if let ref = step.ref {
                    guard let named = element(ref, of: window, context: context) else {
                        throw Refusal(Message.stale(ref, windowID: window.windowID))
                    }
                    pins.elements[ref] = named
                }
                if step.x != nil, snapshot(of: window, context: context)?.lastScreenshot == nil {
                    throw Refusal(Message.needsScreenshot(window.windowID))
                }
            } catch {
                throw Refusal(Self.message(for: error) + " (step \(index + 1); nothing was run)")
            }
        }
        return pins
    }

    /// One step, its result reported into `payload` as the single action's.
    private func run(
        step: ComputerUseCommand, in window: ComputerUseWindow, remaining: Duration, context: CallContext,
        payload: inout [String: Any]
    ) async throws -> ComputerUseSteps.Outcome {
        var step = step
        var context = context
        if step.action == .wait {
            step.timeoutMS = ComputerUseSteps.waitTimeoutMS(requested: step.timeoutMS, remaining: remaining)
            let read = try await timed(.read, context) { [step] in try await waitFor(step, in: window, context: context) }
            Self.report(read, for: step, hints: context.depthHints, into: &payload)
            return ComputerUseSteps.Outcome()
        }
        if let text = step.find {
            step.ref = try await ref(finding: text, typing: step.action == .type, in: window, context: context)
            step.find = nil
            // This ref names what the read just found, also if a pin goes by the same one.
            context.pins = nil
        }
        return try await act(step, in: window, toWindow: nil, context: context, payload: &payload)
    }

    /// The ref of the one enabled element `text` names (`ComputerUseSteps.resolve`) in the window
    /// as it is now. The read's query matches at least what the resolver does.
    private func ref(
        finding text: String, typing: Bool, in window: ComputerUseWindow, context: CallContext
    ) async throws -> String {
        let read = try await timed(.read, context) {
            try await readElements(
                window, query: text, limit: 100, maxDepth: ComputerUseCommand.maxDepthLimit, context: context)
        }
        let listed = read.elements.compactMap { found in found.handle.map { (handle: $0, element: found) } }
        func elements(_ handles: [Int]) -> [ComputerUseInspectElement] {
            let wanted = Set(handles)
            return Array(listed.filter { wanted.contains($0.handle) }.map(\.element).prefix(Self.maxCandidates))
        }
        let found = ComputerUseSteps.resolve(
            find: text,
            among: listed.map { handle, element in
                // The whole strings: the read's query matched them, and a name cut at the listing's
                // length would drop a match past it. A value the listing withholds stays withheld.
                let whole = read.identities[handle]
                return ComputerUseSteps.FindCandidate(
                    handle: handle, depth: element.depth, role: element.role, isEnabled: element.isEnabled,
                    title: whole?.title ?? element.title, description: whole?.description ?? element.description,
                    value: element.value == nil ? nil : whole?.value ?? element.value)
            },
            parents: read.parents, complete: !read.truncated && !read.depthLimited, typing: typing)
        let failure: FindFailure
        switch found {
        case .one(let handle):
            if let named = elements([handle]).first { return named.ref }
            failure = FindFailure(message: Message.notFound(text, windowID: window.windowID))
        case .noMatch:
            failure = FindFailure(message: Message.notFound(text, windowID: window.windowID))
        case .several(let handles):
            failure = FindFailure(
                message: Message.ambiguous(text, count: handles.count, windowID: window.windowID),
                candidates: elements(handles))
        case .unsure(let handles) where handles.isEmpty:
            failure = FindFailure(message: Message.notFoundUnsure(text, windowID: window.windowID))
        case .unsure(let handles):
            failure = FindFailure(
                message: Message.findUnsure(text, windowID: window.windowID), candidates: elements(handles))
        }
        // A prompt that came up during the read may be among the candidates.
        if await timed(.credentialProbe, context, { await system.credentialPrompt(window.app.pid) }) {
            throw Refusal(Message.credentialPrompt(window.app))
        }
        throw failure
    }

    /// The window as it is now, while its app may still be driven.
    private func drivableWindow(_ window: ComputerUseWindow, context: CallContext) async throws -> ComputerUseWindow {
        let current = try await timed(.resolve, context) { try await currentWindow(window) }
        if case .error(let refusal)? = accessAfterAnswer(for: current.app, sessionID: context.sessionID, input: true) {
            throw Refusal(refusal)
        }
        return current
    }

    /// The window's state for a batch whose last step left none to report. Steps may have been
    /// delivered, so a read that fails is reported in it. `keeping`: refs of a failed `find`'s
    /// candidates, which stay usable where this shallower read doesn't reach them.
    private func readState(
        of window: ComputerUseWindow, for command: ComputerUseCommand, keeping candidates: [String], context: CallContext
    ) async throws -> [String: Any] {
        var payload: [String: Any] = [:]
        do {
            let current = try await drivableWindow(window, context: context)
            if await timed(.credentialProbe, context, { await system.credentialPrompt(current.app.pid) }) {
                withholdElements(of: current, toWindow: nil, context: context, payload: &payload)
                return payload
            }
            // The candidates' refs name what the find read, also if a pin goes by the same one.
            var unpinned = context
            unpinned.pins = nil
            let found = candidates.compactMap { [unpinned] ref in
                element(ref, of: current, context: unpinned).map { (ref, $0) }
            }
            let read = try await timed(.read, context) {
                try await readElements(current, query: nil, limit: 100, maxDepth: 12, context: context)
            }
            updateSnapshot(of: current, context: context) { snapshot in
                // A ref this read reissued to another element (after about 100,000 refs) stays that one's.
                for (ref, named) in found where snapshot.refs[ref] == nil {
                    snapshot.refs[ref] = named.element
                    snapshot.refs[ref]?.ownHandles = named.handles
                }
            }
            Self.report(read, for: command, hints: context.depthHints, into: &payload)
            try checkStillActive(context)
            // The prompt may have come up during the read, from an input delivered just before it.
            if await timed(.credentialProbe, context, { await system.credentialPrompt(current.app.pid) }) {
                withholdElements(of: current, toWindow: nil, context: context, payload: &payload)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkStillActive(context)
            // As after an action whose read failed: what the window shows now is unknown.
            dropRefs(of: window, context: context)
            payload["elements"] = [[String: Any]]()
            payload["truncated"] = true
            payload["post_state_error"] = (error as? Refusal)?.message ?? error.localizedDescription
        }
        return payload
    }

    private static func stepKind(_ action: ComputerUseCommand.Action) -> ComputerUseSteps.Kind {
        switch action {
        case .type: .type
        case .key, .menu: .key
        case .scroll: .scroll
        case .wait: .wait
        default: .click
        }
    }

    // MARK: - Actions

    @discardableResult
    private func act(
        _ command: ComputerUseCommand, in window: ComputerUseWindow, toWindow: ComputerUseWindow?, context: CallContext,
        payload: inout [String: Any]
    ) async throws -> ComputerUseSteps.Outcome {
        var window = window
        var toWindow = toWindow
        var input = try input(for: command, in: window, toWindow: toWindow, context: context)
        // What the window looked like, so an input the app ignored doesn't pass for one that worked.
        // Read first, so the takeover wait and the ref re-check are the last steps before the input.
        var target: (ComputerUseAXHandles, Int)?
        var targetRef: ElementRef?
        if let ref = command.ref, let named = element(ref, of: window, context: context) {
            target = (named.handles, named.element.handle)
            targetRef = named.element
        }
        let before = await timed(.beforeRead, context) {
            await fingerprint(of: window, for: command, target: target, context: context)
        }
        // A drop into another window may change only that one.
        var beforeEnd: ComputerUseWindowFingerprint?
        if let toWindow {
            beforeEnd = await timed(.beforeRead, context) {
                await fingerprint(of: toWindow, for: command, target: nil, context: context)
            }
        }
        // After the read: it is what asks an Electron app for its tree, which marks it as one
        // when its bundle doesn't already (`ComputerUseSystem.isChromium`).
        let direct = Self.deliversDirect(
            command, input: input, in: window, toWindow: toWindow, displays: system.displays(),
            startsInItem: startsInItem(command, input: input, in: window, context: context),
            chromium: system.isChromium(window.app))
        try checkStillActive(context)
        // The cursor moves before the takeover wait. Its pointer is window-local, so a remap after
        // the wait still lands under it.
        let cue = Self.cursorCue(for: input, element: targetRef, in: window)
        try await timed(.cursor, context) {
            try await moveCursor(cue, over: window, context: context, waits: Self.cursorWaits(for: input))
        }
        let waitedForUser = try await timed(.takeoverWait, context) {
            try await waitForUserIdle(in: window, direct: direct, context: context)
        }
        if waitedForUser {
            // The window may have moved or closed while the user had it: map points against where it is now.
            window = try await currentWindow(window)
            if let end = toWindow { toWindow = try await currentWindow(end) }
            input = try self.input(for: command, in: window, toWindow: toWindow, context: context)
        }
        try checkStillActive(context)
        try await timed(.refRecheck, context) {
            try await recheckRefs(of: command, in: window, toWindow: toWindow, context: context)
        }
        // The re-check may have taken how the element reads now.
        if let ref = command.ref, let named = element(ref, of: window, context: context) { targetRef = named.element }
        // The prompt may have come up during the takeover wait.
        if await timed(.credentialProbe, context, { await system.credentialPrompt(window.app.pid) }) {
            throw Refusal(Message.credentialPrompt(window.app))
        }
        try checkStillActive(context)
        let deliveryStart = ContinuousClock.now
        let delivered = try await timed(.deliver, context) {
            try await deliver(input, of: command, to: window, toWindow: toWindow, direct: direct, context: context)
        }
        // A list changed nothing, so nothing settles or is read back; what settling ends with, handing
        // the key window back, happens here.
        if case .menu(.list) = input {
            if delivered.keyedInBackground { await system.releaseBackgroundFocus(window) }
            recordInputActivity(on: window.app.pid, since: deliveryStart, context: context)
            try checkStillActive(context)
            payload["delivery"] = delivered.delivery.rawValue
            payload["warning"] = delivered.warning
            payload["path"] = delivered.menuPath ?? []
            payload["menu"] = (delivered.menuEntries ?? []).map(\.object)
            if delivered.menuTruncated { payload["truncated"] = true }
            return ComputerUseSteps.Outcome()
        }
        // Parked where the drop landed, over the window it landed in. Cosmetic once the drop is
        // delivered: skipped when the call was stopped meanwhile, and the settle's check decides.
        if case .drag(_, .point(let drop), _, _) = input, (try? checkStillActive(context)) != nil {
            try? await timed(.cursor, context) {
                try await moveCursor(
                    .jump(to: drop, outline: nil, click: false), over: toWindow ?? window, context: context, waits: true)
            }
        }
        if command.action == .drag { try await refuseIfDragMovedWindow(window) }
        let changeWarning = try await settle(
            after: delivered, since: deliveryStart, of: command, in: &window, target: target, before: before,
            end: toWindow.map { ($0, beforeEnd) }, context: context, payload: &payload).warning
        // A read that left elements out for depth may have missed the press's effect, and a second press could undo it.
        let unchanged = changeWarning != nil && payload["depth_limited"] == nil
        var outcome = ComputerUseSteps.Outcome(
            deliveryWarning: delivered.warning != nil, unchanged: unchanged,
            readFailed: payload["post_state_error"] != nil, waitedForUser: waitedForUser)
        // The input may have brought the prompt up (an unlock button): it went through, but what
        // the window shows now is withheld, and nothing is pressed again.
        if await timed(.credentialProbe, context, { await system.credentialPrompt(window.app.pid) }) {
            withholdElements(of: window, toWindow: toWindow, context: context, payload: &payload)
            outcome.credentialPrompt = true
            return outcome
        }
        // A press the app didn't confirm most likely happened: pressing again could undo it.
        var retried = false
        if let target, let targetRef, delivered.warning == nil, Self.retriesWithPointer(
            command, role: targetRef.role, delivered: delivered.delivery, unchanged: unchanged,
            electron: system.isElectron(window.app.pid)) {
            // The first press was delivered: a retry that fails reports why next to its result.
            retried = true
            let first = (payload: payload, window: window)
            // The retry's own phases count as the retry's.
            var untimed = context
            untimed.timings = nil
            do {
                try await timed(.retry, context) {
                    try await retryWithPointer(
                        command, at: target, ref: targetRef, in: &window, before: before, firstWarning: changeWarning,
                        context: untimed, payload: &payload)
                }
                payload["retried"] = "pointer"
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                payload = first.payload
                window = first.window
                payload["retry_error"] = Self.message(for: error)
            }
        }
        outcome.retried = retried
        outcome.readFailed = payload["post_state_error"] != nil
        // The retry's click may have brought the prompt up, and it may have come up since the
        // check above: neither the retry's read nor a screenshot shows it.
        if retried || command.includeScreenshot,
           await timed(.credentialProbe, context, { await system.credentialPrompt(window.app.pid) }) {
            withholdElements(of: window, toWindow: toWindow, context: context, payload: &payload)
            outcome.credentialPrompt = true
            return outcome
        }
        if command.includeScreenshot { try await attachScreenshot(of: window, context: context, payload: &payload) }
        return outcome
    }

    /// A screenshot of the window as it is now, next to the elements; one that fails says why in
    /// `screenshot_error`. The caller has probed for a system password prompt.
    private func attachScreenshot(
        of window: ComputerUseWindow, context: CallContext, payload: inout [String: Any]
    ) async throws {
        do {
            let current = await system.window(window.windowID).flatMap { $0.app.pid == window.app.pid ? $0 : nil } ?? window
            let shot = try await system.screenshot(current)
            recordTimings(of: shot, context: context)
            try record(screenshot: shot, of: current, context: context)
            payload["scale"] = Double(shot.scale)
            payload["image"] = Self.image(shot)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            payload["screenshot_error"] = error.localizedDescription
        }
    }

    /// The post-action read of a window a system password prompt now shows in: its elements and
    /// refs are dropped, and the warning says why.
    private func withholdElements(
        of window: ComputerUseWindow, toWindow: ComputerUseWindow?, context: CallContext, payload: inout [String: Any]
    ) {
        for shown in [window, toWindow].compactMap({ $0 }) {
            dropRefs(of: shown, context: context)
        }
        payload["elements"] = [[String: Any]]()
        payload["truncated"] = true
        payload["truncated_by"] = nil
        payload["depth_limited"] = nil
        if toWindow != nil { payload["to_window"] = ["window_id": Int((toWindow ?? window).windowID)] }
        payload["credential_prompt"] = true
        payload["warning"] = Message.credentialPromptAfterInput(window.app)
    }

    /// The pointer click after an AX press that changed nothing, with the same checks as the first
    /// input, at the element that was pressed: it must still read as the one the agent was shown.
    /// Unless the window then visibly changed, the result keeps a no-change warning.
    private func retryWithPointer(
        _ command: ComputerUseCommand, at target: (ComputerUseAXHandles, Int), ref: ElementRef,
        in window: inout ComputerUseWindow, before: ComputerUseWindowFingerprint, firstWarning: String?,
        context: CallContext, payload: inout [String: Any]
    ) async throws {
        try checkStillActive(context)
        let retry = ComputerUseInput.pointerClick(.element(target.0, target.1))
        let retryCue = Self.cursorCue(for: retry, element: ref, in: window)
        try await moveCursor(retryCue, over: window, context: context, waits: Self.cursorWaits(for: retry))
        if try await waitForUserIdle(in: window, direct: false, context: context) { window = try await currentWindow(window) }
        try checkStillActive(context)
        guard await system.elementMatches(target.0, target.1, ref.role, ref.title) else {
            throw Refusal(Message.stale(command.ref ?? "", windowID: window.windowID))
        }
        try checkStillActive(context)
        let deliveryStart = ContinuousClock.now
        let retried = try await deliver(retry, of: command, to: window, toWindow: nil, direct: false, context: context)
        let settled = try await settle(after: retried, since: deliveryStart, of: command, in: &window, target: target,
                                       before: before, end: nil, context: context, payload: &payload)
        // A read that failed reports its error instead; one that can't tell is no success either.
        guard let after = settled.after, !ComputerUseChangeCheck.retryChanged(before: before, after: after) else { return }
        Self.report(
            depthLimited: payload["depth_limited"] != nil, warning: settled.warning ?? firstWarning, for: command,
            hints: context.depthHints, into: &payload)
    }

    /// A drag that grabbed the window instead of an item moves it; the button is already up then.
    /// A window that was off screen (another workspace) and came back with the activation moved
    /// without being grabbed.
    private func refuseIfDragMovedWindow(_ window: ComputerUseWindow) async throws {
        guard ComputerUseInputGeometry.frameIsOnScreen(window.frame, displays: system.displays()),
              let current = await system.window(window.windowID),
              ComputerUseInputGeometry.windowMoved(from: window.frame, to: current.frame)
        else { return }
        throw Refusal(Message.actionFailed("The drag moved the window instead of an item; nothing was dropped."))
    }

    /// Delivers the input, mapping its failures to the tool errors that name the ref and window.
    /// An input that brought its app to the front reports `activation`, whatever tier it went by.
    private func deliver(
        _ input: ComputerUseInput, of command: ComputerUseCommand, to window: ComputerUseWindow,
        toWindow: ComputerUseWindow?, direct: Bool, context: CallContext
    ) async throws -> ComputerUseDelivered {
        do {
            let frontmostBefore = system.isFrontmost(window.app.pid)
            var delivered = try await deliver(input, to: window, direct: direct, sessionID: context.sessionID)
            if ComputerUseTakeover.broughtForward(
                activated: delivered.delivery == .activation, frontmostBefore: frontmostBefore,
                frontmostAfter: system.isFrontmost(window.app.pid)) {
                delivered.delivery = .activation
            }
            return delivered
        } catch let error as ComputerUseSystemError {
            throw deliveryFailure(error, of: command, to: window, toWindow: toWindow)
        }
    }

    /// The tool error for a failed delivery. One that came after the app was brought to the front
    /// (`broughtForward`) reads as it would otherwise, with the note after it.
    private func deliveryFailure(
        _ error: ComputerUseSystemError, of command: ComputerUseCommand, to window: ComputerUseWindow,
        toWindow: ComputerUseWindow?
    ) -> any Error {
        switch error {
        case .broughtForward(let error, let note):
            return Refusal(Self.message(for: deliveryFailure(error, of: command, to: window, toWindow: toWindow)) + note)
        case .staleElement:
            guard let ref = command.ref else { return ComputerUseSystemError.actionFailed("The element is no longer valid.") }
            return Refusal(Message.stale(ref, windowID: window.windowID))
        case .staleDropElement: return Refusal(Message.stale(command.toRef ?? "", windowID: (toWindow ?? window).windowID))
        case .outOfBounds: return Refusal(Message.outOfBounds(window.windowID))
        case .dropOutOfBounds: return Refusal(Message.outOfBounds((toWindow ?? window).windowID))
        case .userActive: return Refusal(userActiveMessage(window))
        case .userTookOver(let typed, let total): return Refusal(Message.userTookOver(window.app, typed: typed, of: total))
        case .userTookOverDrag: return Refusal(Message.userTookOverDrag)
        case .userHoldsKeys(let keys): return Refusal(Message.userHoldsKeys(keys))
        default: return error
        }
    }

    /// `settleAndRead`, with a window the input made key in a background app kept through the
    /// settle and the read, which see the window as the input left it, and handed back after them.
    @discardableResult
    private func settle(
        after delivered: ComputerUseDelivered, since deliveryStart: ContinuousClock.Instant,
        of command: ComputerUseCommand, in window: inout ComputerUseWindow,
        target: (ComputerUseAXHandles, Int)?, before: ComputerUseWindowFingerprint,
        end: (window: ComputerUseWindow, before: ComputerUseWindowFingerprint?)?, context: CallContext,
        payload: inout [String: Any]
    ) async throws -> Settled {
        let keyedWindow = delivered.keyedInBackground ? window : nil
        if let keyedWindow { backgroundKeyed[context.sessionID, default: [:]][keyedWindow.windowID] = keyedWindow }
        let settled: Settled
        do {
            settled = try await settleAndRead(after: delivered, since: deliveryStart, of: command, in: &window,
                                              target: target, before: before, end: end, context: context, payload: &payload)
        } catch {
            if let keyedWindow { await releaseBackgroundFocus(of: keyedWindow, sessionID: context.sessionID) }
            throw error
        }
        if let keyedWindow { await releaseBackgroundFocus(of: keyedWindow, sessionID: context.sessionID) }
        return settled
    }

    /// The change check's warning, nil when the input changed something or a read can't tell, and
    /// the window read back after the input, nil when that read failed.
    private struct Settled {
        var warning: String?
        var after: ComputerUseWindowFingerprint?
        /// The drop window read back after a drag into another window, nil when it wasn't.
        var endAfter: ComputerUseWindowFingerprint?
    }

    /// Said after a front drag whose drop window (the start window, for a drag inside one) shows
    /// another title than before it: an item it hovered over may have opened.
    private static func titleChangeNote(before: String?, after: String?) -> String? {
        guard let before, let after, !before.isEmpty, !after.isEmpty, before != after else { return nil }
        return "\"\(before)\" now shows \"\(after)\": something the drag hovered over may have opened."
    }

    private static func joined(_ warnings: String?...) -> String? {
        let present = warnings.compactMap { $0 }
        return present.isEmpty ? nil : present.joined(separator: " ")
    }

    /// What an inspect, a wait or a batch's own read found.
    private static func report(
        _ read: ElementRead, for command: ComputerUseCommand, hints: Bool = true, into payload: inout [String: Any]
    ) {
        payload["truncated"] = read.truncated
        payload["truncated_by"] = read.truncatedBy
        payload["elements"] = read.elements.map(Self.element)
        report(depthLimited: read.depthLimited, warning: nil, for: command, hints: hints, into: &payload)
    }

    /// `depth_limited` when the read left elements out for depth, with the hint appended to the warning
    /// unless `hints` is off.
    private static func report(
        depthLimited: Bool, warning: String?, for command: ComputerUseCommand, hints: Bool = true,
        into payload: inout [String: Any]
    ) {
        payload["depth_limited"] = depthLimited ? true : nil
        guard depthLimited, hints else {
            payload["warning"] = warning
            return
        }
        let hint = ComputerUseInspectTree.depthHint(
            maxDepth: command.maxDepth, queryGiven: command.query != nil, takesMaxDepth: command.action != .wait)
        payload["warning"] = [warning, hint].compactMap { $0 }.joined(separator: " ")
    }

    /// Whether a drag starts on a list or table item, as the agent's latest read of the window
    /// shows it: the ref's element, or the deepest read elements at the point. No new read.
    private func startsInItem(
        _ command: ComputerUseCommand, input: ComputerUseInput, in window: ComputerUseWindow, context: CallContext
    ) -> Bool {
        guard case .drag(let from, _, _, _) = input, let snapshot = snapshot(of: window, context: context) else { return false }
        if let ref = command.ref { return snapshot.refs[ref]?.inRow ?? false }
        guard case .point(let point) = from else { return false }
        let elements = snapshot.refs.values.map {
            ComputerUseBackgroundDrag.ReadElement(frame: $0.frame(in: window), depth: $0.depth, inRow: $0.inRow)
        }
        return ComputerUseBackgroundDrag.startsInItem(at: point, elements: elements)
    }

    /// A drag between two on-screen points goes inside the app in the background, under a
    /// background click's takeover rule, unless `ComputerUseBackgroundDrag.route` sends it to the
    /// front: into another window, from a list or table item (`startsInItem`), or in a Chromium
    /// or Electron app (`chromium`). One in a parked window goes with the app brought to the
    /// front too, so the direct takeover rule applies to it: refused while the user is active,
    /// rather than waited out. A ref's point counts as on screen with its window. The system's
    /// in-app drag decides with the same `route`.
    static func deliversDirect(
        _ command: ComputerUseCommand, input: ComputerUseInput, in window: ComputerUseWindow,
        toWindow: ComputerUseWindow?, displays: [CGRect], startsInItem: Bool, chromium: Bool
    ) -> Bool {
        if command.delivery == .direct { return true }
        guard case .drag(let from, let to, _, _) = input else { return false }
        func onScreen(_ target: ComputerUseInputTarget, in window: ComputerUseWindow) -> Bool {
            switch target {
            case .point(let point): ComputerUseInputGeometry.pointIsOnScreen(point, displays: displays)
            case .element: ComputerUseInputGeometry.frameIsOnScreen(window.frame, displays: displays)
            }
        }
        let route = ComputerUseBackgroundDrag.route(
            startOnScreen: onScreen(from, in: window), endOnScreen: onScreen(to, in: toWindow ?? window),
            crossWindow: toWindow.map { $0.windowID != window.windowID } ?? false, startsInItem: startsInItem,
            chromium: chromium, direct: false)
        return route == .foreground
    }

    /// An AX press may only focus an element in an app that builds its tree on request (Electron):
    /// a left single click by ref that went as AX and changed nothing is retried once as a pointer
    /// click. Never in other apps, where an AX press that changed nothing is the app's answer, nor
    /// on a toggle or menu item (`role`, as read), where a second press could undo the first.
    /// A query-filtered read can't tell either: the press may have changed only elements it hides.
    /// A Chrome page's element the pointer could reach in the background was clicked with it, not
    /// pressed (`ComputerUseClickTarget.pointerFirst`): delivered other than `.ax`, it isn't retried.
    static func retriesWithPointer(
        _ command: ComputerUseCommand, role: String, delivered: ComputerUseDelivery, unchanged: Bool,
        electron: Bool
    ) -> Bool {
        command.action == .click && command.ref != nil && command.button == .left && command.count == 1
            && (command.query ?? "").isEmpty && !noPointerRetryRoles.contains(role) && delivered == .ax && unchanged
            && electron
    }

    static let noPointerRetryRoles: Set<String> = [
        "AXCheckBox", "AXSwitch", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXToggle",
    ]

    /// The wait of a settle that began at `start`, until `ComputerUseSettlePolicy` has the window
    /// read; `slept` adds up its sleeps. Without events to go by (`events` answers nil, as for an
    /// app that isn't observed) it is the whole `settleDelay` in one sleep. Returns the policy's
    /// reason to read, nil without events.
    @discardableResult
    private func waitToRead(
        since start: ContinuousClock.Instant, slept: inout Duration, deliveryStart: ContinuousClock.Instant,
        ownActivity: [ClosedRange<Duration>] = [], context: CallContext, events: () -> [ComputerUseSettleEvent]?
    ) async throws -> ComputerUseSettlePolicy.Reason? {
        while true {
            guard let posted = events() else {
                let rest = Self.settleDelay - slept
                if rest > .zero { await sleep(rest) }
                slept = max(slept, Self.settleDelay)
                return nil
            }
            switch ComputerUseSettlePolicy.decide(
                events: posted, deliveryStarted: deliveryStart - start, waited: max(slept, ContinuousClock.now - start),
                fallback: Self.settleDelay, ownActivity: ownActivity) {
            case .read(let reason): return reason
            case .wait(let step):
                await sleep(step)
                slept += step
            }
            try checkStillActive(context)
        }
    }

    /// Whether a read that began before `settleDelay` had passed can stand: only when it shows a
    /// change, with both it and the read before the input complete. A moved focus is none, since
    /// delivering the input moves it before the app reacts, nor is a target state that couldn't be
    /// read; a cut-short read can't tell.
    private static func earlyReadIsConclusive(
        before: ComputerUseWindowFingerprint, after: ComputerUseWindowFingerprint?
    ) -> Bool {
        guard let after, let oldContent = before.contentHash, let newContent = after.contentHash else { return false }
        if oldContent != newContent || before.windowTitle != after.windowTitle { return true }
        guard let oldTarget = before.targetHash, let newTarget = after.targetHash else { return false }
        return oldTarget != newTarget
    }

    /// Reads the window back after an input, once more a moment later when the app didn't answer;
    /// that wait is added to `slept`.
    private func readBack(
        _ window: inout ComputerUseWindow, slept: inout Duration, for command: ComputerUseCommand, context: CallContext
    ) async throws -> ElementRead {
        do {
            // The action may have moved or resized the window; the read matches it by its frame.
            return try await timed(.afterRead, context) {
                window = try await currentWindow(window)
                return try await readElements(
                    window, query: command.query, limit: command.limit, maxDepth: command.maxDepth, context: context,
                    forChangeCheck: true)
            }
        } catch ComputerUseSystemError.appNotResponding {
            // An app still busy with what the input opened (a sheet sliding in) answers a moment later.
            await timed(.settleWait, context) { await sleep(Self.postReadRetryDelay) }
            slept += Self.postReadRetryDelay
            try checkStillActive(context)
            return try await timed(.afterRead, context) {
                window = try await currentWindow(window)
                return try await readElements(
                    window, query: command.query, limit: command.limit, maxDepth: command.maxDepth, context: context,
                    forChangeCheck: true)
            }
        }
    }

    /// Reports the delivered input, waits for the app to handle it and reads the window back.
    private func settleAndRead(
        after delivered: ComputerUseDelivered, since deliveryStart: ContinuousClock.Instant,
        of command: ComputerUseCommand, in window: inout ComputerUseWindow,
        target: (ComputerUseAXHandles, Int)?, before: ComputerUseWindowFingerprint,
        end: (window: ComputerUseWindow, before: ComputerUseWindowFingerprint?)?, context: CallContext,
        payload: inout [String: Any]
    ) async throws -> Settled {
        // Stopped mid-sequence: the input finished its events, but nothing more happens.
        try checkStillActive(context)
        payload["action"] = command.action.rawValue
        payload["delivery"] = delivered.delivery.rawValue
        payload["menu_item"] = delivered.menuItem
        payload["button"] = delivered.button

        let start = ContinuousClock.now
        var slept = Duration.zero
        let isDrag = command.action == .drag
        let pid = window.app.pid
        let ownActivity = (inputActivity[pid] ?? []).map { ($0.lowerBound - start) ... ($0.upperBound - start) }
        defer { recordInputActivity(on: pid, since: deliveryStart, context: context) }
        let reason = try await timed(.settleWait, context) {
            // A drag is confirmed by its own re-reads below, from the fixed delay on. Without a
            // complete read before the input no early read can stand, so the one read waits.
            try await waitToRead(
                since: start, slept: &slept, deliveryStart: deliveryStart, ownActivity: ownActivity, context: context
            ) {
                isDrag || before.contentHash == nil ? nil : system.settleEvents(pid, start)
            }
        }
        try checkStillActive(context)
        // A pointer retry's context has no timings, so the reply keeps the first press's reason.
        var settledBy = reason?.rawValue ?? (isDrag || before.contentHash != nil ? "unobserved" : "no_baseline")
        if context.timings != nil { payload["settle_by"] = settledBy }
        let readStart = ContinuousClock.now
        // The input landed; a failed re-read must not report it as failed.
        do {
            var read = try await readBack(&window, slept: &slept, for: command, context: context)
            var verdict = try await timed(.afterRead, context) {
                try await check(
                    read, of: window, after: delivered, of: command, target: target, before: before, end: end,
                    context: context, payload: &payload)
            }
            // `slept` has the wait before a second try, so a read that needed one isn't early.
            if max(slept, readStart - start) < Self.settleDelay,
               !Self.earlyReadIsConclusive(before: before, after: verdict.after) {
                // The window is read again once the whole delay has passed, and that read stands.
                settledBy += "+reread"
                if context.timings != nil { payload["settle_by"] = settledBy }
                try await timed(.settleWait, context) {
                    try await waitToRead(since: start, slept: &slept, deliveryStart: deliveryStart, context: context) { [] }
                }
                try checkStillActive(context)
                read = try await readBack(&window, slept: &slept, for: command, context: context)
                verdict = try await timed(.afterRead, context) {
                    try await check(
                        read, of: window, after: delivered, of: command, target: target, before: before, end: end,
                        context: context, payload: &payload)
                }
            }
            var titleNote: String?
            if isDrag {
                // Finder and others show a drop a moment later: a drag that seems to have changed
                // nothing is read again until it shows, or the deadline passes. Slow reads count too.
                let clock = ContinuousClock()
                let start = clock.now
                var slept = Duration.zero
                // Once a read showed the drop, a later one that shows nothing new doesn't undo it.
                var dropped = verdict.warning == nil
                // A drag in the front is read until two reads of each window agree: the selection
                // its press flashed shows as a change before the app moves what was dropped, and a
                // drop into another window may show there before the source (which the result
                // lists) refreshes. A background drag stays in one window.
                let foreground = delivered.delivery == .activation
                var previous: Settled?
                // Chrome rebuilds a web tree a couple of seconds after input: once a read of either
                // window came back without it, the re-reads get longer.
                var webContentMissing = false
                func noteWebContent() {
                    let cut = ComputerUseReadCut.webContentMissing.rawValue
                    let dropCut = (payload["to_window"] as? [String: Any])?["truncated_by"] as? String
                    if read.truncatedBy == cut || dropCut == cut { webContentMissing = true }
                }
                noteWebContent()
                func settled() -> Bool {
                    guard let previous else { return false }
                    // A drop window read cut short, or not read, can't show the app is done either.
                    return ComputerUseBackgroundDrag.readsSettled(previous: previous.after, current: verdict.after)
                        && (end == nil
                            || ComputerUseBackgroundDrag.readsSettled(previous: previous.endAfter, current: verdict.endAfter))
                }
                while ComputerUseBackgroundDrag.keepsPolling(
                    dropped: dropped, sessionActive: system.dragSessionActive(window.app.pid), foreground: foreground,
                    settled: settled(), webContentMissing: webContentMissing, waited: max(slept, clock.now - start),
                    deadline: Self.dragConfirmDeadline) {
                    await timed(.settleWait, context) { await sleep(Self.dragConfirmPoll) }
                    slept += Self.dragConfirmPoll
                    try checkStillActive(context)
                    let polled: ElementRead
                    do {
                        polled = try await timed(.afterRead, context) {
                            window = try await currentWindow(window)
                            return try await readElements(
                                window, query: command.query, limit: command.limit, maxDepth: command.maxDepth,
                                context: context, forChangeCheck: true)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // A re-read that failed says nothing new: the last read's result stands.
                        break
                    }
                    read = polled
                    previous = verdict
                    verdict = try await timed(.afterRead, context) {
                        try await check(
                            read, of: window, after: delivered, of: command, target: target, before: before, end: end,
                            context: context, payload: &payload)
                    }
                    if verdict.warning == nil { dropped = true } else if dropped { verdict.warning = nil }
                    noteWebContent()
                }
                // A front drag that hovered over a folder may have opened it (Finder's spring-loading).
                // A background drag is posted to the app, never system-wide, so it can't; its title
                // changes are the drag's own (a document now edited).
                titleNote = if !foreground {
                    nil
                } else if let end {
                    Self.titleChangeNote(before: end.before?.windowTitle, after: verdict.endAfter?.windowTitle)
                } else {
                    Self.titleChangeNote(before: before.windowTitle, after: verdict.after?.windowTitle)
                }
            }
            Self.report(
                depthLimited: read.depthLimited, warning: Self.joined(delivered.warning, verdict.warning, titleNote),
                for: command, hints: context.depthHints, into: &payload)
            return verdict
        } catch is CancellationError {
            throw CancellationError()
        } catch let refusal as Refusal {
            // The turn ended during the retry's wait.
            throw refusal
        } catch {
            // The action changed the window, so the refs from before it are gone either way.
            dropRefs(of: window, context: context)
            // An earlier attempt's verdict doesn't describe this read.
            Self.report(depthLimited: false, warning: delivered.warning, for: command, into: &payload)
            payload["truncated"] = true
            payload["truncated_by"] = nil
            payload["elements"] = [[String: Any]]()
            payload["post_state_error"] = error.localizedDescription
            return Settled()
        }
    }

    /// The change check over a post-action read of the start window, with the drop window, if
    /// any, read back too, into the payload: the elements of this read and the verdict over both.
    private func check(
        _ read: ElementRead, of window: ComputerUseWindow, after delivered: ComputerUseDelivered,
        of command: ComputerUseCommand, target: (ComputerUseAXHandles, Int)?, before: ComputerUseWindowFingerprint,
        end: (window: ComputerUseWindow, before: ComputerUseWindowFingerprint?)?, context: CallContext,
        payload: inout [String: Any]
    ) async throws -> Settled {
        payload["truncated"] = read.truncated
        payload["truncated_by"] = read.truncatedBy
        payload["elements"] = read.elements.map(Self.element)
        let after = await fingerprint(of: window, read: read, target: target)
        let kind = Self.changeKind(command.action)
        let asEvents = [.event, .background].contains(delivered.delivery)
        var warning = ComputerUseChangeCheck.warning(before: before, after: after, kind: kind, deliveredAsEvents: asEvents)
        var endAfter: ComputerUseWindowFingerprint?
        if let end {
            // The drop window read back too: the drop may have changed only that one.
            // An unreadable drop window says nothing either way, so the start window's verdict stands.
            if let endRead = try await readDropWindow(end.window, of: command, context: context, payload: &payload) {
                endAfter = await fingerprint(of: endRead.window, read: endRead.read, target: nil)
                let endWarning = ComputerUseChangeCheck.warning(
                    before: end.before, after: endAfter, kind: kind, deliveredAsEvents: asEvents)
                if endWarning == nil { warning = nil }
            }
        }
        return Settled(warning: warning, after: after, endAfter: endAfter)
    }

    /// Reads the window a drag dropped into, as the start window is read, into `to_window`.
    /// A failed read reports its error there and leaves the drop window's refs empty.
    private func readDropWindow(
        _ window: ComputerUseWindow, of command: ComputerUseCommand, context: CallContext, payload: inout [String: Any]
    ) async throws -> (window: ComputerUseWindow, read: ElementRead)? {
        var entry: [String: Any] = ["window_id": Int(window.windowID)]
        defer { payload["to_window"] = entry }
        do {
            let current = try await currentWindow(window)
            let read = try await readElements(
                current, query: command.query, limit: command.limit, maxDepth: command.maxDepth, context: context,
                forChangeCheck: true)
            entry["truncated"] = read.truncated
            entry["truncated_by"] = read.truncatedBy
            entry["elements"] = read.elements.map(Self.element)
            if read.depthLimited { entry["depth_limited"] = true }
            return (current, read)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            dropRefs(of: window, context: context)
            entry["truncated"] = true
            entry["elements"] = [[String: Any]]()
            entry["post_state_error"] = error.localizedDescription
            return nil
        }
    }

    private static func changeKind(_ action: ComputerUseCommand.Action) -> ComputerUseChangeCheck.Kind {
        switch action {
        case .type: .type
        case .key, .menu: .key
        case .scroll: .scroll
        case .drag: .drag
        default: .click
        }
    }

    /// The settle of a drag, of an app that isn't observed or posts nothing, and of a window with
    /// no complete read before the input; "nothing changed" is never concluded from a read before it.
    static let settleDelay: Duration = .milliseconds(300)
    /// Before the one retry of a post-action read the app didn't answer.
    static let postReadRetryDelay: Duration = .milliseconds(300)
    /// Between re-reads of a drag that seems to have changed nothing, up to `dragConfirmDeadline`
    /// of them after the first read.
    static let dragConfirmPoll: Duration = .milliseconds(250)
    nonisolated static let dragConfirmDeadline: Duration = .milliseconds(1500)
    static let takeoverPoll: Duration = .milliseconds(100)
    static let waitPoll: Duration = .milliseconds(250)

    /// Nodes and time the read before an input may take: it delays the input, and a read cut
    /// short turns the change check off, except that a drag's still compares the nodes both reads
    /// walked (`ComputerUseChangeCheck.prefixChanged`). Also the elements every read lists for the
    /// change check, whatever the call's `limit`: a Finder window's sidebar alone fills the default 100.
    static let fingerprintNodeBudget = 500
    static let fingerprintTimeLimit: Duration = .seconds(1)

    /// The window as the post-action read will see it. A failed or cut-short read leaves the
    /// element list unknown, which never counts as unchanged.
    private func fingerprint(
        of window: ComputerUseWindow, for command: ComputerUseCommand, target: (ComputerUseAXHandles, Int)?,
        context: CallContext
    ) async -> ComputerUseWindowFingerprint {
        let read = try? await readElements(
            window, query: command.query, limit: command.limit, maxDepth: command.maxDepth, context: context,
            recordRefs: false, nodeBudget: Self.fingerprintNodeBudget + 1, timeLimit: Self.fingerprintTimeLimit,
            forChangeCheck: true)
        return await fingerprint(of: window, read: read, target: target)
    }

    /// Built the same way before and after the input, so an unchanged window compares equal.
    private func fingerprint(
        of window: ComputerUseWindow, read: ElementRead?, target: (ComputerUseAXHandles, Int)?
    ) async -> ComputerUseWindowFingerprint {
        let focus = await system.focusState(window)
        var targetHash: Int?
        if let target { targetHash = await system.elementState(target.0, target.1) }
        let complete = read?.fingerprintElements
        return ComputerUseWindowFingerprint(
            focus: focus, windowTitle: window.title,
            elementsHash: complete.map { ComputerUseChangeCheck.elementsHash($0) },
            targetHash: targetHash,
            contentHash: complete.map { ComputerUseChangeCheck.elementsHash($0, focus: false) },
            prefixHashes: read?.prefixHashes)
    }

    /// The window as it is now; gone or now another app's → `windowNotFound`.
    private func currentWindow(_ window: ComputerUseWindow) async throws -> ComputerUseWindow {
        guard let current = await system.window(window.windowID), current.app.pid == window.app.pid else {
            throw ComputerUseSystemError.windowNotFound(window.windowID)
        }
        return current
    }

    /// An element behind a ref must still read as what the agent was shown.
    /// `toRef` is in `toWindow`'s snapshot when the drag drops into another window.
    /// One that reads otherwise now (a page turned a search field into a combo box for its
    /// suggestions) is looked for once in the window as it is: the very same element there is
    /// still the one the agent was shown, and the ref takes how it reads now. A lookalike never is.
    /// An element only a batch's pin still names is always looked for this way: the reads since may
    /// just not reach it, or it left the window and its app keeps it alive.
    private func recheckRefs(
        of command: ComputerUseCommand, in window: ComputerUseWindow, toWindow: ComputerUseWindow?, context: CallContext
    ) async throws {
        for (ref, window) in [(command.ref, window), (command.toRef, toWindow ?? window)] {
            guard let ref else { continue }
            guard let named = element(ref, of: window, context: context)
            else { throw Refusal(Message.stale(ref, windowID: window.windowID)) }
            let onlyPinned = context.pins?.elements[ref] != nil && snapshot(of: window, context: context)?.refs[ref] == nil
            if !onlyPinned,
               await system.elementMatches(named.handles, named.element.handle, named.element.role, named.element.title) {
                continue
            }
            let tree = try await system.axTree(
                window, ComputerUseCommand.maxDepthLimit, Self.queryNodeBudget, ComputerUseAXReader.deadline)
            try checkStillActive(context)
            func same(_ node: ComputerUseAXNode) -> ComputerUseAXNode? {
                if let handle = node.handle, system.sameElement(named.handles, named.element.handle, tree.handles, handle) {
                    return node
                }
                return node.children.lazy.compactMap(same).first
            }
            guard let now = same(tree.root) else { throw Refusal(Message.stale(ref, windowID: window.windowID)) }
            if let pins = context.pins, pins.elements[ref] != nil {
                pins.elements[ref]?.element.role = now.role
                pins.elements[ref]?.element.title = now.title
            } else {
                updateSnapshot(of: window, context: context) {
                    $0.refs[ref]?.role = now.role
                    $0.refs[ref]?.title = now.title
                }
            }
        }
    }

    /// The element a ref names for this call: the one pinned when a batch began, else the one the
    /// window's latest recorded read named.
    private func element(
        _ ref: String, of window: ComputerUseWindow, context: CallContext
    ) -> (handles: ComputerUseAXHandles, element: ElementRef)? {
        if let pinned = context.pins?.elements[ref] { return pinned }
        guard let snapshot = snapshot(of: window, context: context), let named = snapshot.refs[ref] else { return nil }
        return (named.ownHandles ?? snapshot.handles, named)
    }

    /// The key chord of a key action; one that doesn't parse, or quits the app, is refused.
    private static func chord(of command: ComputerUseCommand) throws -> ComputerUseKeyChord {
        guard let keys = command.keys, let chord = ComputerUseKeyChord.parse(keys) else {
            throw Refusal(Message.actionFailed("\"\(command.keys ?? "")\" is not a key chord."))
        }
        if ComputerUseMenuShortcut.isQuit(chord) { throw Refusal(Message.actionFailed(Message.noQuitting)) }
        return chord
    }

    private func input(
        for command: ComputerUseCommand, in window: ComputerUseWindow, toWindow: ComputerUseWindow?, context: CallContext
    ) throws -> ComputerUseInput {
        func target(_ ref: String?, _ x: Double?, _ y: Double?) throws -> ComputerUseInputTarget {
            try self.target(ref: ref, x: x, y: y, in: window, context: context)
        }
        switch command.action {
        case .click:
            return try .click(target(command.ref, command.x, command.y), button: command.button, count: command.count)
        case .type:
            let element = try command.ref.map { try target($0, nil, nil) }
            return .type(command.text ?? "", target: element, replace: command.mode == .replace)
        case .key:
            return .key(try Self.chord(of: command))
        case .menu:
            if let list = command.list { return .menu(.list(list)) }
            return .menu(.choose(command.path ?? []))
        case .scroll:
            return try .scroll(target(command.ref, command.x, command.y), dx: command.dx, dy: command.dy)
        case .drag:
            // The drop end resolves in the window it is in: its refs, its screenshot, its frame.
            let end = try self.target(ref: command.toRef, x: command.toX, y: command.toY, in: toWindow ?? window, context: context)
            return try .drag(
                from: target(command.ref, command.x, command.y), to: end, toWindow: toWindow,
                modifiers: Set(command.modifiers))
        case .apps, .screenshot, .inspect, .cancel, .openApp, .wait, .steps:
            preconditionFailure("\(command.action.rawValue) is not an input action")
        }
    }

    private func target(
        ref: String?, x: Double?, y: Double?, in window: ComputerUseWindow, context: CallContext
    ) throws -> ComputerUseInputTarget {
        if let ref {
            guard let named = element(ref, of: window, context: context) else {
                throw Refusal(Message.stale(ref, windowID: window.windowID))
            }
            return .element(named.handles, named.element.handle)
        }
        guard let x, let y else { throw Refusal(Message.actionFailed("The action needs a ref or x and y.")) }
        guard let screenshot = snapshot(of: window, context: context)?.lastScreenshot else { throw Refusal(Message.needsScreenshot(window.windowID)) }
        if ComputerUseInputGeometry.screenshotStale(screenshotFrame: screenshot.frame, currentFrame: window.frame) {
            throw Refusal(Message.screenshotMoved(window.windowID))
        }
        guard let point = ComputerUseInputGeometry.globalPoint(
            pixel: CGPoint(x: x, y: y), screenshotFrame: screenshot.frame, scale: screenshot.scale, currentFrame: window.frame)
        else { throw Refusal(Message.outOfBounds(window.windowID)) }
        return .point(point)
    }

    /// Holds input back while the user is typing or clicking in the target app; true when it waited.
    private func waitForUserIdle(in window: ComputerUseWindow, direct: Bool, context: CallContext) async throws -> Bool {
        var waited = Duration.zero
        while true {
            let targetIsFrontmost = system.isFrontmost(window.app.pid)
            let decision = ComputerUseTakeover.decide(
                targetIsFrontmost: targetIsFrontmost,
                idleSeconds: system.secondsSinceUserInput(),
                direct: direct,
                waited: Self.seconds(waited)
            )
            switch decision {
            case .proceed: return waited > .zero
            case .refuse: throw Refusal(targetIsFrontmost ? Message.userActive(window.app) : Message.userActiveElsewhere)
            case .wait:
                await sleep(Self.takeoverPoll)
                waited += Self.takeoverPoll
                try checkStillActive(context)
            }
        }
    }

    /// Names the target app when the user is in it, else the Mac.
    private func userActiveMessage(_ window: ComputerUseWindow) -> String {
        system.isFrontmost(window.app.pid) ? Message.userActive(window.app) : Message.userActiveElsewhere
    }

    /// The input sees a stop, session end or cancellation through `isCancelled`, between its events.
    private func deliver(
        _ input: ComputerUseInput, to window: ComputerUseWindow, direct: Bool, sessionID: String
    ) async throws -> ComputerUseDelivered {
        let flag = CancelFlag()
        inputFlags[sessionID, default: []].append(flag)
        defer {
            inputFlags[sessionID]?.removeAll { $0 === flag }
            if inputFlags[sessionID]?.isEmpty == true { inputFlags[sessionID] = nil }
        }
        let system = system
        let pid = window.app.pid
        // The takeover rule between a long input's events: the user is working in the target app.
        let interrupt: @Sendable () -> ComputerUseInputInterrupt? = {
            if flag.isSet { return .cancelled }
            let userActive = system.isFrontmost(pid)
                && system.secondsSinceUserInput() < ComputerUseTakeover.idleThreshold
            return userActive ? .userActive : nil
        }
        return try await withTaskCancellationHandler {
            try await system.perform(input, window, direct, interrupt)
        } onCancel: {
            flag.set()
        }
    }

    private func waitFor(
        _ command: ComputerUseCommand, in window: ComputerUseWindow, context: CallContext
    ) async throws -> ElementRead {
        let query = command.query ?? ""
        let timeout = Duration.milliseconds(command.timeoutMS)
        let clock = ContinuousClock()
        let start = clock.now
        var slept = Duration.zero
        var window = window
        while true {
            // Only the read returned to the agent replaces its refs.
            var read = try await readElements(
                window, query: query, limit: command.limit, maxDepth: command.maxDepth, context: context, recordRefs: false)
            // A partial read can miss the element, so only a complete one confirms it is gone.
            let incomplete = read.truncated || read.depthLimited
            let met = command.condition == .appear ? !read.elements.isEmpty : read.elements.isEmpty && !incomplete
            // A prompt that came up during the wait may be what appeared.
            if met, await system.credentialPrompt(window.app.pid) { throw Refusal(Message.credentialPrompt(window.app)) }
            if met {
                assignStableRefs(&read, of: window, context: context)
                record(refs: read, of: window, context: context)
                return read
            }
            // Slow reads count too, so a stalled app can't stretch the wait.
            if slept >= timeout || clock.now - start >= timeout {
                // The window changed while the agent waited; the refs it holds may point elsewhere now.
                dropRefs(of: window, context: context)
                if command.condition == .disappear, read.elements.isEmpty {
                    throw Refusal(Message.waitInconclusive(query, windowID: window.windowID, ms: command.timeoutMS))
                }
                throw Refusal(Message.waitTimeout(query, command.condition, windowID: window.windowID, ms: command.timeoutMS))
            }
            await sleep(Self.waitPoll)
            slept += Self.waitPoll
            try checkStillActive(context)
            // A window that moved or resized is still matched; one that closed ends the wait.
            window = try await currentWindow(window)
        }
    }

    private struct ElementRead {
        var truncated: Bool
        /// What cut a truncated read short (`ComputerUseInspectTree.truncation`).
        var truncatedBy: String?
        /// Elements were left out for being deeper than the read's max depth.
        var depthLimited = false
        var elements: [ComputerUseInspectElement]
        /// Every element up to `fingerprintNodeBudget`, past the call's `limit`, for the change
        /// check; nil when the read wasn't for it, was cut short, had more or left deeper ones out.
        var fingerprintElements: [ComputerUseInspectElement]?
        /// `ComputerUseChangeCheck.prefixHashes` of the read, for the change check; nil when the
        /// read wasn't for it, can't be compared, or is of a Chromium or Electron window.
        var prefixHashes: [Int]?
        var handles: ComputerUseAXHandles
        /// Every ref the read named, listed or not, to its handle.
        var refs: [String: Int]
        /// Role, title, frame and scroll area by handle, before the inspect output clips them.
        var identities: [Int: Identity]
        /// Handle to the handle of its nearest ancestor that has one.
        var parents: [Int: Int]
        /// The window's ref table after `assignStableRefs`; nil while `elements` and `refs` still
        /// name walk positions.
        var refTable: ComputerUseRefTable?
    }

    /// An element as read: `scrollArea` is the frame of the nearest scroll area among the
    /// ancestors the event route searches.
    private struct Identity {
        var role: String
        var title: String?
        /// As read, where the listing clips long strings: what a `find` is matched against.
        var description: String?
        var value: String?
        var frame: CGRect
        var scrollArea: CGRect?
        var depth: Int
        /// An `AXRow`, or inside one.
        var inRow: Bool
    }

    /// Reads the window the way computer_inspect does and, unless told not to, replaces its refs.
    /// `nodeBudget` and `timeLimit` only lower the read's own caps. `forChangeCheck`: the read also
    /// lists `fingerprintElements`, so it walks up to `fingerprintNodeBudget` nodes whatever the limit.
    private func readElements(
        _ window: ComputerUseWindow, query: String?, limit: Int, maxDepth: Int, context: CallContext, recordRefs: Bool = true,
        nodeBudget: Int = .max, timeLimit: Duration = ComputerUseAXReader.deadline, forChangeCheck: Bool = false
    ) async throws -> ElementRead {
        observeEvents(of: window.app, context: context)
        // Without a query the walk only needs one node past what it lists to report truncation.
        let fingerprintLimit = forChangeCheck ? max(limit, Self.fingerprintNodeBudget) : limit
        let budget = min(query == nil ? fingerprintLimit + 1 : Self.queryNodeBudget, nodeBudget)
        let readLimit = min(timeLimit, ComputerUseAXReader.deadline)
        var tree = try await system.axTree(window, maxDepth, budget, readLimit)
        // A Chromium or Electron window may show only empty groups, or an empty web area, at first
        // contact: the app is asked for its tree and waited for, then the window is read again with
        // the call's own caps.
        if try await wakeWebContent(window, shown: tree.root, context: context) {
            tree = try await system.axTree(window, maxDepth, budget, readLimit)
        }
        // A web window read without the web content it showed before is cut short, not empty:
        // Chrome drops the web tree after input and builds it again after a read, so a read right
        // after a drag lists only the toolbar, and a query over it finds nothing.
        let showsContent = ComputerUseWebContent.hasWebContent(tree.root)
        let cut = try await webContentMissing(tree, showsContent: showsContent, of: window, context: context)
            ? .webContentMissing : tree.cut
        if showsContent, snapshot(of: window, context: context)?.showedWebContent != true {
            updateSnapshot(of: window, context: context) { $0.showedWebContent = true }
        }
        let flat = ComputerUseInspectTree.flatten(tree.root, query: query, limit: limit, maxDepth: maxDepth)
        let whole = !forChangeCheck || fingerprintLimit == limit
            ? flat : ComputerUseInspectTree.flatten(tree.root, query: query, limit: fingerprintLimit, maxDepth: maxDepth)
        // A cancelled read never reaches the agent, so it must not replace the refs it holds.
        try Task.checkCancellation()
        // A partial read may have missed elements even when the limit was not reached.
        var identities: [Int: Identity] = [:]
        var parents: [Int: Int] = [:]
        // Ancestors nearest last, as many as `ComputerUseAXActions.visibleCenter` climbs from the parent.
        func collect(
            _ node: ComputerUseAXNode, above: [(role: String, frame: CGRect)], parent: Int?, depth: Int, rowAbove: Bool
        ) {
            let inRow = rowAbove || node.role == "AXRow"
            if let handle = node.handle {
                parents[handle] = parent
                let area = above.last { $0.role == "AXScrollArea" }?.frame
                identities[handle] = Identity(
                    role: node.role, title: node.title, description: node.description, value: node.value, frame: node.frame,
                    scrollArea: area.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }, depth: depth, inRow: inRow)
            }
            let next = Array((above + [(node.role, node.frame)]).suffix(ComputerUseAXActions.scrollAncestorLevels + 1))
            for child in node.children {
                collect(child, above: next, parent: node.handle ?? parent, depth: depth + 1, rowAbove: inRow)
            }
        }
        collect(tree.root, above: [], parent: nil, depth: 0, rowAbove: false)
        var read = ElementRead(
            truncated: flat.truncated || cut != nil,
            truncatedBy: ComputerUseInspectTree.truncation(limitReached: flat.truncated, cut: cut),
            depthLimited: flat.depthLimited, elements: flat.elements,
            // Elements past the depth limit may have changed as well.
            fingerprintElements: !forChangeCheck || whole.truncated || whole.depthLimited || cut != nil ? nil : whole.elements,
            // Not for a Chromium or Electron window: it rebuilds its tree after input, and a read
            // made mid-rebuild can differ in its first nodes from one before the drag that did nothing.
            prefixHashes: forChangeCheck && !system.isChromium(window.app)
                ? ComputerUseChangeCheck.prefixHashes(
                    tree.root, cut: cut, maxDepth: maxDepth, limit: Self.fingerprintNodeBudget + 1)
                : nil,
            handles: tree.handles, refs: flat.refs, identities: identities, parents: parents)
        if recordRefs {
            assignStableRefs(&read, of: window, context: context)
            record(refs: read, of: window, context: context)
        }
        return read
    }

    /// Renames the read's walk refs to the window's stable ones, so an element keeps its ref when
    /// others come or go before it. Only for a read about to be recorded, with no await in between:
    /// it matches against the snapshot's handles, which `record(refs:)` then replaces.
    /// `fingerprintElements` and `prefixHashes` keep walk refs: the change check must see shifts.
    private func assignStableRefs(_ read: inout ElementRead, of window: ComputerUseWindow, context: CallContext) {
        let before = snapshot(of: window, context: context)
        var table = before?.refTable ?? ComputerUseRefTable()
        // Every walk position up to the last ref the read named, so a first read keeps walk refs;
        // a node without a handle gets a fresh ref each read.
        let named = Array(read.refs.keys) + read.elements.map(\.ref)
        let count = named.compactMap { Int($0.dropFirst()) }.max() ?? 0
        let walk = (0 ..< count).map { (walkRef: "e\($0 + 1)", handle: read.refs["e\($0 + 1)"]) }
        var matches: [Int: Int] = [:]
        let oldHandles = table.handles.values
        if let before, !oldHandles.isEmpty {
            matches = system.matchElements(before.handles, Array(oldHandles), read.handles, Array(read.refs.values))
        }
        // `stable` names every walk position up to the last named ref, so every listed and named
        // ref has a stable one. Were one missing, the element keeps its walk ref in the listing and
        // drops out of `refs` (a stale ref, never a crash or a ref naming two elements).
        let stable = table.assign(walk: walk, matches: matches)
        for index in read.elements.indices {
            read.elements[index].ref = stable[read.elements[index].ref] ?? read.elements[index].ref
        }
        read.refs = Dictionary(
            read.refs.compactMap { walkRef, handle in stable[walkRef].map { ($0, handle) } }, uniquingKeysWith: { first, _ in first })
        read.refTable = table
    }

    /// Whether a read of a Chromium or Electron window lacks the web content it showed before
    /// (`ComputerUseWebContent.mayLackContent`), and a look past the read's depth limit finds
    /// none either. A window that never showed any (a bubble, a popup, a native panel,
    /// about:blank) has none to lack.
    private func webContentMissing(
        _ tree: (root: ComputerUseAXNode, cut: ComputerUseReadCut?, handles: ComputerUseAXHandles),
        showsContent: Bool, of window: ComputerUseWindow, context: CallContext
    ) async throws -> Bool {
        let chromium = system.isChromium(window.app)
        guard ComputerUseWebContent.mayLackContent(
            chromium: chromium, showedContent: snapshot(of: window, context: context)?.showedWebContent == true,
            showsContent: showsContent, cut: tree.cut)
        else { return false }
        // A look that failed can't show the content is there.
        do {
            return try await !probeWebContent(window)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return true
        }
    }

    private func record(refs read: ElementRead, of window: ComputerUseWindow, context: CallContext) {
        // A query or limit only trims what the agent is shown: every element the read named stays
        // usable. One the agent was shown but this read doesn't list must have been carried over by
        // the ref table (the very element it named before, not a number reused after a restart)
        // and still read as the agent saw it; otherwise the ref now names something it never saw,
        // and is dropped.
        let previous = snapshot(of: window, context: context)?.refs ?? [:]
        let listed = Set(read.elements.map(\.ref))
        let origin = window.frame.origin
        func local(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: -origin.x, dy: -origin.y) }
        var refs: [String: ElementRef] = [:]
        for (ref, handle) in read.refs {
            guard let identity = read.identities[handle] else { continue }
            if listed.contains(ref) {
                refs[ref] = ElementRef(
                    handle: handle, role: identity.role, title: identity.title, localFrame: local(identity.frame),
                    localScrollArea: identity.scrollArea.map(local), depth: identity.depth, inRow: identity.inRow,
                    shown: true)
            } else if let seen = previous[ref], seen.shown {
                guard read.refTable?.carried.contains(ref) == true, seen.role == identity.role, seen.title == identity.title
                else { continue }
                refs[ref] = ElementRef(
                    handle: handle, role: seen.role, title: seen.title, localFrame: local(identity.frame),
                    localScrollArea: identity.scrollArea.map(local), depth: identity.depth, inRow: identity.inRow,
                    shown: true)
            } else {
                refs[ref] = ElementRef(
                    handle: handle, role: identity.role, title: identity.title, localFrame: local(identity.frame),
                    localScrollArea: identity.scrollArea.map(local), depth: identity.depth, inRow: identity.inRow,
                    shown: false)
            }
        }
        updateSnapshot(of: window, context: context) {
            $0.refs = refs
            $0.handles = read.handles
            // The table indexes these handles; a read that skipped it starts the table over.
            $0.refTable = read.refTable ?? ComputerUseRefTable()
        }
    }

    private func record(screenshot: ComputerUseScreenshot, of window: ComputerUseWindow, context: CallContext) throws {
        try Task.checkCancellation()
        updateSnapshot(of: window, context: context) { $0.lastScreenshot = (window.frame, screenshot.scale) }
    }

    private func snapshot(of window: ComputerUseWindow, context: CallContext) -> Snapshot? {
        guard context.generation == generations[context.sessionID, default: 0],
              let snapshot = snapshots[SnapshotKey(sessionID: context.sessionID, windowID: window.windowID)],
              snapshot.generation == context.generation, snapshot.pid == window.app.pid
        else { return nil }
        return snapshot
    }

    private func updateSnapshot(of window: ComputerUseWindow, context: CallContext, _ change: (inout Snapshot) -> Void) {
        guard context.generation == generations[context.sessionID, default: 0] else { return }
        var snapshot = snapshot(of: window, context: context)
            ?? Snapshot(generation: context.generation, pid: window.app.pid)
        change(&snapshot)
        snapshots[SnapshotKey(sessionID: context.sessionID, windowID: window.windowID)] = snapshot
    }

    /// Drops the window's refs, and what the agent was sent about it with them: a later read may
    /// give those refs out again without checking that they read as the agent saw them.
    private func dropRefs(of window: ComputerUseWindow, context: CallContext) {
        updateSnapshot(of: window, context: context) {
            $0.refs = [:]
            $0.sent = [:]
            $0.sentVersion += 1
        }
    }

    /// A stop, session end or cancellation since the call started ends it before its next step.
    private func checkStillActive(_ context: CallContext) throws {
        try Task.checkCancellation()
        if epochs[context.sessionID, default: 0] != context.epoch || access.isStopped(session: context.sessionID) {
            throw CancellationError()
        }
        // The turn this call belongs to ended: its grant and refs are gone.
        if generations[context.sessionID, default: 0] != context.generation { throw Refusal(Message.cancelled) }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }

    private static let log = Logger(subsystem: "io.nlopez.alas", category: "computer-use")

    /// Between reads of a web window waiting for its content (`ComputerUseWebContent.keepsWaiting`).
    static let webContentPoll: Duration = .milliseconds(100)
    /// The time limit of each read during that wait.
    static let webContentReadLimit: Duration = .milliseconds(500)

    /// Nodes an inspect with a query may read before filtering.
    static let queryNodeBudget = 10_000

    private static func serialize(_ payload: [String: Any]) -> AlasCLIResponse {
        // JSONSerialization raises an Objective-C exception, which `try?` doesn't catch and which
        // ends the app, on a value it can't write (a NaN): such a result is refused instead.
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return .error(Message.captureFailed("The result could not be encoded."))
        }
        guard data.count <= resultLimit, let json = String(data: data, encoding: .utf8) else {
            return .error(Message.limit)
        }
        return .text([json])
    }

    private static func message(for error: any Error) -> String {
        switch error {
        case ComputerUseSystemError.windowNotFound(let id): Message.windowNotFound(id)
        case ComputerUseSystemError.broughtForward(let error, let note): message(for: error) + note
        case ComputerUseSystemError.windowUnreadable(let id): Message.windowUnreadable(id)
        case ComputerUseSystemError.captureFailed(let reason): Message.captureFailed(reason)
        case ComputerUseSystemError.appNotResponding(let app): Message.captureFailed("\(app) is not responding")
        case ComputerUseSystemError.actionFailed(let reason), ComputerUseSystemError.notActiveWindow(let reason):
            Message.actionFailed(reason)
        case ComputerUseSystemError.openFailed(let reason): Message.openFailed(reason)
        case let refusal as Refusal: refusal.message
        case let failure as FindFailure: failure.message
        case is CancellationError: Message.cancelled
        default: Message.captureFailed(error.localizedDescription)
        }
    }

    static func approvalName(_ access: ComputerUseAppAccess) -> String {
        switch access {
        case .blocked: "blocked"
        case .allowed(let scope): scope.rawValue
        case .denied: "denied"
        case .needsApproval: "needs_approval"
        }
    }

    private static func app(_ app: ComputerUseAppIdentity) -> [String: Any] {
        var object: [String: Any] = ["name": app.name, "pid": Int(app.pid)]
        object["bundle_id"] = app.bundleID
        return object
    }

    /// `off_screen`: none of the window is on a display (another Space, an AeroSpace workspace).
    private static func windowEntry(_ window: ComputerUseWindow, displays: [CGRect]) -> [String: Any] {
        var info: [String: Any] = ["window_id": Int(window.windowID), "frame": frame(window.frame)]
        if !ComputerUseInputGeometry.frameIsOnScreen(window.frame, displays: displays) { info["off_screen"] = true }
        info["title"] = window.title
        return info
    }

    private static func image(_ shot: ComputerUseScreenshot) -> [String: String] {
        ["mime_type": "image/jpeg", "data": shot.jpeg.base64EncodedString()]
    }

    /// An app may report a NaN or infinite position or size; it reads as 0.
    private static func frame(_ rect: CGRect) -> [String: Double] {
        func finite(_ value: CGFloat) -> Double { value.isFinite ? Double(value) : 0 }
        return ["x": finite(rect.origin.x), "y": finite(rect.origin.y), "width": finite(rect.width), "height": finite(rect.height)]
    }

    private static func element(_ element: ComputerUseInspectElement) -> [String: Any] {
        var object: [String: Any] = [
            "ref": element.ref,
            "depth": element.depth,
            "role": element.role,
            "frame": frame(element.frame),
            "enabled": element.isEnabled,
            "focused": element.isFocused,
        ]
        object["subrole"] = element.subrole
        object["title"] = element.title
        object["value"] = element.value
        if let length = element.valueLength {
            object["value_truncated"] = true
            object["value_length"] = length
        }
        object["description"] = element.description
        if !element.isVisible { object["visible"] = false }
        return object
    }

    /// What a reply, or a drag's `to_window`, lists of its window; nil when it withholds the window
    /// or couldn't read it.
    private static func listing(of state: [String: Any]) -> [ComputerUseReplyDiff.Listed]? {
        guard state["credential_prompt"] == nil, state["post_state_error"] == nil else { return nil }
        return (state["elements"] as? [[String: Any]]).map(listed)
    }

    /// The elements of a reply (`element`), each with a hash of all it says.
    private static func listed(_ elements: [[String: Any]]) -> [ComputerUseReplyDiff.Listed] {
        elements.map { ComputerUseReplyDiff.Listed(ref: $0["ref"] as? String ?? "", hash: contentHash($0)) }
    }

    /// Equal for equal objects within one run of the app, whatever order their keys come in.
    private static func contentHash(_ object: [String: Any]) -> Int {
        var hasher = Hasher()
        for (key, value) in object.sorted(by: { $0.key < $1.key }) {
            hasher.combine(key)
            if let nested = value as? [String: Any] {
                hasher.combine(contentHash(nested))
            } else {
                hasher.combine(String(describing: value))
            }
        }
        return hasher.finalize()
    }
}

/// Set once by a stop, session end or cancellation; read by the input between its events.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set() { lock.withLock { value = true } }
}
