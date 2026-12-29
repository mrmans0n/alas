import AlasCore
import ApplicationServices
import CoreGraphics
import Foundation

/// AX actions on elements retained by a read. They run on the reader's serial
/// queue, so they never overlap a walk, with the same per-message timeout.
/// `isCancelled` is checked on the queue right before the AX call, so a Stop
/// that lands while the call waits behind a walk performs nothing. Calls that
/// change the app take the whole `interrupt`: the user may also have come back
/// to it while the call waited.
enum ComputerUseAXActions {
    typealias IsCancelled = @Sendable () -> Bool
    typealias Interrupt = @Sendable () -> ComputerUseInputInterrupt?

    /// An AX call failed in a way an event at the element might still get past.
    struct Unsupported: Error {
        var error: AXError
    }

    /// An AX press the app didn't answer in time (kAXErrorCannotComplete). It most likely took
    /// effect: a modal panel the press opened keeps the app from replying until it closes. The
    /// input counts as delivered, with `unconfirmedWarning`, and is never pressed again.
    struct Unconfirmed: Error {
        var menuItem: String?
        var button: String?
    }

    static let unconfirmedWarning =
        "The app didn't answer in time; the press probably took effect (a modal panel may be open). Inspect to check."

    static func press(
        _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity, interrupt: @escaping Interrupt
    ) async throws {
        try await perform(kAXPressAction, handles, handle, app: app, interrupt: interrupt)
    }

    static func showMenu(
        _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity, interrupt: @escaping Interrupt
    ) async throws {
        try await perform(kAXShowMenuAction, handles, handle, app: app, interrupt: interrupt)
    }

    /// Replaces the element's value. Refuses secure text fields. Throws
    /// `Unsupported` when the element doesn't take a value this way, reads
    /// back as it was, or is a Chromium or Electron web page's field, so typing
    /// can be tried instead; where keys don't reach the window (`keysReach`),
    /// refuses those last two
    /// (`ComputerUseTextCheck.outcome`). A document's text goes as keys, or with a warning
    /// (returned) where they don't reach (`ComputerUseTextCheck.documentRoute`).
    @discardableResult
    static func setValue(
        _ text: String, _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity, keysReach: Bool,
        interrupt: @escaping Interrupt
    ) async throws -> String? {
        try await onQueue(interrupt: interrupt) {
            let element = try resolve(handles, handle)
            try refuseSecure(element, app: app)
            return try setValueChecked(text, element, app: app, keysReach: keysReach, byRef: true)
        }
    }

