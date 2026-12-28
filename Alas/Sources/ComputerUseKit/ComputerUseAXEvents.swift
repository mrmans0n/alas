import AlasCore
import ApplicationServices
import Foundation

/// Records when the driven apps post accessibility notifications, so a window can be read back
/// once its app has reacted to an input. The Accessibility calls and the callbacks run on one
/// thread of its own; callers only queue work for it or read what was recorded.
/// An event's time is when its callback runs, which is late while the thread registers another
/// app: one posted before an input can then look like a reaction to it.
final class ComputerUseAXEvents: @unchecked Sendable {
    static let shared = ComputerUseAXEvents()

    /// Older events say nothing about the input being settled.
    private static let maxAge: Duration = .seconds(5)
    private static let maxEvents = 2_000
    /// Registering is given up after this long: an app that stopped answering would hold up the
    /// thread, and with it the other apps' events, once per notification.
    private static let registrationLimit: Duration = .seconds(1)

    private static let notifications = [
        kAXFocusedUIElementChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
        kAXSheetCreatedNotification,
        kAXCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXValueChangedNotification,
        kAXTitleChangedNotification,
        kAXSelectedChildrenChangedNotification,
        kAXSelectedRowsChangedNotification,
        kAXSelectedTextChangedNotification,
        kAXRowCountChangedNotification,
        kAXLayoutChangedNotification,
        kAXMenuOpenedNotification,
        kAXMenuClosedNotification,
        "AXLoadComplete", // no constant for it
    ]

    private struct Posted {
        var time: ContinuousClock.Instant
        var source: Int
    }

    /// Guards the fields below it, and is never held during an Accessibility call.
    private let lock = NSLock()
    /// What each observed app posted, oldest first; an app without an entry isn't observed.
    private var posted: [pid_t: [Posted]] = [:]
    /// The thread's run loop, once it runs.
    private var runLoop: CFRunLoop?
    /// Work queued before the run loop was there.
    private var pending: [@Sendable () -> Void] = []
    private var threadStarted = false

    /// Only used on the thread.
    private var observers: [pid_t: AXObserver] = [:]

    private init() {}

    /// Starts recording the app's notifications, on the thread; does nothing for an observed app.
    func observe(_ app: ComputerUseAppIdentity) {
        let pid = app.pid
        guard ComputerUseAXReader.mayMessage(pid) else { return }
        onThread { self.addObserver(pid) }
    }

    /// Queued like `observe`, so it also undoes one that hasn't run yet.
    func stop(_ pid: pid_t) {
        guard ComputerUseAXReader.mayMessage(pid) else { return }
        onThread { self.removeObserver(pid) }
    }

    /// What the app posted lately, relative to `start`; nil when it isn't observed.
    func events(_ pid: pid_t, since start: ContinuousClock.Instant) -> [ComputerUseSettleEvent]? {
        let oldest = ContinuousClock.now - Self.maxAge
        return lock.withLock { posted[pid] }?.filter { $0.time >= oldest }.map {
            ComputerUseSettleEvent(offset: $0.time - start, source: $0.source)
        }
    }

    // MARK: The thread

    /// Queues `work` for the thread, in order, starting the thread the first time.
    private func onThread(_ work: @escaping @Sendable () -> Void) {
        lock.withLock {
            if let runLoop {
                Self.enqueue(work, on: runLoop)
                return
            }
            pending.append(work)
            guard !threadStarted else { return }
            threadStarted = true
            let thread = Thread { self.run() }
            thread.name = "Computer use accessibility events"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    private static func enqueue(_ work: @escaping @Sendable () -> Void, on runLoop: CFRunLoop) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { autoreleasepool { work() } }
        CFRunLoopWakeUp(runLoop)
    }

    /// The thread's body. It stays for the process's life, asleep while no app is observed.
    private func run() {
        guard let current = CFRunLoopGetCurrent() else { return }
        // A run loop without a source returns at once.
        RunLoop.current.add(NSMachPort(), forMode: .default)
        lock.withLock {
            for work in pending { Self.enqueue(work, on: current) }
            pending = []
            runLoop = current
        }
        CFRunLoopRun()
    }

    private func addObserver(_ pid: pid_t) {
        guard observers[pid] == nil else { return }
        var created: AXObserver?
        // The callback sends the element no message: it runs for every notification of the app.
        let result = AXObserverCreate(pid, { _, element, notification, refcon in
            let time = ContinuousClock.now
            var hasher = Hasher()
            hasher.combine(CFHash(element))
            hasher.combine(CFHash(notification))
            ComputerUseAXEvents.shared.record(
                Posted(time: time, source: hasher.finalize()), pid: pid_t(Int(bitPattern: refcon)))
        }, &created)
        guard result == .success, let observer = created else { return }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, ComputerUseAXReader.messagingTimeout)
        // The pid itself rather than a pointer, so nothing has to outlive the observer.
        let refcon = UnsafeMutableRawPointer(bitPattern: Int(pid))
        let deadline = ContinuousClock.now + Self.registrationLimit
        var accepted = false
        for notification in Self.notifications {
            // An app may refuse some of them; the others still tell when it reacts.
            if AXObserverAddNotification(observer, application, notification as CFString, refcon) == .success {
                accepted = true
            }
            // With only the first ones added, a focus change would look like the whole reaction.
            // Left unobserved, the app gets the fixed delay. The coordinator asks once per session
            // and turn, so it is tried again in the session's next turn, or by another session.
            guard ContinuousClock.now < deadline else { return }
        }
        guard accepted else { return }
        observers[pid] = observer
        lock.withLock { posted[pid] = [] }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    /// Releasing the observer ends its registrations; removing them one by one would message an
    /// app that may be gone.
    private func removeObserver(_ pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        lock.withLock { posted[pid] = nil }
    }

    private func record(_ event: Posted, pid: pid_t) {
        lock.withLock {
            guard var events = posted.removeValue(forKey: pid) else { return }
            events.append(event)
            let oldest = event.time - Self.maxAge
            let expired = events.firstIndex { $0.time >= oldest } ?? 0
            events.removeFirst(max(expired, events.count - Self.maxEvents))
            posted[pid] = events
        }
    }
}