    /// Refuses typing when the app's focused element is a secure text field.
    /// Proceeds when the focused element can't be read.
    static func refuseSecureFocus(app: ComputerUseAppIdentity, isCancelled: @escaping IsCancelled) async throws {
        try await onQueue(isCancelled) {
            let application = try ComputerUseAXReader.target(app.pid)
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &focused)
                == .success,
                let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
            else { return }
            let element = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(element, ComputerUseAXReader.messagingTimeout)
            if isSecure(element) { throw secureRefusal }
        }
    }

    /// `refuseSecureFocus(app:)` for text typed as keys without a ref, which also refuses a focused
    /// element that doesn't take typed text (`ComputerUseSecureFocus.acceptsTypedKeys`): keys in a
    /// list or outline act on it instead (Finder's type-to-select). Proceeds when the focus can't
    /// be read; nothing focused counts as such only when the app says so.
    static func refuseUntypableFocus(app: ComputerUseAppIdentity, isCancelled: @escaping IsCancelled) async throws {
        try await onQueue(isCancelled) {
            let application = try ComputerUseAXReader.target(app.pid)
            var focused: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &focused)
            let element: AXUIElement?
            if result == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
                element = (focused as! AXUIElement)
            } else if result == .noValue {
                element = nil
            } else {
                return
            }
            if let element {
                AXUIElementSetMessagingTimeout(element, ComputerUseAXReader.messagingTimeout)
                if isSecure(element) { throw secureRefusal }
            }
            let identity = element.map {
                ComputerUseSecureFocus.Element(role: string(of: $0, kAXRoleAttribute), subrole: string(of: $0, kAXSubroleAttribute))
            }
            guard !ComputerUseSecureFocus.acceptsTypedKeys(
                identity, selectsText: element.flatMap(selectedRange(of:)) != nil,
                inWebArea: element.map(isInWebArea) ?? false,
                keyCommandApp: ComputerUseTextCheck.isKeyCommandApp(app, hostPID: getpid()), bundleID: app.bundleID)
            else { return }
            throw ComputerUseSystemError.actionFailed(untypableFocusRefusal(app, role: identity?.role))
        }
    }

    static func untypableFocusRefusal(_ app: ComputerUseAppIdentity, role: String?) -> String {
        let what = role.map { "\(app.name)'s focused element (\($0)) isn't a text input" }
            ?? "Nothing in \(app.name) has keyboard focus"
        return what + ", so typed keys would act on the window instead (in Finder they select another file by its name). "
            + "Nothing was typed. Pass the field's ref from computer_inspect to computer_type, or click the field first "
            + "with computer_click (by ref, or at its x/y in a screenshot). "
            + "For shortcuts, arrow keys or Return, use computer_key."
    }

    /// Refuses a chord that may edit text while a secure field reads as focused: the app's focused
    /// element, or one inside the window. In a web page a field can read as focused while the
    /// keyboard stays in the address bar, which the app reports as its focused element. A read of
    /// the window cut short checks what it reached; the app-level check still runs either way.
    static func refuseSecureFocus(
        _ chord: ComputerUseKeyChord, in window: ComputerUseWindow, isCancelled: @escaping IsCancelled
    ) async throws {
        guard chord.mayEditText else { return }
        let focused = try await focusedElements(in: window, isCancelled: isCancelled)
        if ComputerUseSecureFocus.refuses(chord, focused: focused) { throw secureRefusal }
    }

    /// The same check for a menu item: any of them may paste into the field, so there is no chord to ask.
    static func refuseSecureFocusForMenu(in window: ComputerUseWindow, isCancelled: @escaping IsCancelled) async throws {
        let focused = try await focusedElements(in: window, isCancelled: isCancelled)
        if focused.contains(where: ComputerUseSecureFocus.isSecure) { throw secureRefusal }
    }

    /// The app's focused element and every element inside the window that reads as focused.
    private static func focusedElements(
        in window: ComputerUseWindow, isCancelled: @escaping IsCancelled
    ) async throws -> [ComputerUseSecureFocus.Element] {
        let app = window.app
        var focused = try await onQueue(isCancelled) { () -> [ComputerUseSecureFocus.Element] in
            guard let element = focusedElement(of: app) else { return [] }
            return [ComputerUseSecureFocus.Element(
                role: string(of: element, kAXRoleAttribute), subrole: string(of: element, kAXSubroleAttribute))]
        }
        if let tree = try? await ComputerUseAXReader.read(
            window, maxDepth: secureFocusDepth, nodeBudget: secureFocusNodes, timeLimit: secureFocusTime) {
            func collect(_ node: ComputerUseAXNode) {
                if node.isFocused { focused.append(.init(role: node.role, subrole: node.subrole)) }
                node.children.forEach(collect)
            }
            collect(tree.root)
        }
        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }
        return focused
    }

    static let webAreaAncestorLevels = 32
    private static let webAreaRole = "AXWebArea"
    static let secureFocusDepth = 32
    static let secureFocusNodes = 3000
    static let secureFocusTime: Duration = .milliseconds(500)

    /// For a left click by ref on a web page's field: puts the keyboard in it, as a click would,
    /// where an AX press may only mark it focused inside the page. False, touching nothing, for
    /// any other element (`ComputerUseSecureFocus.focusesOnClick`). A Chromium browser's page
    /// field gets here only when the pointer can't click it in the background
    /// (`ComputerUseClickTarget.pointerFirst`). A secure field may be clicked; only typing into
    /// one is refused.
    static func focusTextEntry(
        _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity, interrupt: @escaping Interrupt
    ) async throws -> Bool {
        try await onQueue(interrupt: interrupt) {
            let element = try resolve(handles, handle)
            let identity = ComputerUseSecureFocus.Element(
                role: string(of: element, kAXRoleAttribute), subrole: string(of: element, kAXSubroleAttribute))
            guard ComputerUseSecureFocus.isTextEntry(identity) else { return false }
            guard ComputerUseSecureFocus.focusesOnClick(identity, inWebArea: isInWebArea(element)) else { return false }
            // Confirmed by the caller through the app's focused element, so the result says nothing.
            AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return true
        }
    }

    /// Whether a left single click on the element may go as a pointer click at its visible centre,
    /// without an AX press (`ComputerUseClickTarget.pointerCandidate`): in a Chromium browser's web
    /// page, where AXPress doesn't reach the content, while that centre is on screen and the app's
    /// own hit test finds the element there. The route decides after the window is made key
    /// (`ComputerUseClickTarget.pointerFirst`).
    static func pointerClickCandidate(
        _ handles: ComputerUseAXHandles, _ handle: Int, in window: ComputerUseWindow, isCancelled: @escaping IsCancelled
    ) async throws -> Bool {
        let app = window.app
        let chromeBrowser = ComputerUseWebContent.chromeBundleIDs.contains(app.bundleID ?? "")
        guard chromeBrowser else { return false }
        let inWebArea = try await onQueue(isCancelled) { try isInWebArea(resolve(handles, handle)) }
        guard inWebArea else { return false }
        let center: CGPoint?
        do {
            center = try await visibleCenter(
                handles, handle, within: window.frame, app: app, requireOwnCenter: true, isCancelled: isCancelled)
        } catch let error as CancellationError {
            throw error
        } catch ComputerUseSystemError.userActive {
            throw ComputerUseSystemError.userActive
        } catch {
            // An element whose frame can't be read gets the AX press, as before.
            center = nil
        }
        let onScreen = center.map {
            ComputerUseInputGeometry.pointIsOnScreen($0, displays: ComputerUseAXReader.displayFrames())
        } ?? false
        var hitOnElement = false
        if let center, onScreen {
            hitOnElement = try await onQueue(isCancelled) { () -> Bool in
                let target = try resolve(handles, handle)
                let application = try ComputerUseAXReader.target(app.pid)
                guard let found = hit(at: center, in: window, application: application) else { return false }
                var pid: pid_t = 0
                guard AXUIElementGetPid(found, &pid) == .success,
                      ComputerUseInputGeometry.pointRoute(
                          point: center, targetPID: app.pid, window: window.frame,
                          appHit: .init(pid: pid, frame: frame(of: found))) == .events
                else { return false }
                return ComputerUseClickTarget.hitReaches(
                    targetAboveHit: level(of: target, above: found, within: ComputerUseClickTarget.hitDescendantLevels),
                    hitAboveTarget: level(of: found, above: target, within: ComputerUseClickTarget.hitAncestorLevels))
            }
        }
        return ComputerUseClickTarget.pointerCandidate(
            leftSingle: true, inWebArea: inWebArea, chromeBrowser: chromeBrowser, centerOnScreen: onScreen,
            hitOnElement: hitOnElement)
    }

    /// How many levels `ancestor` is above `element` (0 for the element itself), looking at most
    /// `levels` up; nil when it isn't there. Call on the AX queue.
    private static func level(of ancestor: AXUIElement, above element: AXUIElement, within levels: Int) -> Int? {
        var current = element
        for level in 0 ... levels {
            if CFEqual(current, ancestor) { return level }
            guard let parent = elementAttribute(current, kAXParentAttribute) else { return nil }
            current = parent
        }
        return nil
    }

    /// Focuses the element before typing into it. Refuses secure text fields. An element that
    /// already has focus keeps its caret and selection (`insertText` focuses a document's text
    /// that way before handing it to keys).
    static func focus(
        _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity, isCancelled: @escaping IsCancelled
    ) async throws {
        try await onQueue(isCancelled) {
            let element = try resolve(handles, handle)
            try refuseSecure(element, app: app)
            let kept = focusedElement(of: app).flatMap { CFEqual($0, element) ? selectedRange(of: element) : nil }
            let result = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            guard result == .success else {
                throw mapped(result, app: app)
                    ?? ComputerUseSystemError.actionFailed("\(app.name) did not focus the element (AXError \(result.rawValue)).")
            }
            if var kept, let value = AXValueCreate(.cfRange, &kept) {
                AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
            }
        }
    }

    /// Whether the element still reads with `role` and `title`; false when it is gone or unreadable.
    static func elementMatches(_ handles: ComputerUseAXHandles, _ handle: Int, role: String, title: String?) async -> Bool {
        await withCheckedContinuation { continuation in
            ComputerUseAXReader.queue.async {
                // Gone, or this process's: never messaged (P5-R13).
                guard let element = try? resolve(handles, handle) else { return continuation.resume(returning: false) }
                var roleValue: CFTypeRef?
                let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue)
                // Gone, or the app isn't answering: either way the ref can't be trusted.
                guard result != .invalidUIElement, result != .cannotComplete else {
                    return continuation.resume(returning: false)
                }
                let liveRole = string(of: element, kAXRoleAttribute) ?? "AXUnknown"
                continuation.resume(returning: liveRole == role && string(of: element, kAXTitleAttribute) == title)
            }
        }
    }

    /// A string attribute, nil when unreadable or empty, the way the reader reports it.
    private static func string(of element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFStringGetTypeID()
        else { return nil }
        let string = value as! String
        return string.isEmpty ? nil : string
    }

    /// Where pointer input lands on the element: the centre of the part its nearest scroll area
    /// and `window` show, global points. Nil when none of it shows, or with `requireOwnCenter` when
    /// its own centre is scrolled or moved out of view.
    static func visibleCenter(
        _ handles: ComputerUseAXHandles, _ handle: Int, within window: CGRect, app: ComputerUseAppIdentity,
        requireOwnCenter: Bool, isCancelled: @escaping IsCancelled
    ) async throws -> CGPoint? {
        try await onQueue(isCancelled) {
            let element = try resolve(handles, handle)
            var position = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(try value(element, kAXPositionAttribute, app: app), .cgPoint, &position),
                  AXValueGetValue(try value(element, kAXSizeAttribute, app: app), .cgSize, &size)
            else { throw noFrame }
            return ComputerUseInputGeometry.visibleCenter(
                of: CGRect(origin: position, size: size), clippedTo: clips(of: element, within: window),
                requireOwnCenter: requireOwnCenter)
        }
    }

    /// Whether any of the element shows in its nearest scroll area and `window`, as inspect's
    /// `visible` says. An element whose frame can't be read counts as shown, as in inspect: an
    /// AX action on it needs no position.
    static func isShown(
        _ handles: ComputerUseAXHandles, _ handle: Int, within window: CGRect, isCancelled: @escaping IsCancelled
    ) async throws -> Bool {
        try await onQueue(isCancelled) {
            let element = try resolve(handles, handle)
            guard let frame = frame(of: element) else { return true }
            return ComputerUseInputGeometry.isShown(frame, clippedTo: clips(of: element, within: window))
        }
    }

    static let hiddenRefusal = ComputerUseSystemError.actionFailed("The element is scrolled out of view or hidden.")

    /// The element at a point as `ComputerUseInputGeometry.pointRoute` weighs it: retained in
    /// `handles` (handle 0), so an AX action can go to it like to an inspected one.
    struct PointElement: Sendable {
        var hit: ComputerUseInputGeometry.PointHit
        var handles: ComputerUseAXHandles
    }

    /// The element at `point`, global points, as the app hit-tests its own windows (also under
    /// other apps' windows), or, when that finds nothing real there
    /// (`ComputerUseInputGeometry.isRealHit`), the deepest element of `window` holding the point
    /// (`path(at:in:application:)`); nil when there is none or it can't be read. Never the
    /// system-wide hit test: what is on top may be Alas's own window (the drawn cursor), and an AX
    /// message to this process runs its AppKit handlers right here, off the main thread.
    static func element(
        at point: CGPoint, in window: ComputerUseWindow, isCancelled: @escaping IsCancelled
    ) async throws -> PointElement? {
        try await onQueue(isCancelled) {
            let application = try ComputerUseAXReader.target(window.app.pid)
            guard let element = hit(at: point, in: window, application: application) else { return nil }
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success else { return nil }
            return PointElement(hit: .init(pid: pid, frame: frame(of: element)), handles: ComputerUseAXHandles([element]))
        }
    }

    /// In an app that hosts content remotely (`ComputerUseRemoteContent`), the element an x/y
    /// input at `point` goes to as AX: the deepest pressable element (click) or scroll area
    /// (scroll) on the way down `window` to the point; nil when there is none.
    static func remoteContentElement(
        at point: CGPoint, in window: ComputerUseWindow, for input: ComputerUseRemoteContent.Input,
        isCancelled: @escaping IsCancelled
    ) async throws -> ComputerUseAXHandles? {
        try await onQueue(isCancelled) {
            let application = try ComputerUseAXReader.target(window.app.pid)
            let path = path(at: point, in: window, application: application)
            let steps = path.map {
                ComputerUseRemoteContent.Step(role: string(of: $0, kAXRoleAttribute) ?? "AXUnknown", actions: actionNames(of: $0))
            }
            return ComputerUseRemoteContent.target(for: input, path: steps).map { ComputerUseAXHandles([path[$0]]) }
        }
    }

    /// The app's own hit at `point` when it is real, else the deepest element of `window` holding
    /// the point; never an element of this process. Call on the AX queue.
    private static func hit(at point: CGPoint, in window: ComputerUseWindow, application: AXUIElement) -> AXUIElement? {
        var element: AXUIElement?
        if AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &element) == .success,
           let element, isMessageable(element) {
            AXUIElementSetMessagingTimeout(element, ComputerUseAXReader.messagingTimeout)
            if ComputerUseInputGeometry.isRealHit(role: string(of: element, kAXRoleAttribute), frame: frame(of: element), point: point) {
                return element
            }
        }
        let path = path(at: point, in: window, application: application)
        // The window alone is no element at the point.
        return path.count > 1 ? path.last : nil
    }

    /// How deep, how wide and how long the walk down a window to the element at a point goes.
    static let descentDepth = 16
    static let descentNodes = 200
    static let descentTime: Duration = .seconds(1)

    /// `window`'s AX window, then at each level the front-most child whose frame holds `point`
    /// (`ComputerUseInputGeometry.frontmostChild`), down to the deepest; empty when the window
    /// can't be found. Never an element of this process. Call on the AX queue.
    static func path(at point: CGPoint, in window: ComputerUseWindow, application: AXUIElement) -> [AXUIElement] {
        guard let root = axWindow(elements(of: application, kAXWindowsAttribute), for: window) else { return [] }
        let deadline = ContinuousClock.now + descentTime
        var path = [root]
        var visited = 0
        for _ in 0 ..< descentDepth {
            var candidates: [AXUIElement] = []
            var layers: [(role: String?, frame: CGRect?)] = []
            for child in children(of: path[path.count - 1]) {
                visited += 1
                // Out of budget mid-level: the front-most child may be among those not read yet.
                guard visited <= descentNodes, ContinuousClock.now < deadline else { return path }
                guard isMessageable(child), let childFrame = frame(of: child),
                      ComputerUseInputGeometry.holds(childFrame, point)
                else { continue }
                candidates.append(child)
                layers.append((string(of: child, kAXRoleAttribute), childFrame))
            }
            guard let index = ComputerUseInputGeometry.frontmostChild(holding: point, in: layers) else { break }
            path.append(candidates[index])
        }
        return path
    }

    /// Whether the element is another process's, which AX messages may go to (P5-R13).
    private static func isMessageable(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && ComputerUseAXReader.mayMessage(pid)
    }

    /// `window` and the element's nearest scroll area: what pointer input at it must land inside.
    private static func clips(of element: AXUIElement, within window: CGRect) -> [CGRect] {
        var clips = [window]
        if let parent = elementAttribute(element, kAXParentAttribute),
           let area = ancestor(of: parent, levels: scrollAncestorLevels, where: {
               string(of: $0, kAXRoleAttribute) == kAXScrollAreaRole
           }),
           let areaFrame = frame(of: area) {
            clips.append(areaFrame)
        }
        return clips
    }

    /// Makes the table or outline row holding the element (itself or up to `rowLevels` above) the
    /// only selected row, as a press on it would: Finder starts a drag only from a row already
    /// selected when the button goes down, and other selected rows would be dragged along.
    /// Sets the table's selected rows, else the row's own selected flag; nothing without a row.
    static func selectRow(_ handles: ComputerUseAXHandles, _ handle: Int, isCancelled: @escaping IsCancelled) async throws {
        try await onQueue(isCancelled) {
            guard let row = ancestor(of: try resolve(handles, handle), levels: rowLevels, where: {
                string(of: $0, kAXRoleAttribute) == kAXRowRole
            }) else { return }
            if let table = elementAttribute(row, kAXParentAttribute),
               [kAXTableRole, kAXOutlineRole].contains(string(of: table, kAXRoleAttribute)),
               isSettable(table, kAXSelectedRowsAttribute),
               AXUIElementSetAttributeValue(table, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success {
                return
            }
            guard isSettable(row, kAXSelectedAttribute) else { return }
            AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        }
    }

    static let rowLevels = 4

    /// Keys and typed text go to the app's key window: makes `window` that window, raising it
    /// if needed, or refuses with `notActiveWindow`. Events posted to the pid can't pick a window
    /// themselves. `raise` only with the app activated: an AXRaise on a background app can bring
    /// it to the front. With `raise` false it only checks.
    static func makeActiveWindow(
        _ window: ComputerUseWindow, raise: Bool, isCancelled: @escaping IsCancelled
    ) async throws {
        try await onQueue(isCancelled) {
            let app = window.app
            let application = try ComputerUseAXReader.target(app.pid)
            let notActive = ComputerUseSystemError.notActiveWindow(
                "Window \(window.windowID) isn't \(app.name)'s active window. Click in it first or pass delivery: \"direct\".")
            var windowsRef: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
            if result == .cannotComplete || result == .apiDisabled, let error = mapped(result, app: app) { throw error }
            guard result == .success, let axWindows = windowsRef as? [AXUIElement],
                  let target = axWindow(axWindows, for: window)
            else { throw notActive }
            if isFocusedWindow(target, window, of: application) { return }
            guard raise else { throw notActive }
            AXUIElementPerformAction(target, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
            guard isFocusedWindow(target, window, of: application) else { throw notActive }
        }
    }

    /// Raises `window` above its app's other windows, without checking focus. For an activated app
    /// only: an AXRaise on a background app can bring it to the front.
    static func raise(_ window: ComputerUseWindow, isCancelled: @escaping IsCancelled) async throws {
        try await onQueue(isCancelled) {
            let app = window.app
            var windowsRef: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(
                try ComputerUseAXReader.target(app.pid), kAXWindowsAttribute as CFString, &windowsRef)
            if result == .cannotComplete || result == .apiDisabled, let error = mapped(result, app: app) { throw error }
            guard result == .success, let axWindows = windowsRef as? [AXUIElement],
                  let target = axWindow(axWindows, for: window)
            else { throw ComputerUseSystemError.windowNotFound(window.windowID) }
            AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        }
    }

    /// Whether `window` is its app's key window: the app reports itself frontmost, which follows
    /// AppKit's activation state rather than the user's front app, and `window` as its focused
    /// window. The focused window alone proves nothing: an inactive app reports its main window
    /// there while it has no key window. A sheet open on `window` counts as `window`: it takes the
    /// keys while it is up. Also returns the focused window's id, nil when unknown.
    static func keyWindowState(
        _ window: ComputerUseWindow, isCancelled: @escaping IsCancelled
    ) async throws -> (isKey: Bool, focusedWindowID: UInt32?) {
        try await onQueue(isCancelled) {
            let app = window.app
            let application = try ComputerUseAXReader.target(app.pid)
            let focused = elementAttribute(application, kAXFocusedWindowAttribute).map(owningWindow(of:))
            let focusedID = focused.flatMap(ComputerUseSkyLight.windowID(of:))
            var windowsRef: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
            if result == .cannotComplete || result == .apiDisabled, let error = mapped(result, app: app) { throw error }
            guard bool(of: application, kAXFrontmostAttribute) == true, let focused else { return (false, focusedID) }
            // Two windows can share a frame and title (a duplicated document); the window id can't.
            if ComputerUseSkyLight.canIdentifyWindows { return (focusedID == window.windowID, focusedID) }
            guard let axWindows = windowsRef as? [AXUIElement],
                  let target = axWindow(axWindows, for: window)
            else { return (false, focusedID) }
            return (CFEqual(focused, target), focusedID)
        }
    }

    /// The AX window behind `window`: by its CG window id where AX can name it, else by frame,
    /// with the title breaking ties.
    private static func axWindow(_ candidates: [AXUIElement], for window: ComputerUseWindow) -> AXUIElement? {
        ComputerUseAXReader.axWindow(candidates, for: window, frame: frame(of:), title: { string(of: $0, kAXTitleAttribute) })
    }

    /// Whether the app's focused window is `target`, the AX window of `window`: by window id where
    /// AX can name it, else by element equality.
    private static func isFocusedWindow(_ target: AXUIElement, _ window: ComputerUseWindow, of application: AXUIElement) -> Bool {
        guard let focused = elementAttribute(application, kAXFocusedWindowAttribute).map(owningWindow(of:)) else { return false }
        if ComputerUseSkyLight.canIdentifyWindows { return ComputerUseSkyLight.windowID(of: focused) == window.windowID }
        return CFEqual(focused, target)
    }

    /// The window a focused sheet is attached to, else the focused window itself.
    private static func owningWindow(of focused: AXUIElement) -> AXUIElement {
        guard string(of: focused, kAXRoleAttribute) == kAXSheetRole,
              let parent = elementAttribute(focused, kAXParentAttribute),
              string(of: parent, kAXRoleAttribute) == kAXWindowRole
        else { return focused }
        return parent
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: point, size: extent)
    }

    /// Throws `Unsupported` when the element doesn't support the action, so an
    /// event at its centre can be tried instead.
    private static func perform(
        _ action: String, _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity,
        interrupt: @escaping Interrupt
    ) async throws {
        try await onQueue(interrupt: interrupt) {
            let element = try resolve(handles, handle)
            let result = AXUIElementPerformAction(element, action as CFString)
            guard result == .success else {
                if result == .cannotComplete { throw Unconfirmed() }
                throw failure(result, app: app)
            }
        }
    }

    /// Errors that mean "not this way": an event may still get the input through.
    private static let fallbackErrors: Set<AXError> = [.actionUnsupported, .attributeUnsupported, .noValue, .illegalArgument]

    /// A failed AX action: `Unsupported` for the errors an event may get past, a tool error otherwise.
    private static func failure(_ result: AXError, app: ComputerUseAppIdentity) -> any Error {
        if let error = mapped(result, app: app) { return error }
        if fallbackErrors.contains(result) { return Unsupported(error: result) }
        return ComputerUseSystemError.actionFailed("\(app.name) refused the action (AXError \(result.rawValue)).")
    }

    /// Runs `body` on the reader's queue. A call cancelled or stopped while
    /// queued makes no AX request.
    /// `onQueue` for a call that changes the app: refused on the queue when the user is working in it.
    private static func onQueue<T: Sendable>(
        interrupt: @escaping Interrupt, _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await onQueue({ interrupt() == .cancelled }) {
            if interrupt() == .userActive { throw ComputerUseSystemError.userActive }
            return try body()
        }
    }

    private static func onQueue<T: Sendable>(
        _ isCancelled: @escaping IsCancelled, _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let cancel = ComputerUseAXReader.CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ComputerUseAXReader.queue.async {
                    if cancel.isSet || isCancelled() {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Result { try body() })
                }
            }
        } onCancel: {
            cancel.set()
        }
    }

    private static func resolve(_ handles: ComputerUseAXHandles, _ handle: Int) throws -> AXUIElement {
        guard let element = handles.element(handle) else { throw ComputerUseSystemError.staleElement }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, ComputerUseAXReader.mayMessage(pid) else {
            throw ComputerUseAXReader.hostRefusal
        }
        AXUIElementSetMessagingTimeout(element, ComputerUseAXReader.messagingTimeout)
        return element
    }

    private static let secureRefusal = ComputerUseSystemError.actionFailed("Secure text fields can't be typed into.")

    /// Read live rather than trusting the cached node: the element may have changed.
    private static func refuseSecure(_ element: AXUIElement, app: ComputerUseAppIdentity) throws {
        var identity: [String?] = []
        for attribute in [kAXRoleAttribute, kAXSubroleAttribute] {
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            if let error = mapped(result, app: app) { throw error }
            identity.append(result == .success ? value as? String : nil)
        }
        if ComputerUseSecureFocus.isSecure(.init(role: identity[0], subrole: identity[1])) { throw secureRefusal }
    }

    /// Some apps expose a password field as the role rather than the subrole.
    private static func isSecure(_ element: AXUIElement) -> Bool {
        ComputerUseSecureFocus.isSecure(.init(role: string(of: element, kAXRoleAttribute), subrole: string(of: element, kAXSubroleAttribute)))
    }

    private static let noFrame = ComputerUseSystemError.actionFailed("The element has no position on screen.")

    private static func value(_ element: AXUIElement, _ attribute: String, app: ComputerUseAppIdentity) throws -> AXValue {
        var ref: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        if let error = mapped(result, app: app) { throw error }
        guard result == .success, let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { throw noFrame }
        return ref as! AXValue
    }

    /// The errors every AX action reports the same way; nil for the rest.
    private static func mapped(_ result: AXError, app: ComputerUseAppIdentity) -> ComputerUseSystemError? {
        switch result {
        case .invalidUIElement: .staleElement
        case .cannotComplete: .actionFailed("\(app.name) is not responding")
        case .apiDisabled: .actionFailed("Accessibility permission is not granted")
        default: nil
        }
    }
}

// MARK: - AX-first delivery

/// Background apps ignore many posted events (chords, typed text before focus lands,
/// scroll wheels, clicks on static text), so these reach the same result through AX.
/// Each throws `Unsupported` when the element offers no AX way, so events can be tried.
extension ComputerUseAXActions {
    /// Menu levels walked for a shortcut: a top-level menu is level 1 (Format > Font > Bold is 2).
    static let menuMaxDepth = 6
    static let menuMaxItems = 2000
    /// Items of a menu a list returns; the rest is left out and the reply says so.
    static let menuMaxListed = 300
    /// Ancestors searched for the scroll area around an element.
    static let scrollAncestorLevels = 8
    static let maxScrollSteps = 100
    /// Scroll bar value moved per line when the bar takes no increment action.
    static let scrollValuePerLine = 0.05
    /// Characters set per AX insert, so a stop or takeover can land between them.
    static let insertChunkCharacters = 200
    /// Values longer than this aren't read back to check an insert; the length check stands in.
    static let valueCheckCharacters = 200_000
    /// After an AX insert or replace left the value as it was, how often and how long it is read
    /// again before the text counts as not taken: an app may update its value a moment later.
    static let landedPolls = 8
    static let landedPoll: TimeInterval = 0.025

    /// Presses the enabled menu item whose shortcut is `chord` and returns its path in the app's
    /// menu titles ("Format > Font > Bold"); nil when no enabled menu item has it.
    /// Skips the Apple menu: its shortcuts (log out, force quit) belong to the system.
    /// Refuses while a secure text field has focus, since a menu item can paste into it.
    static func pressMenuShortcut(
        _ chord: ComputerUseKeyChord, app: ComputerUseAppIdentity,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws -> String? {
        guard ComputerUseMenuShortcut.applies(to: chord) else { return nil }
        let chordVirtualKey = ComputerUseInputPoster.keyCode(for: chord.key).map(Int.init)
        return try await onQueue({ interrupt() == .cancelled }) {
            func matches(_ item: AXUIElement) -> Bool {
                // The shortcut key first: most items have none, which settles them in one read.
                let cmdChar = string(of: item, kAXMenuItemCmdCharAttribute)
                var virtualKey: Int?
                switch chord.key {
                case .character: if cmdChar == nil { return false }
                case .named: virtualKey = number(of: item, kAXMenuItemCmdVirtualKeyAttribute)
                }
                // AppKit validates items against the key window: an inactive app's items read as disabled,
                // and pressing one does nothing.
                return ComputerUseMenuShortcut.matches(
                    chord, cmdChar: cmdChar, virtualKey: virtualKey,
                    mask: number(of: item, kAXMenuItemCmdModifiersAttribute), chordVirtualKey: chordVirtualKey)
                    && bool(of: item, kAXEnabledAttribute) == true
            }
            let application = try ComputerUseAXReader.target(app.pid)
            guard let menuBar = elementAttribute(application, kAXMenuBarAttribute) else { return nil }
            // The first match is pressed, so an item that can't be read is passed over.
            var walk = MenuWalk(reader: MenuReader(app: app, failsOnUnreadable: false), interrupt: interrupt)
            guard let target = try walk.first(under: menuBar, where: { item, _ in matches(item) }) else { return nil }
            return try press(target, app: app, interrupt: interrupt)
        }
    }

    /// Presses the item `path` names and returns its path as the app titles it, joined with " > ".
    /// A path of one title that names no menu bar title is looked for in every menu. Throws
    /// `ComputerUseMenuPath.Failure` when the path names no single item that can be pressed, and
    /// refuses as `pressMenuShortcut` does, plus an item that quits the app, told by its shortcut
    /// or title. `enabledIsReliable`: the app's window is key, so its items' enabled state is real.
    static func pressMenuItem(
        path: [String], app: ComputerUseAppIdentity, enabledIsReliable: Bool,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws -> String {
        try await onQueue({ interrupt() == .cancelled }) {
            let reader = MenuReader(app: app)
            let menuBar = try readMenuBar(reader)
            var walk = MenuWalk(reader: reader, interrupt: interrupt)
            let found = Result {
                try menuItem(path, in: menuBar, enabledIsReliable: enabledIsReliable, walk: &walk)
            }
            // Before the result: a stop cuts the walk short, which reads as an item not found.
            try checkInterrupt(interrupt)
            let target = try found.get()
            return try press(target, app: app, interrupt: interrupt) { try checkPressable(target, reader) }
        }
    }

    /// What must hold of a menu item named by its titles right before it is pressed, read again from
    /// the element: the walk that found it can take seconds, and an app may rebuild its menus meanwhile.
    static func checkPressable(_ target: MenuItem, _ reader: MenuReader) throws {
        // The element may be another item by now. "Run" and "Run…" are different ones here.
        guard let title = try reader.string(of: target.element, kAXTitleAttribute),
              ComputerUseMenuPath.normalized(title) == ComputerUseMenuPath.normalized(target.title)
        else { throw menuUnreadable(reader.app) }
        // By its own shortcut in any language, else by its title.
        let shortcut = try reader.shortcut(of: target.element)
        if ComputerUseMenuShortcut.isQuit(cmdChar: shortcut.cmdChar, mask: shortcut.mask)
            || ComputerUseMenuShortcut.isQuitTitle(title, appName: reader.app.name) {
            throw ComputerUseSystemError.actionFailed(ComputerUseCoordinator.Message.noQuitting)
        }
        guard try reader.menus(of: target.element).isEmpty else { throw ComputerUseMenuPath.Failure.isMenu(path: target.path) }
        guard try reader.isEnabled(target.element) else { throw ComputerUseMenuPath.Failure.disabled(path: target.path) }
    }

    /// One level of the menus, as a list returns it.
    struct ListedMenu: Sendable {
        /// As titled.
        var path: [String]
        var entries: [ComputerUseMenuEntry]
        /// The menu holds more than `entries`.
        var isTruncated: Bool
    }

    /// The menu `path` names ([] is the menu bar, without the Apple menu). Opens and presses nothing.
    static func listMenu(
        path: [String], app: ComputerUseAppIdentity,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws -> ListedMenu {
        try await onQueue({ interrupt() == .cancelled }) {
            let reader = MenuReader(app: app)
            let menuBar = try readMenuBar(reader)
            var walk = MenuWalk(reader: reader, interrupt: interrupt)
            let listed = Result { try listedMenu(path, in: menuBar, walk: &walk) }
            try checkInterrupt(interrupt)
            return try listed.get()
        }
    }

    /// The read of `listMenu`, cut at `menuMaxListed` items.
    static func listedMenu(_ path: [String], in menuBar: AXUIElement, walk: inout MenuWalk) throws -> ListedMenu {
        let reader = walk.reader
        let level = try menuLevel(path, in: menuBar, walk: &walk)
        // Only the item limits may shorten a list: one cut by the clock would pass for the whole menu.
        if walk.isCutShort, walk.itemsRead < menuMaxItems { throw menuUnreadable(reader.app) }
        var entries: [ComputerUseMenuEntry] = []
        for item in level.items.prefix(menuMaxListed) {
            guard walk.hasTime else { throw menuUnreadable(reader.app) }
            let shortcut = try reader.shortcut(of: item.element)
            entries.append(ComputerUseMenuEntry(
                title: item.title,
                shortcut: ComputerUseMenuShortcut.text(cmdChar: shortcut.cmdChar, mask: shortcut.mask),
                isEnabled: try reader.isEnabled(item.element),
                isChecked: try reader.string(of: item.element, kAXMenuItemMarkCharAttribute) != nil,
                hasSubmenu: try !reader.menus(of: item.element).isEmpty))
        }
        return ListedMenu(
            path: level.path, entries: entries, isTruncated: walk.isCutShort || level.items.count > menuMaxListed)
    }

    /// An item of the menus and its titles from the menu bar down.
    struct MenuItem {
        var element: AXUIElement
        var path: [String]
        var title: String { path.last ?? "" }
    }

    /// Reads the elements of an app's menus. An item chosen by its titles is only the right one when
    /// every other was read, so a read that fails throws, unlike one that finds nothing to read (a
    /// separator's title). With `failsOnUnreadable` off both are nil.
    struct MenuReader {
        let app: ComputerUseAppIdentity
        var failsOnUnreadable = true
        var copyValue: (AXUIElement, String) -> (error: AXError, value: CFTypeRef?) = { element, attribute in
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            return (result, value)
        }

        func value(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
            let (error, value) = copyValue(element, attribute)
            switch error {
            case .success: return value
            case .noValue, .attributeUnsupported: return nil
            default:
                guard failsOnUnreadable else { return nil }
                switch error {
                case .invalidUIElement, .apiDisabled: throw mapped(error, app: app) ?? menuUnreadable(app)
                default: throw menuUnreadable(app)
                }
            }
        }

        /// Nil when empty too.
        func string(of element: AXUIElement, _ attribute: String) throws -> String? {
            guard let string = try value(element, attribute) as? String, !string.isEmpty else { return nil }
            return string
        }

        func isEnabled(_ element: AXUIElement) throws -> Bool {
            try value(element, kAXEnabledAttribute) as? Bool == true
        }

        func shortcut(of item: AXUIElement) throws -> (cmdChar: String?, mask: Int?) {
            (try string(of: item, kAXMenuItemCmdCharAttribute), try value(item, kAXMenuItemCmdModifiersAttribute) as? Int)
        }

        func children(of element: AXUIElement) throws -> [AXUIElement] {
            guard let children = try value(element, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
            for child in children {
                AXUIElementSetMessagingTimeout(child, ComputerUseAXReader.messagingTimeout)
            }
            return children
        }

        /// The menu bar's items but the first, the Apple menu: its items (log out, force quit) belong to the system.
        func menuBarItems(of menuBar: AXUIElement) throws -> [AXUIElement] {
            Array(try children(of: menuBar).dropFirst())
        }

        /// The menu a menu bar item or submenu holder opens; empty for an item that opens none.
        func menus(of item: AXUIElement) throws -> [AXUIElement] {
            try children(of: item).filter { try string(of: $0, kAXRoleAttribute) == kAXMenuRole }
        }
    }

    /// A read of an app's menus: at most `menuMaxItems` items, within the reader's deadline and
    /// until the call is cancelled, whether it walks every menu or only the levels a path names.
    struct MenuWalk {
        let reader: MenuReader
        let interrupt: Interrupt
        let deadline = ContinuousClock.now + ComputerUseAXReader.deadline
        var itemsRead = 0
        /// Items were left unread: a match may have been missed.
        var isCutShort = false
        /// Menus below `menuMaxDepth` cut the walk short too, at the cost of a look for them.
        var noticesDepthLimit = false

        init(reader: MenuReader, interrupt: @escaping Interrupt) {
            self.reader = reader
            self.interrupt = interrupt
        }

        var hasTime: Bool { ContinuousClock.now < deadline && interrupt() != .cancelled }

        /// Counts one more item, or marks the walk cut short when it may read no more.
        private mutating func mayRead() -> Bool {
            guard itemsRead < menuMaxItems, hasTime else {
                isCutShort = true
                return false
            }
            itemsRead += 1
            return true
        }

        /// The first item `matches` takes in any menu, depth first; nil when none does or the walk
        /// is cut short. `matches` is given the titles of the menus the item is in.
        mutating func first(
            under menuBar: AXUIElement, where matches: (AXUIElement, [String]) throws -> Bool
        ) throws -> MenuItem? {
            for barItem in try reader.menuBarItems(of: menuBar) {
                for menu in try reader.menus(of: barItem) {
                    if let found = try first(in: menu, level: 1, path: [title(of: barItem)], where: matches) { return found }
                }
            }
            return nil
        }

        private mutating func first(
            in menu: AXUIElement, level: Int, path: [String], where matches: (AXUIElement, [String]) throws -> Bool
        ) throws -> MenuItem? {
            for item in try reader.children(of: menu) {
                guard mayRead() else { return nil }
                guard try reader.string(of: item, kAXRoleAttribute) == kAXMenuItemRole else { continue }
                if try matches(item, path) { return MenuItem(element: item, path: path + [try title(of: item)]) }
                guard level < menuMaxDepth else {
                    if noticesDepthLimit, try !reader.menus(of: item).isEmpty { isCutShort = true }
                    continue
                }
                for submenu in try reader.menus(of: item) {
                    let titles = path + [try title(of: item)]
                    if let found = try first(in: submenu, level: level + 1, path: titles, where: matches) { return found }
                }
            }
            return nil
        }

        /// The items of one level under `path`, without separators and others that have no title.
        mutating func titled(_ elements: [AXUIElement], role: String, under path: [String]) throws -> [MenuItem] {
            var items: [MenuItem] = []
            for element in elements {
                guard mayRead() else { break }
                guard try reader.string(of: element, kAXRoleAttribute) == role,
                      let title = try reader.string(of: element, kAXTitleAttribute)
                else { continue }
                items.append(MenuItem(element: element, path: path + [title]))
            }
            return items
        }

        private func title(of element: AXUIElement) throws -> String {
            try reader.string(of: element, kAXTitleAttribute) ?? "?"
        }
    }

    /// The app's menu bar, for a call that can't go without it.
    private static func readMenuBar(_ reader: MenuReader) throws -> AXUIElement {
        let application = try ComputerUseAXReader.target(reader.app.pid)
        guard let value = try reader.value(application, kAXMenuBarAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw ComputerUseSystemError.actionFailed("\(reader.app.name) has no menu bar.")
        }
        let menuBar = value as! AXUIElement
        AXUIElementSetMessagingTimeout(menuBar, ComputerUseAXReader.messagingTimeout)
        return menuBar
    }

    private static func menuUnreadable(_ app: ComputerUseAppIdentity) -> ComputerUseSystemError {
        .actionFailed("\(app.name)'s menu couldn't be read whole: it is too large, or the app is too slow to answer. Nothing was pressed.")
    }

    /// The items of the menu `path` names, or of the menu bar for an empty one, and `path` as titled.
    /// Reads only the levels on the path.
    private static func menuLevel(
        _ path: [String], in menuBar: AXUIElement, walk: inout MenuWalk
    ) throws -> (path: [String], items: [MenuItem]) {
        var titledPath: [String] = []
        var items = try walk.titled(walk.reader.menuBarItems(of: menuBar), role: kAXMenuBarItemRole, under: [])
        for title in path {
            let holder = try menuItem(title, among: items, under: titledPath, walk: walk)
            titledPath = holder.path
            let opened = try walk.reader.menus(of: holder.element)
            guard !opened.isEmpty else { throw ComputerUseMenuPath.Failure.notMenu(path: titledPath) }
            let children = try opened.flatMap { try walk.reader.children(of: $0) }
            items = try walk.titled(children, role: kAXMenuItemRole, under: titledPath)
        }
        return (titledPath, items)
    }

    /// The one item of a level `title` names; a level that wasn't read whole names none, since the
    /// rest of it may hold another with that title.
    private static func menuItem(
        _ title: String, among items: [MenuItem], under path: [String], walk: MenuWalk
    ) throws -> MenuItem {
        if walk.isCutShort { throw menuUnreadable(walk.reader.app) }
        switch ComputerUseMenuPath.match(title, among: items.map(\.title)) {
        case .one(let index):
            return items[index]
        case .several(let indices):
            throw ComputerUseMenuPath.Failure.ambiguous(title: title, paths: indices.map { items[$0].path })
        case .none(let containing):
            throw ComputerUseMenuPath.Failure.notFound(title: title, under: path, near: containing.map { items[$0].path })
        }
    }

    /// The item `path` names: level by level, or for one title that is none of the menu bar's, the
    /// one item so titled in any menu.
    static func menuItem(
        _ path: [String], in menuBar: AXUIElement, enabledIsReliable: Bool, walk: inout MenuWalk
    ) throws -> MenuItem {
        guard let title = path.last else { throw ComputerUseMenuPath.Failure.isMenu(path: []) }
        let level = try menuLevel(Array(path.dropLast()), in: menuBar, walk: &walk)
        guard path.count == 1 else {
            return try menuItem(title, among: level.items, under: level.path, walk: walk)
        }
        if walk.isCutShort { throw menuUnreadable(walk.reader.app) }
        if case .none = ComputerUseMenuPath.match(title, among: level.items.map(\.title)) {
            return try searchMenus(for: title, in: menuBar, enabledIsReliable: enabledIsReliable, walk: &walk)
        }
        // A menu bar title is a menu's, never an item to press.
        let menu = try menuItem(title, among: level.items, under: level.path, walk: walk)
        throw ComputerUseMenuPath.Failure.isMenu(path: menu.path)
    }

    /// The one-title search of every menu (`ComputerUseMenuPath.choose`).
    private static func searchMenus(
        for title: String, in menuBar: AXUIElement, enabledIsReliable: Bool, walk: inout MenuWalk
    ) throws -> MenuItem {
        let reader = walk.reader
        walk.noticesDepthLimit = true
        let wanted = ComputerUseMenuPath.folded(title)
        var elements: [AXUIElement] = []
        var found: [ComputerUseMenuPath.Found] = []
        // Takes none, so the walk covers every menu: another item may have the same title.
        _ = try walk.first(under: menuBar) { item, path in
            if let itemTitle = try reader.string(of: item, kAXTitleAttribute),
               ComputerUseMenuPath.folded(itemTitle).contains(wanted) {
                elements.append(item)
                found.append(.init(
                    path: path + [itemTitle], isEnabled: try reader.isEnabled(item),
                    hasSubmenu: try !reader.menus(of: item).isEmpty))
            }
            return false
        }
        if walk.isCutShort { throw ComputerUseMenuPath.Failure.tooLarge }
        let index = try ComputerUseMenuPath.choose(title, among: found, enabledIsReliable: enabledIsReliable).get()
        return MenuItem(element: elements[index], path: found[index].path)
    }

    /// A walk can take seconds: the user may have taken over, or the call been stopped, since it started.
    private static func checkInterrupt(_ interrupt: Interrupt) throws {
        switch interrupt() {
        case .cancelled: throw CancellationError()
        case .userActive: throw ComputerUseSystemError.userActive
        case nil: break
        }
    }

    /// The last checks before a menu item is pressed, `check` among them, then the press. Returns
    /// the item's path, which an unconfirmed press carries too.
    private static func press(
        _ target: MenuItem, app: ComputerUseAppIdentity, interrupt: Interrupt, check: () throws -> Void = {}
    ) throws -> String {
        try checkInterrupt(interrupt)
        // A secure field may have taken focus since the walk started, and a menu item can paste into it.
        if let focused = focusedElement(of: app), isSecure(focused) { throw secureRefusal }
        try check()
        let path = target.path.joined(separator: " > ")
        do {
            try press(target.element, app: app)
        } catch var unconfirmed as Unconfirmed {
            unconfirmed.menuItem = path
            throw unconfirmed
        }
        return path
    }

    /// Escape and Return on a window with a sheet or dialog up: presses its cancel or default button
    /// (`ComputerUseDialogButton.resolve`: the sheet's own attribute, else a button by identifier,
    /// title or description) and returns the label it shows. Nil when the chord isn't a bare Escape
    /// or Return, there is no sheet or dialog, or the focused element takes the key itself: a text
    /// area (Return is a new line) or an editable control with a popup, menu or completion list open.
    /// Looks at the window's sheets and child sheets, the app's focused sheet, the window itself as
    /// a dialog, sheets and dialogs the app lists as windows over it, and, for an app hosting its
    /// content remotely or a window off screen, sheets anywhere in its tree. For such a sheet, and
    /// for Return on a panel whose default button can't be read, a key that finds no button fails
    /// rather than going out as events that can't reach it.
    static func pressDialogButton(
        _ chord: ComputerUseKeyChord, in window: ComputerUseWindow,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws -> String? {
        guard chord.modifiers.isEmpty, case .named(let key) = chord.key else { return nil }
        let attribute: String
        switch key {
        case .escape: attribute = kAXCancelButtonAttribute
        case .return: attribute = kAXDefaultButtonAttribute
        default: return nil
        }
        let app = window.app
        return try await onQueue({ interrupt() == .cancelled }) {
            let application = try ComputerUseAXReader.target(app.pid)
            var windowsRef: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsRef)
            if result == .cannotComplete || result == .apiDisabled, let error = mapped(result, app: app) { throw error }
            guard result == .success, let axWindows = windowsRef as? [AXUIElement],
                  let target = axWindow(axWindows, for: window)
            else { return nil }
            if let focused = focusedElement(of: app), takesKeyItself(focused) { return nil }
            var candidates = elements(of: target, sheetsAttribute)
            candidates += children(of: target).filter { string(of: $0, kAXRoleAttribute) == kAXSheetRole }
            if let focused = elementAttribute(application, kAXFocusedWindowAttribute),
               string(of: focused, kAXRoleAttribute) == kAXSheetRole,
               elementAttribute(focused, kAXParentAttribute).map({ CFEqual($0, target) }) == true {
                candidates.append(focused)
            }
            if let subrole = string(of: target, kAXSubroleAttribute), [kAXDialogSubrole, kAXSystemDialogSubrole].contains(subrole) {
                candidates.append(target)
            }
            // A sheet some apps list as a window of their own, over the window it belongs to: one
            // whose parent is the window, or, when its parent names no window, one over no other.
            if candidates.isEmpty, let targetFrame = frame(of: target) {
                func isDialog(_ element: AXUIElement) -> Bool {
                    string(of: element, kAXRoleAttribute) == kAXSheetRole
                        || [kAXDialogSubrole, kAXSystemDialogSubrole].contains(string(of: element, kAXSubroleAttribute) ?? "")
                }
                let others = axWindows.filter { !CFEqual($0, target) && isMessageable($0) }
                for other in others where isDialog(other) {
                    guard let otherFrame = frame(of: other), otherFrame.intersects(targetFrame) else { continue }
                    let parent = elementAttribute(other, kAXParentAttribute)
                    if parent.map({ !CFEqual($0, target) }) ?? true {
                        // Another document's dialog.
                        if let parent, string(of: parent, kAXRoleAttribute) == kAXWindowRole { continue }
                        // Over another document too: whose it is can't be told.
                        let overOther = others.contains { window in
                            !CFEqual(window, other) && !isDialog(window) && frame(of: window)?.intersects(otherFrame) == true
                        }
                        if overOther { continue }
                    }
                    candidates.append(other)
                }
            }
            // A sheet a pane hosted in another process opens (System Settings') sits deeper in the
            // window's tree, among the pane's own elements.
            // Only where a sheet can be that deep: an app hosting its content remotely, or a window
            // off screen, whose sheet can't take posted keys either.
            let displays = ComputerUseAXReader.displayFrames()
            let searchesTree = ComputerUseRemoteContent.hostsContentRemotely(bundleID: app.bundleID)
                || !ComputerUseInputGeometry.frameIsOnScreen(window.frame, displays: displays)
            let remote = candidates.isEmpty && searchesTree ? nestedSheets(in: target) : []
            candidates += remote
            func pressChecked(_ button: AXUIElement, title: String) throws {
                switch interrupt() {
                case .cancelled: throw CancellationError()
                case .userActive: throw ComputerUseSystemError.userActive
                case nil: break
                }
                do {
                    try press(button, app: app)
                } catch var unconfirmed as Unconfirmed {
                    unconfirmed.button = title
                    throw unconfirmed
                }
            }
            // Panels hosted out of process (TextEdit's Save sheet, System Settings' sheets) list the
            // attribute with no value: their buttons are found by identifier or label instead.
            let role: ComputerUseDialogButton.Role = key == .escape ? .cancel : .default
            var unreadable = false
            for candidate in candidates {
                let own = elementAttribute(candidate, attribute)
                if own == nil { unreadable = true }
                let ownInfo = own.map(buttonInfo)
                let buttons = ownInfo?.isEnabled == true ? [] : dialogButtons(in: candidate)
                switch ComputerUseDialogButton.resolve(role, attributeButton: ownInfo, candidates: buttons.map(buttonInfo)) {
                case .attribute(let label):
                    if let own { try pressChecked(own, title: label) }
                    return label
                case .candidate(let index, let label):
                    try pressChecked(buttons[index], title: label)
                    return label
                case .none:
                    continue
                }
            }
            guard !candidates.isEmpty else { return nil }
            // A posted key can't reach a sheet another process draws, or one in a window off screen:
            // saying it was delivered would be wrong. One of the app's own may still take the key.
            if !remote.isEmpty || searchesTree {
                throw ComputerUseSystemError.actionFailed(key == .escape ? noCancelButton : defaultButtonUnreadable)
            }
            // Which button is an unreadable panel's default can't be guessed, and a posted Return
            // doesn't reach it, from a field in it either.
            if unreadable, key == .return { throw ComputerUseSystemError.actionFailed(defaultButtonUnreadable) }
            return nil
        }
    }

    static let noCancelButton =
        "This sheet or dialog has no Cancel button to press for Escape, and a posted key doesn't reach it. Click one of its buttons by ref (computer_inspect lists them)."

    /// How deep, how wide and how long the search of a window's tree for a nested sheet goes.
    static let nestedSheetDepth = 16
    static let nestedSheetNodes = 200
    static let nestedSheetTime: Duration = .seconds(1)

    /// The sheets anywhere in `window`'s tree below its own children, breadth first, within
    /// `nestedSheetDepth` levels, `nestedSheetNodes` elements and `nestedSheetTime`. A sheet's own
    /// contents aren't searched.
    private static func nestedSheets(in window: AXUIElement) -> [AXUIElement] {
        let deadline = ContinuousClock.now + nestedSheetTime
        var level = children(of: window)
        var visited = 0
        var sheets: [AXUIElement] = []
        for _ in 0 ..< nestedSheetDepth {
            var next: [AXUIElement] = []
            for element in level {
                visited += 1
                guard visited <= nestedSheetNodes, ContinuousClock.now < deadline else { return sheets }
                guard isMessageable(element) else { continue }
                if string(of: element, kAXRoleAttribute) == kAXSheetRole {
                    sheets.append(element)
                } else {
                    next += children(of: element)
                }
            }
            guard !next.isEmpty else { break }
            level = next
        }
        return sheets
    }

    static let defaultButtonUnreadable =
        "This dialog's default button can't be pressed with a key here. Click the button by ref (computer_inspect lists the dialog's buttons)."

    /// Levels below a sheet or dialog searched for its buttons, and how many elements.
    static let cancelButtonSearchDepth = 8
    static let cancelButtonSearchNodes = 300

    /// The buttons within `cancelButtonSearchDepth` levels of `dialog`, breadth first, at most
    /// `cancelButtonSearchNodes` elements read, never one of Alas's own.
    private static func dialogButtons(in dialog: AXUIElement) -> [AXUIElement] {
        var level = [dialog]
        var visited = 0
        var buttons: [AXUIElement] = []
        for _ in 0 ..< cancelButtonSearchDepth {
            var next: [AXUIElement] = []
            for element in level {
                for child in children(of: element) {
                    visited += 1
                    guard visited <= cancelButtonSearchNodes else { return buttons }
                    guard isMessageable(child) else { continue }
                    if string(of: child, kAXRoleAttribute) == kAXButtonRole { buttons.append(child) } else { next.append(child) }
                }
            }
            guard !next.isEmpty else { break }
            level = next
        }
        return buttons
    }

    /// A button as `ComputerUseDialogButton.resolve` weighs it.
    private static func buttonInfo(_ button: AXUIElement) -> ComputerUseDialogButton.Candidate {
        .init(title: string(of: button, kAXTitleAttribute), description: string(of: button, kAXDescriptionAttribute),
              identifier: string(of: button, "AXIdentifier"), subrole: string(of: button, kAXSubroleAttribute),
              isEnabled: bool(of: button, kAXEnabledAttribute) != false)
    }

    /// No header constant exists for it.
    private static let sheetsAttribute = "AXSheets"
    private static let expandedAttribute = "AXExpanded"

    /// Whether Escape or Return belongs to the focused element rather than to a dialog button.
    private static func takesKeyItself(_ focused: AXUIElement) -> Bool {
        let role = string(of: focused, kAXRoleAttribute) ?? ""
        if role == kAXTextAreaRole { return true }
        guard [kAXTextFieldRole, kAXComboBoxRole].contains(role) || isSettable(focused, kAXValueAttribute) else { return false }
        if bool(of: focused, expandedAttribute) == true { return true }
        return children(of: focused).contains { child in
            guard [kAXListRole, kAXMenuRole].contains(string(of: child, kAXRoleAttribute) ?? ""),
                  let frame = frame(of: child)
            else { return false }
            return frame.width > 0 && frame.height > 0
        }
    }

    /// An attribute holding a list of elements, with the messaging timeout set on each.
    private static func elements(of element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement]
        else { return [] }
        for element in elements {
            AXUIElementSetMessagingTimeout(element, ComputerUseAXReader.messagingTimeout)
        }
        return elements
    }

    /// Inserts `text` at the element's caret, replacing its selection. Refuses secure text fields.
    /// Focuses the element first, keeping its selection; see `insert` for chunking and interrupts.
    /// A Chromium or Electron web page's field is neither focused nor written here
    /// (`ComputerUseTextCheck.outcome`), nor a document's on screen, which is only focused;
    /// returns the warning for one off screen (`ComputerUseTextCheck.documentRoute`).
    @discardableResult
    static func insertText(
        _ text: String, _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity, keysReach: Bool,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws -> String? {
        let (element, warning) = try await onQueue(interrupt: interrupt) {
            let element = try resolve(handles, handle)
            try refuseSecure(element, app: app)
            try settleWrite(inWebArea: isWebTextEntry(element), app: app, keysReach: keysReach, byRef: true)
            // Only after settleWrite: it sends a Chromium page\'s field and a terminal to keys, line breaks and all.
            try routeLineBreak(text, element, app: app, keysReach: keysReach)
            // Before routing: a document's text typed as keys goes in at the caret kept here.
            focusKeepingSelection(element, app: app)
            let warning = try routeDocument(element, app: app, keysReach: keysReach)
            return (Retained(element), warning)
        }
        try await insert(text, into: textTarget(element.element), app: app, keysReach: keysReach, interrupt: interrupt)
        return warning
    }

    /// Types into the app's focused element: replaces its value or inserts at its caret.
    /// Refuses secure text fields; `Unsupported` when nothing has focus. Returns the warning for a
    /// document's text written off screen (`ComputerUseTextCheck.documentRoute`).
    @discardableResult
    static func typeIntoFocused(
        _ text: String, replace: Bool, app: ComputerUseAppIdentity, keysReach: Bool,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws -> String? {
        let (element, warning) = try await onQueue(interrupt: interrupt) { () -> (Retained?, String?) in
            guard let element = focusedElement(of: app) else { throw Unsupported(error: .noValue) }
            try refuseSecure(element, app: app)
            guard replace else { return (Retained(element), nil) }
            return (nil, try setValueChecked(text, element, app: app, keysReach: keysReach, byRef: false))
        }
        guard let element else { return warning }
        let (inWebArea, documentWarning) = try await onQueue(interrupt: interrupt) {
            let inWebArea = isWebTextEntry(element.element)
            // A Chromium web field goes as keys first, whatever its window.
            try settleWrite(inWebArea: inWebArea, app: app, keysReach: keysReach, byRef: false)
            // Only after settleWrite: it sends a Chromium page\'s field and a terminal to keys, line breaks and all.
            try routeLineBreak(text, element.element, app: app, keysReach: keysReach)
            return (inWebArea, try routeDocument(element.element, app: app, keysReach: keysReach))
        }
        try await insert(
            text, into: textTarget(element.element, inWebArea: inWebArea), app: app, keysReach: keysReach, byRef: false,
            interrupt: interrupt)
        return documentWarning
    }

    /// `ComputerUseTextCheck.documentRoute` for text into the element: `Unsupported` for keys, so
    /// the typing path types it and the document registers the edit; the warning to give when the
    /// AX write goes on into a document off screen. Secure fields were refused before. Call on the
    /// AX queue.
    private static func routeDocument(
        _ element: AXUIElement, app: ComputerUseAppIdentity, keysReach: Bool
    ) throws -> String? {
        // An untitled document's window lists the attribute, without a value.
        let inDocument = elementAttribute(element, kAXWindowAttribute).map {
            attributeNames(of: $0).contains(kAXDocumentAttribute)
        } ?? false
        switch ComputerUseTextCheck.documentRoute(
            inDocument: inDocument, textArea: string(of: element, kAXRoleAttribute) == kAXTextAreaRole,
            inWebArea: inDocument && isInWebArea(element),
            keyCommandApp: ComputerUseTextCheck.isKeyCommandApp(app, hostPID: getpid()), keysReach: keysReach) {
        case .asToday: return nil
        case .keys: throw Unsupported(error: .attributeUnsupported)
        case .axWarned: return ComputerUseTextCheck.documentWarning
        }
    }

    private static func attributeNames(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    /// `settle` for `ComputerUseTextCheck.outcome` before an AX write into an element of the app,
    /// with a terminal's own refusal off screen.
    private static func settleWrite(inWebArea: Bool, app: ComputerUseAppIdentity, keysReach: Bool, byRef: Bool) throws {
        let terminal = ComputerUseTextCheck.isTerminal(app)
        let outcome = ComputerUseTextCheck.outcome(
            nil, inWebArea: inWebArea, chromium: isChromium(app), terminal: terminal, keysReach: keysReach)
        if outcome == .refuse, terminal {
            throw ComputerUseSystemError.actionFailed(ComputerUseTextCheck.offScreenTerminalRefusal(app))
        }
        try settle(outcome, app: app, byRef: byRef)
    }

    /// Sends text with a line break for a Chromium browser's own field to keys (`Unsupported`), or
    /// refuses it off screen (`ComputerUseTextCheck.lineBreakOutcome`). After `settleWrite`, which
    /// already sent a page's field to keys. Call on the AX queue.
    private static func routeLineBreak(
        _ text: String, _ element: AXUIElement, app: ComputerUseAppIdentity, keysReach: Bool
    ) throws {
        switch ComputerUseTextCheck.lineBreakOutcome(
            text, bundleID: app.bundleID, inWebArea: isInWebArea(element), keysReach: keysReach) {
        case .typeAsKeys: throw Unsupported(error: .attributeUnsupported)
        case .refuse: throw ComputerUseSystemError.actionFailed(ComputerUseTextCheck.offScreenLineBreakRefusal(app))
        case .write, .landed: return
        }
    }

    /// Whether a web page's AX read-back is untrusted in the app (`ComputerUseTextCheck.outcome`).
    private static func isChromium(_ app: ComputerUseAppIdentity) -> Bool {
        ComputerUseAppKind.isChromium(app)
    }

    /// Whether the element takes typed text and sits in a web page.
    private static func isWebTextEntry(_ element: AXUIElement) -> Bool {
        ComputerUseSecureFocus.isTextEntry(
            .init(role: string(of: element, kAXRoleAttribute), subrole: string(of: element, kAXSubroleAttribute)))
            && isInWebArea(element)
    }

    /// Whether an `AXWebArea` is among the element's ancestors, itself included.
    private static func isInWebArea(_ element: AXUIElement) -> Bool {
        ancestor(of: element, levels: webAreaAncestorLevels) { string(of: $0, kAXRoleAttribute) == webAreaRole } != nil
    }

    /// Goes on for `.write` and `.landed`; `Unsupported` for `.typeAsKeys`, so the text is typed
    /// as events; the off-screen refusal for `.refuse`, for the field the ref named (`byRef`) or
    /// the focused one.
    private static func settle(_ outcome: ComputerUseTextCheck.Outcome, app: ComputerUseAppIdentity, byRef: Bool) throws {
        switch outcome {
        case .write, .landed: return
        case .typeAsKeys: throw Unsupported(error: .attributeUnsupported)
        case .refuse: throw ComputerUseSystemError.actionFailed(offScreenTypeRefusal(app, byRef ? .refNotTaken : .focusedNotTaken))
        }
    }

    /// Why text can't reach a window off screen, where only accessibility reaches it.
    enum OffScreenText {
        /// The field the ref named doesn't take text through accessibility.
        case refNotTaken
        /// Without a ref, the focused element doesn't.
        case focusedNotTaken
        /// Without a ref, another of the app's windows has focus, so the text would go there.
        case otherWindowFocused
    }

    static func offScreenTypeRefusal(_ app: ComputerUseAppIdentity, _ reason: OffScreenText) -> String {
        let offScreen = "\(app.name)'s window is off screen (it may be on another Space or workspace), so text only reaches "
            + "it through accessibility"
        return switch reason {
        case .refNotTaken:
            offScreen + ", and the field doesn't take text through accessibility; ask the user to bring the window on screen."
        case .focusedNotTaken:
            offScreen + ", and its focused element doesn't take it that way. Use a ref to a text field, or ask the user "
                + "to bring the window on screen."
        case .otherWindowFocused:
            offScreen + ", and another of its windows has focus, so text without a ref would go there. Use a ref to a "
                + "text field in this window, or ask the user to bring the window on screen."
        }
    }

    /// An element carried from one block on the AX queue to the next; only messaged there.
    private struct Retained: @unchecked Sendable {
        let element: AXUIElement
        init(_ element: AXUIElement) { self.element = element }
    }

    /// Focusing a text view may move its caret or drop its selection (an earlier ⌘A), so the
    /// range from before is put back. An element that already has focus is left alone.
    /// Best effort: the insert that follows reports what fails.
    private static func focusKeepingSelection(_ element: AXUIElement, app: ComputerUseAppIdentity) {
        if let focused = focusedElement(of: app), CFEqual(focused, element) { return }
        let range = selectedRange(of: element)
        guard AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
              var range, let value = AXValueCreate(.cfRange, &range)
        else { return }
        AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
    }

    /// The app's focused element as an input could change it; nil when nothing readable has focus.
    /// A secure field's value is never read.
    static func focusState(of app: ComputerUseAppIdentity) async -> ComputerUseWindowFingerprint.Focus? {
        try? await onQueue({ false }) {
            guard let element = focusedElement(of: app) else { return nil }
            let role = string(of: element, kAXRoleAttribute) ?? "AXUnknown"
            var valueHash: Int?
            if !isSecure(element) {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success, let value {
                    valueHash = (value as? String)?.hashValue ?? (value as? NSNumber)?.hashValue
                }
            }
            return ComputerUseWindowFingerprint.Focus(
                role: role, title: string(of: element, kAXTitleAttribute), valueHash: valueHash,
                selectedRange: selectedRange(of: element).map { [$0.location, $0.length] })
        }
    }

    /// The element's own state as an action could change it: value, selection, enabled, title.
    /// Nil when the element is gone. A secure field's value is never read.
    static func stateHash(_ handles: ComputerUseAXHandles, _ handle: Int) async -> Int? {
        try? await onQueue({ false }) {
            // Gone, or this process's: never messaged (P5-R13).
            guard let element = try? resolve(handles, handle) else { return nil }
            var role: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            guard result != .invalidUIElement, result != .cannotComplete else { return nil }
            var hasher = Hasher()
            if !isSecure(element) {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success, let value {
                    hasher.combine((value as? String) ?? (value as? NSNumber)?.stringValue)
                }
            }
            hasher.combine(bool(of: element, kAXSelectedAttribute))
            hasher.combine(bool(of: element, kAXEnabledAttribute))
            hasher.combine(string(of: element, kAXTitleAttribute))
            return hasher.finalize()
        }
    }

    /// Whether the app's focused element is the one behind `handle`.
    static func isFocused(
        _ handles: ComputerUseAXHandles, _ handle: Int, app: ComputerUseAppIdentity, isCancelled: @escaping IsCancelled
    ) async throws -> Bool {
        try await onQueue(isCancelled) {
            let element = try resolve(handles, handle)
            guard let focused = focusedElement(of: app) else { return false }
            return CFEqual(focused, element)
        }
    }

    /// Scrolls the scroll area around the target through its scroll bars, by lines.
    /// Positive `dy` scrolls down and positive `dx` right. A point target must hit `window`.
    /// Checks `interrupt` before every step: once part of the scroll happened it stops there
    /// and reports success, so no event fallback scrolls the same axis again.
    static func scroll(
        _ target: ComputerUseInputTarget, dx: Int, dy: Int, in window: ComputerUseWindow,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws {
        let app = window.app
        try await onQueue({ interrupt() == .cancelled }) {
            let start: AXUIElement
            switch target {
            case .element(let handles, let handle):
                start = try resolve(handles, handle)
            case .point(let point):
                let application = try ComputerUseAXReader.target(app.pid)
                guard let hit = hit(at: point, in: window, application: application) else {
                    throw Unsupported(error: .illegalArgument)
                }
                // Another of the app's windows may be on top at that point; an element found from
                // the window is in it.
                if let hitWindow = elementAttribute(hit, kAXWindowAttribute), axWindow([hitWindow], for: window) == nil {
                    throw Unsupported(error: .illegalArgument)
                }
                start = hit
            }
            guard let area = ancestor(of: start, levels: scrollAncestorLevels, where: {
                string(of: $0, kAXRoleAttribute) == kAXScrollAreaRole
            }) else { throw Unsupported(error: .attributeUnsupported) }
            // Every axis must be scrollable before any moves, so a fallback never scrolls one twice.
            var steps: [(bar: AXUIElement, delta: Int, action: String?, vertical: Bool)] = []
            for (attribute, delta, vertical) in [
                (kAXVerticalScrollBarAttribute, dy, true), (kAXHorizontalScrollBarAttribute, dx, false),
            ] where delta != 0 {
                guard let bar = elementAttribute(area, attribute) else { throw Unsupported(error: .attributeUnsupported) }
                let action = delta > 0 ? kAXIncrementAction : kAXDecrementAction
                if actionNames(of: bar).contains(action) {
                    steps.append((bar, delta, action, vertical))
                } else if isSettable(bar, kAXValueAttribute) {
                    steps.append((bar, delta, nil, vertical))
                } else {
                    throw Unsupported(error: .actionUnsupported)
                }
            }
            var moved = false
            /// False once the scroll should stop where it got to; throws when nothing moved yet.
            func mayContinue() throws -> Bool {
                guard let reason = interrupt() else { return true }
                if moved { return false }
                switch reason {
                case .cancelled: throw CancellationError()
                case .userActive: throw ComputerUseSystemError.userActive
                }
            }
            for step in steps {
                let lines = min(abs(step.delta), maxScrollSteps)
                if let action = step.action {
                    for _ in 0 ..< lines {
                        guard try mayContinue() else { return }
                        let result = AXUIElementPerformAction(step.bar, action as CFString)
                        guard result == .success else {
                            if !moved { throw failure(result, app: app) }
                            // Part of the scroll happened; stop rather than retry it with events.
                            return
                        }
                        moved = true
                    }
                } else {
                    guard try mayContinue() else { return }
                    guard let current = double(of: step.bar, kAXValueAttribute) else {
                        if !moved { throw Unsupported(error: .noValue) }
                        return
                    }
                    let perLine = valuePerLine(of: area, vertical: step.vertical)
                    let offset = Double(lines) * perLine * (step.delta > 0 ? 1 : -1)
                    let next = min(1, max(0, current + offset))
                    let result = AXUIElementSetAttributeValue(step.bar, kAXValueAttribute as CFString, next as CFNumber)
                    guard result == .success else {
                        if !moved { throw failure(result, app: app) }
                        return
                    }
                    moved = true
                }
            }
        }
    }

    /// Points a scrolled line covers, as a wheel line roughly does.
    static let scrollLinePoints = 16.0

    /// The scroll bar value one line moves: a line over the scrollable extent (content minus
    /// visible size), or `scrollValuePerLine` when the sizes can't be read.
    private static func valuePerLine(of area: AXUIElement, vertical: Bool) -> Double {
        var contents: CFTypeRef?
        guard let visible = frame(of: area),
              AXUIElementCopyAttributeValue(area, kAXContentsAttribute as CFString, &contents) == .success,
              let content = (contents as? [AXUIElement])?.first
        else { return scrollValuePerLine }
        AXUIElementSetMessagingTimeout(content, ComputerUseAXReader.messagingTimeout)
        guard let contentFrame = frame(of: content) else { return scrollValuePerLine }
        let extent = vertical ? contentFrame.height - visible.height : contentFrame.width - visible.width
        guard extent > 0 else { return scrollValuePerLine }
        return min(1, max(0, scrollLinePoints / Double(extent)))
    }

    /// A left click on an element without AXPress, decided by `ComputerUseClickTarget`: presses
    /// the nearest pressable element below the first container, else selects the row that
    /// container is. A double click selects the row, then opens it.
    static func pressOrSelectNearest(
        _ handles: ComputerUseAXHandles, _ handle: Int, count: Int, app: ComputerUseAppIdentity,
        interrupt: @escaping Interrupt
    ) async throws {
        let sidebar = try await onQueue(interrupt: interrupt) { () -> SidebarOpen? in
            let element = try resolve(handles, handle)
            var elements = [element]
            var links = [(role: string(of: element, kAXRoleAttribute) ?? "AXUnknown", actions: actionNames(of: element))]
            // The pressable levels plus the container above them, which may be the row to select.
            while elements.count <= ComputerUseClickTarget.maxLevels,
                  !ComputerUseClickTarget.stopRoles.contains(links[links.count - 1].role),
                  let parent = elementAttribute(elements[elements.count - 1], kAXParentAttribute) {
                elements.append(parent)
                links.append((string(of: parent, kAXRoleAttribute) ?? "AXUnknown", actionNames(of: parent)))
            }
            switch ComputerUseClickTarget.choose(chain: links) {
            case .press(let index) where count == 1:
                try press(elements[index], app: app)
                return nil
            case .selectRow(let index):
                let row = elements[index]
                let sidebar = count == 1 ? sourceListOpen(row, below: elements[..<index], app: app) : nil
                try select(row, app: app)
                guard count == 2 else { return sidebar }
                // Selected but not opened: the double click as events finishes it.
                guard let open = [openAction, kAXPressAction].first(where: links[index].actions.contains) else {
                    throw Unsupported(error: .actionUnsupported)
                }
                try press(row, action: open, app: app)
                return nil
            case .press, .none:
                throw Unsupported(error: .actionUnsupported)
            }
        }
        // The selection may navigate by itself; opening the cell as well would navigate twice.
        guard let sidebar, (try? await Task.sleep(for: sidebarNavigationWait)) != nil else { return }
        _ = try? await onQueue(interrupt: interrupt) {
            guard string(of: sidebar.window.element, kAXTitleAttribute) == sidebar.title else { return }
            _ = try? press(sidebar.cell.element, action: openAction, app: app)
        }
    }

    /// A sidebar cell to open once the row is selected, unless the window navigated by itself.
    private struct SidebarOpen: @unchecked Sendable {
        var cell: Retained
        var window: Retained
        /// The window's title before the selection.
        var title: String?
    }

    /// How long a sidebar selection gets to navigate its window before the cell is opened.
    static let sidebarNavigationWait: Duration = .milliseconds(150)
    private static let finderBundleID = "com.apple.finder"

    /// No header constant exists for it.
    private static let openAction = "AXOpen"
    private static let sourceListSubrole = "AXSourceList"

    /// Finder's sidebar (a source list) navigates on a single click, which selecting the row may
    /// not do: the cell that was clicked, else the row's first cell that opens, with the window's
    /// title before the selection. Read before selecting; nil for any other app or table.
    /// Best effort, since the row is selected either way.
    private static func sourceListOpen(
        _ row: AXUIElement, below chain: ArraySlice<AXUIElement>, app: ComputerUseAppIdentity
    ) -> SidebarOpen? {
        guard app.bundleID == finderBundleID,
              let outline = elementAttribute(row, kAXParentAttribute),
              string(of: outline, kAXRoleAttribute) == kAXOutlineRole,
              string(of: outline, kAXSubroleAttribute) == sourceListSubrole,
              let window = elementAttribute(row, kAXWindowAttribute)
        else { return nil }
        let opens = { (element: AXUIElement) in actionNames(of: element).contains(openAction) }
        // The chain runs from the clicked element up to the row: the last entry is the row's child.
        guard let cell = chain.last.flatMap({ opens($0) ? $0 : nil }) ?? children(of: row).first(where: opens) else { return nil }
        return SidebarOpen(cell: Retained(cell), window: Retained(window), title: string(of: window, kAXTitleAttribute))
    }

    /// Selects the row through its table or outline (`AXSelectedRows`), else the row's own
    /// `AXSelected`, then reads it back: some apps report success and select nothing, which is
    /// `Unsupported` so the click goes as events instead.
    private static func select(_ row: AXUIElement, app: ComputerUseAppIdentity) throws {
        let container = elementAttribute(row, kAXParentAttribute)
        var result = AXError.attributeUnsupported
        if let container, isSettable(container, kAXSelectedRowsAttribute) {
            result = AXUIElementSetAttributeValue(container, kAXSelectedRowsAttribute as CFString, [row] as CFArray)
        }
        if result != .success {
            result = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        }
        if let error = mapped(result, app: app) { throw error }
        guard isSelected(row, in: container) else { throw Unsupported(error: result == .success ? .actionUnsupported : result) }
    }

    private static func isSelected(_ row: AXUIElement, in container: AXUIElement?) -> Bool {
        if bool(of: row, kAXSelectedAttribute) == true { return true }
        guard let container else { return false }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(container, kAXSelectedRowsAttribute as CFString, &value) == .success,
              let rows = value as? [AXUIElement]
        else { return false }
        return rows.contains { CFEqual($0, row) }
    }

    private static func press(_ element: AXUIElement, action: String = kAXPressAction, app: ComputerUseAppIdentity) throws {
        let result = AXUIElementPerformAction(element, action as CFString)
        guard result == .success else {
            // A modal panel opened by the action keeps the app from answering in time.
            if result == .cannotComplete { throw Unconfirmed() }
            throw failure(result, app: app)
        }
    }

    /// Sets the selected text `insertChunkCharacters` characters at a time, checking `interrupt`
    /// between chunks: a stop throws `CancellationError` and a takeover `userTookOver` with the
    /// characters inserted so far. Checks the first chunk went in by reading the value back
    /// (`ComputerUseTextCheck`), or its length where the value can't be read, since some apps
    /// (Chromium) report success and insert nothing; that first failure is `Unsupported`, so events
    /// may type the text instead, or the off-screen refusal where they don't reach the window
    /// (`keysReach`). A Chromium or Electron web page's field (`TextTarget.inWebArea`) is never written.
    /// Any later failure is a tool error, so nothing already inserted gets typed twice.
    /// Each chunk goes at the caret the text so far left (from the selection read before the first
    /// one): the user or the app moving the caret in between stops the input rather than splitting
    /// the text across two places. Without a readable selection the chunks go wherever the caret is.
    static func insert(
        _ text: String, into target: TextTarget, app: ComputerUseAppIdentity, keysReach: Bool = true, byRef: Bool = true,
        interrupt: @escaping @Sendable () -> ComputerUseInputInterrupt?
    ) async throws {
        let total = text.count
        var chunks: [String] = []
        var rest = Substring(text)
        repeat {
            let chunk = String(rest.prefix(insertChunkCharacters))
            rest = rest.dropFirst(chunk.count)
            chunks.append(chunk)
        } while !rest.isEmpty
        var typed = 0
        var typedUTF16 = 0
        var start: Int?
        for (index, chunk) in chunks.enumerated() {
            if index > 0 { await Task.yield() }
            let (typedSoFar, utf16SoFar, startLocation) = (typed, typedUTF16, start)
            start = try await onQueue({ interrupt() == .cancelled }) { () -> Int? in
                let moved = ComputerUseSystemError.actionFailed(
                    "\(app.name) moved the text cursor; stopped after typing \(typedSoFar) of \(total) characters.")
                var startLocation = startLocation
                var countBefore: Int?
                var selection: CFRange?
                var valueBefore: String?
                if typedSoFar == 0 {
                    try settleWrite(inWebArea: target.inWebArea, app: app, keysReach: keysReach, byRef: byRef)
                    guard target.canSetSelectedText() else { throw Unsupported(error: .attributeUnsupported) }
                    countBefore = target.characterCount()
                    selection = target.selectedRange()
                    startLocation = selection?.location
                    if (countBefore ?? 0) <= valueCheckCharacters { valueBefore = target.value() }
                } else {
                    switch interrupt() {
                    case .cancelled: throw CancellationError()
                    case .userActive: throw ComputerUseSystemError.userTookOver(typed: typedSoFar, of: total)
                    case nil: break
                    }
                    if let startLocation {
                        let caret = CFRange(location: startLocation + utf16SoFar, length: 0)
                        // The app may have moved the selection since the last chunk's check: stop rather than
                        // put the caret back where the text may no longer belong.
                        guard let live = target.selectedRange(), live.location == caret.location, live.length == 0,
                              target.setSelectedRange(caret)
                        else { throw moved }
                    }
                }
                let result = target.setSelectedText(chunk)
                guard result == .success else {
                    if typedSoFar == 0 { throw failure(result, app: app) }
                    throw ComputerUseSystemError.actionFailed(
                        "\(app.name) stopped taking the text after \(typedSoFar) of \(total) characters (AXError \(result.rawValue)).")
                }
                if typedSoFar == 0, !chunk.isEmpty {
                    var landed = awaitLanded {
                        ComputerUseTextCheck.insert(
                            chunk, before: valueBefore, selection: selection.map { (location: $0.location, length: $0.length) },
                            after: valueBefore == nil ? nil : target.value())
                    }
                    // Only with nothing selected does an unchanged length prove nothing went in, so events can't type it twice.
                    if landed == .unknown, selection?.length == 0, let countBefore, target.characterCount() == countBefore {
                        landed = .unchanged
                    }
                    try settle(
                        ComputerUseTextCheck.outcome(landed, inWebArea: false, chromium: false, keysReach: keysReach),
                        app: app, byRef: byRef)
                }
                return startLocation
            }
            typed += chunk.count
            typedUTF16 += chunk.utf16.count
        }
    }

    /// A text check's verdict, read again while it says unchanged, up to `landedPolls` times.
    /// Blocks the AX queue it runs on, only while nothing seems to have gone in.
    private static func awaitLanded(_ check: () -> ComputerUseTextCheck.Verdict) -> ComputerUseTextCheck.Verdict {
        var verdict = check()
        var polls = 0
        while verdict == .unchanged, polls < landedPolls {
            Thread.sleep(forTimeInterval: landedPoll)
            polls += 1
            verdict = check()
        }
        return verdict
    }

    /// The text operations chunked insertion uses on one element. Only called on the AX queue.
    struct TextTarget: @unchecked Sendable {
        var canSetSelectedText: () -> Bool
        var characterCount: () -> Int?
        var selectedRange: () -> CFRange?
        var setSelectedRange: (CFRange) -> Bool
        var setSelectedText: (String) -> AXError
        /// The whole value, empty included; nil when it can't be read.
        var value: () -> String? = { nil }
        /// A text-entry element inside a web page, which AX doesn't write in a Chromium or Electron
        /// app (`ComputerUseTextCheck.outcome`).
        var inWebArea = false
    }

    private static func textTarget(_ element: AXUIElement, inWebArea: Bool = false) -> TextTarget {
        TextTarget(
            canSetSelectedText: { isSettable(element, kAXSelectedTextAttribute) },
            characterCount: { number(of: element, kAXNumberOfCharactersAttribute) },
            selectedRange: { selectedRange(of: element) },
            setSelectedRange: { range in
                var range = range
                guard let value = AXValueCreate(.cfRange, &range) else { return false }
                return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
            },
            setSelectedText: { AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, $0 as CFString) },
            value: { textValue(of: element) }, inWebArea: inWebArea)
    }

    /// The element's value as text, empty included; nil when it isn't a string or can't be read.
    private static func textValue(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFStringGetTypeID()
        else { return nil }
        return (value as! String)
    }

    /// Sets the element's whole value and reads it back; `Unsupported` when it stayed as it was,
    /// so events can type the text instead (`ComputerUseTextCheck.outcome`, which also keeps a web
    /// page's field from being written at all, and `documentRoute`, a document's text area on screen).
    /// Returns the warning for a document's written off screen. Call on the AX queue.
    private static func setValueChecked(
        _ text: String, _ element: AXUIElement, app: ComputerUseAppIdentity, keysReach: Bool, byRef: Bool
    ) throws -> String? {
        try settleWrite(inWebArea: isWebTextEntry(element), app: app, keysReach: keysReach, byRef: byRef)
        // Only after settleWrite: it sends a Chromium page\'s field and a terminal to keys, line breaks and all.
        try routeLineBreak(text, element, app: app, keysReach: keysReach)
        let warning = try routeDocument(element, app: app, keysReach: keysReach)
        let before = isLong(element) ? nil : textValue(of: element)
        let result = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
        guard result == .success else { throw failure(result, app: app) }
        guard let before else { return warning }
        let landed = awaitLanded { ComputerUseTextCheck.replace(with: text, before: before, after: textValue(of: element)) }
        try settle(
            ComputerUseTextCheck.outcome(landed, inWebArea: false, chromium: false, keysReach: keysReach), app: app, byRef: byRef)
        return warning
    }

    private static func isLong(_ element: AXUIElement) -> Bool {
        (number(of: element, kAXNumberOfCharactersAttribute) ?? 0) > valueCheckCharacters
    }

    private static func focusedElement(of app: ComputerUseAppIdentity) -> AXUIElement? {
        guard let application = try? ComputerUseAXReader.target(app.pid) else { return nil }
        return elementAttribute(application, kAXFocusedUIElementAttribute)
    }

    private static func ancestor(
        of element: AXUIElement, levels: Int, where predicate: (AXUIElement) -> Bool
    ) -> AXUIElement? {
        var current = element
        for _ in 0 ... levels {
            if predicate(current) { return current }
            guard let parent = elementAttribute(current, kAXParentAttribute) else { return nil }
            current = parent
        }
        return nil
    }

    /// An element-valued attribute, with the messaging timeout set on it.
    private static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let result = value as! AXUIElement
        AXUIElementSetMessagingTimeout(result, ComputerUseAXReader.messagingTimeout)
        return result
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement]
        else { return [] }
        for child in children {
            AXUIElementSetMessagingTimeout(child, ComputerUseAXReader.messagingTimeout)
        }
        return children
    }

    private static func actionNames(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    private static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
    }

    private static func number(of element: AXUIElement, _ attribute: String) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFNumberGetTypeID()
        else { return nil }
        return (value as! NSNumber).intValue
    }

    private static func double(of element: AXUIElement, _ attribute: String) -> Double? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFNumberGetTypeID()
        else { return nil }
        return (value as! NSNumber).doubleValue
    }

    private static func bool(of element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return nil }
        return CFBooleanGetValue((value as! CFBoolean))
    }

    private static func selectedRange(of element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range : nil
    }
}
