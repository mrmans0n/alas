import Foundation
import Observation

/// Contiguity check for one attachment's output stream. A gap means bytes
/// are missing, so continuing from it would corrupt the screen: the viewer
/// asks for a fresh snapshot and ignores output until it arrives.
struct PeerConsoleStreamOrder {
    enum Decision: Equatable {
        case write
        case drop
        case resync
    }

    /// Next expected output sequence; nil before a snapshot or while one is
    /// awaited after a gap.
    private var expected: Int?

    mutating func snapshot(sequence: Int) {
        expected = sequence + 1
    }

    mutating func output(sequence: Int) -> Decision {
        guard let expected else { return .drop }
        guard sequence == expected else {
            self.expected = nil
            return .resync
        }
        self.expected = expected + 1
        return .write
    }
}

/// Holds VT bytes until the local surface is at least the host's grid.
///
/// The host lays its screen out for its own rows and columns. Writing that
/// into a smaller surface scrolls rows off the top and clamps cursor moves,
/// and the surface only reaches its final size once it has font metrics, so
/// bytes wait until the grid fits. A snapshot supersedes anything held.
struct PeerConsoleWriteGate {
    /// Held bytes beyond this are dropped and a fresh snapshot is needed.
    /// Room for the largest capture zmx can send, its reset prefix, and the
    /// output that follows it while the grid settles.
    static let maxHeldBytes = ZmxIPC.maxPayloadLength + 1024 * 1024

    enum Result: Equatable {
        case write(Data)
        /// `armFallback` is true when this starts a hold, so the caller can
        /// start a timer for a surface that never reports a fitting grid.
        case hold(armFallback: Bool)
        case resync
    }

    private var held: [Data] = []
    private var heldBytes = 0
    private var fits = false

    mutating func snapshot(_ data: Data) -> Result {
        held = []
        heldBytes = 0
        return output(data)
    }

    mutating func output(_ data: Data) -> Result {
        if fits { return .write(data) }
        let startsHold = held.isEmpty
        held.append(data)
        heldBytes += data.count
        guard heldBytes <= Self.maxHeldBytes else {
            held = []
            heldBytes = 0
            return .resync
        }
        return .hold(armFallback: startsHold)
    }

    /// The fallback timer fired: show held bytes rather than nothing. A
    /// no-op when they were already written.
    mutating func fallback() -> Data? {
        guard !held.isEmpty else { return nil }
        return gridChanged(surfaceFits: true)
    }

    /// The surface or host grid changed. Returns held bytes, in order, once
    /// the surface covers the host grid.
    mutating func gridChanged(surfaceFits: Bool) -> Data? {
        fits = surfaceFits
        guard fits, !held.isEmpty else { return nil }
        let data = held.reduce(Data(), +)
        held = []
        heldBytes = 0
        return data
    }
}

/// Sizing math for showing the host's grid in a local pane.
enum PeerConsoleLayout {
    /// Smallest font Fit will choose; below it the grid scrolls instead.
    static let minimumFitFontSize: Float = 6

    /// The host grid in points, plus one cell of slack for Ghostty's padding.
    static func extent(rows: Int, columns: Int, cell: CGSize) -> CGSize {
        CGSize(width: CGFloat(columns + 1) * cell.width, height: CGFloat(rows + 1) * cell.height)
    }

    /// The font size, in half points, at which the host grid fits `pane`,
    /// given the cell size at `base`. Never larger than `base`.
    static func fitFontSize(base: Float, baseCell: CGSize, rows: Int, columns: Int, pane: CGSize) -> Float {
        let needed = extent(rows: rows, columns: columns, cell: baseCell)
        let scale = min(pane.width / needed.width, pane.height / needed.height, 1)
        let size = (base * Float(scale) * 2).rounded(.down) / 2
        return max(minimumFitFontSize, size)
    }

    /// The inverse of `extent`: the largest grid whose extent fits `pane`.
    static func grid(fitting pane: CGSize, cell: CGSize) -> AlasGhostty.SurfaceView.GridSize {
        AlasGhostty.SurfaceView.GridSize(
            rows: max(1, Int((pane.height / cell.height).rounded(.down)) - 1),
            columns: max(1, Int((pane.width / cell.width).rounded(.down)) - 1)
        )
    }

    /// The grid to ask a resizing host for, within the host's limits, or nil
    /// when that is what the host has or was last asked for.
    static func hostGridRequest(
        pane: CGSize?, cell: CGSize?, hostRows: Int?, hostColumns: Int?,
        lastRequested: AlasGhostty.SurfaceView.GridSize?
    ) -> AlasGhostty.SurfaceView.GridSize? {
        guard let pane, let cell, let hostRows, let hostColumns else { return nil }
        let fitted = grid(fitting: pane, cell: cell)
        let limits = PeerConsoleHost.gridLimits
        let grid = AlasGhostty.SurfaceView.GridSize(
            rows: min(max(fitted.rows, limits.lowerBound), limits.upperBound),
            columns: min(max(fitted.columns, limits.lowerBound), limits.upperBound)
        )
        guard grid != .init(rows: hostRows, columns: hostColumns), grid != lastRequested else { return nil }
        return grid
    }
}

/// Turns bytes the viewer's surface wrote into `input` requests.
///
/// Nothing is forwarded unless this attachment holds the lease: view mode
/// sends no keys, paste, mouse, or terminal replies. While controlling,
/// terminal replies are filtered out, and every message carries the lease
/// generation so the host rejects input that outlives the grant.
///
/// The surface writes a paste to its PTY in small pieces, so keys are
/// batched: input that finds the batch window closed goes out at once and
/// opens it, and input inside the window joins the batch, which leaves when
/// it fills a chunk or the caller's timer calls `flushBatch`.
struct PeerConsoleInputRelay {
    /// Largest `input` message; bigger pastes are split in order.
    static let maxChunk = 64 * 1024

    private var filter = PeerConsoleInputFilter()
    private var sequence = 0
    private var batch = Data()
    /// The lease the batched keys were typed under.
    private var batchLease: PeerConsoleControl?
    /// While open, keys wait for `flushBatch` or a full chunk; the caller
    /// keeps a timer armed until it closes.
    private(set) var isBatchWindowOpen = false
    /// The host program's mouse format as of the latest accepted output,
    /// which decides whether mouse reports are forwarded.
    private var hostMouse = PeerConsoleMouseModeTracker()
    /// The same format as of the bytes the surface has been handed, which
    /// decides where the SGR override goes.
    private var surfaceMouse = PeerConsoleMouseModeTracker()

    /// Feeds in-order output as soon as it is accepted, even while the write
    /// gate holds it: mouse reports are forwarded only while the host program
    /// wants mouse events and itself uses SGR.
    mutating func observeHostOutput(_ data: Data, isSnapshot: Bool = false) {
        if isSnapshot {
            hostMouse.observeSnapshot(data)
        } else {
            _ = hostMouse.observe(data)
        }
        filter.forwardedMouseEvents = hostMouse.hostWantsSGRMouse ? hostMouse.hostEvents : .none
    }

    /// Output was lost before a resync: the host's mouse modes are unknown
    /// until the replacement snapshot, so mouse input is not forwarded.
    mutating func forgetHostModes() {
        hostMouse = PeerConsoleMouseModeTracker()
        filter.forwardedMouseEvents = .none
    }

    /// Returns output about to reach the surface with the surface kept in
    /// SGR mouse format after every host format change.
    mutating func prepareForSurface(_ data: Data) -> Data {
        let output = surfaceMouse.forcingSGR(data)
        filter.legacyMouseUTF8 = surfaceMouse.hostFormat == .utf8
        return output
    }
    /// The lease in effect when the filter's currently held bytes began.
    /// Bytes held under one lease never go out under another.
    private var pendingLease: PeerConsoleControl?

    /// An ambiguous ESC prefix is held until `flushAmbiguousPrefix` decides
    /// it was a key.
    var hasAmbiguousPrefix: Bool { filter.hasAmbiguousPrefix }

    /// Bytes always pass through the filter, even in view mode, so a reply
    /// that starts before control is granted is still recognized when it
    /// finishes after; only the holder's output is sent.
    mutating func relay(_ data: Data, attachmentId: String, control: PeerConsoleControl) -> [PeerConsoleRequest] {
        let heldUnder = filter.hasPending ? pendingLease : nil
        let keys = filter.filter(data)
        // A sequence begun under another lease (view mode, or before a
        // revoke and regrant) must not complete under this one. Dropping the
        // whole read is conservative: keys typed during a control change
        // may be lost, but none cross a lease.
        let crossesLease = heldUnder.map { !Self.sameLease($0, control) } ?? false
        if !filter.hasPending {
            pendingLease = nil
        } else if heldUnder == nil {
            pendingLease = control
        }
        guard control.owner == .you, !crossesLease else { return [] }
        return enqueue(keys, attachmentId: attachmentId, control: control)
    }

    /// Releases a held prefix as a key, but only under the lease it was held
    /// under: one from view mode, or one that crossed a revoke and regrant,
    /// is discarded.
    mutating func flushAmbiguousPrefix(attachmentId: String, control: PeerConsoleControl) -> [PeerConsoleRequest] {
        let keys = filter.flushAmbiguousPrefix()
        let lease = pendingLease
        // Keys re-filtered behind an Alt prefix can leave another prefix,
        // held under the same lease.
        pendingLease = filter.hasPending ? lease : nil
        guard control.owner == .you, let lease, Self.sameLease(lease, control) else { return [] }
        return enqueue(keys, attachmentId: attachmentId, control: control)
    }

    /// The batch window elapsed: sends the batch if it is still under the
    /// lease it was typed under, and closes the window once nothing was
    /// waiting, so the next key goes out at once.
    mutating func flushBatch(attachmentId: String, control: PeerConsoleControl) -> [PeerConsoleRequest] {
        let keys = batch
        let lease = batchLease
        batch = Data()
        batchLease = nil
        guard control.owner == .you, let lease, Self.sameLease(lease, control) else {
            isBatchWindowOpen = false
            return []
        }
        isBatchWindowOpen = !keys.isEmpty
        return requests(for: keys, attachmentId: attachmentId, control: control)
    }

    private mutating func enqueue(
        _ keys: Data,
        attachmentId: String,
        control: PeerConsoleControl
    ) -> [PeerConsoleRequest] {
        guard !keys.isEmpty else { return [] }
        guard isBatchWindowOpen else {
            isBatchWindowOpen = true
            return requests(for: keys, attachmentId: attachmentId, control: control)
        }
        // Keys typed under an earlier lease never go out under this one.
        if let batchLease, !Self.sameLease(batchLease, control) {
            batch = Data()
        }
        batch += keys
        batchLease = control
        guard batch.count >= Self.maxChunk else { return [] }
        let full = batch.count - batch.count % Self.maxChunk
        let out = batch.prefix(full)
        batch = Data(batch.dropFirst(full))
        return requests(for: Data(out), attachmentId: attachmentId, control: control)
    }

    private static func sameLease(_ a: PeerConsoleControl, _ b: PeerConsoleControl) -> Bool {
        a.owner == b.owner && a.generation == b.generation
    }

    private mutating func requests(
        for keys: Data,
        attachmentId: String,
        control: PeerConsoleControl
    ) -> [PeerConsoleRequest] {
        var requests: [PeerConsoleRequest] = []
        var offset = 0
        while offset < keys.count {
            let end = min(offset + Self.maxChunk, keys.count)
            sequence += 1
            requests.append(.input(
                attachmentId: attachmentId,
                generation: control.generation,
                sequence: sequence,
                data: keys.subdata(in: offset..<end)
            ))
            offset = end
        }
        return requests
    }
}

/// One remote console shown on this Mac: a local Ghostty surface fed through
/// a `PeerConsoleBridge`, plus the attachment's control state.
///
/// Views start passive with the surface read-only, so nothing the user does
/// is written anywhere and terminal replies from the surface are discarded.
/// Only while the host grants this attachment the lease does PTY input from
/// the surface pass `PeerConsoleInputFilter` and go out as `input`, stamped
/// with the lease generation. Ending the view never replays input.
@MainActor
@Observable
final class PeerConsoleViewer {
    enum Phase: Equatable {
        case connecting
        case live
        case ended(String)
    }

    typealias MakeSurface = @MainActor (
        _ executable: String, _ args: [String], _ onExit: @escaping () -> Void
    ) throws -> AlasGhostty.SurfaceView

    /// Clears the surface and its scrollback before a snapshot replaces it.
    nonisolated static let resetBeforeSnapshot = Data("\u{1B}c\u{1B}[3J".utf8)

    let serverId: String
    let consoleId: String
    let title: String
    let attachmentId = UUID().uuidString
    private(set) var phase = Phase.connecting
    /// The host's grid; the host owns it and the view only presents it.
    private(set) var rows: Int?
    private(set) var columns: Int?
    private(set) var control = PeerConsoleControl(owner: .host, generation: 0, change: .current)
    /// The local surface's cell size in points, refreshed whenever its grid
    /// changes (window placement, font zoom) so the view re-fits the grid.
    private var displayedMetrics: AlasGhostty.SurfaceView.GridMetrics?
    /// Shrinks the local font so the host grid fits the pane.
    private(set) var fitsToPane = false
    private var pane: CGSize?
    private var unfittedMetrics: AlasGhostty.SurfaceView.GridMetrics?
    @ObservationIgnored private var baseFontSize: Float = 13

    @ObservationIgnored private(set) var surface: AlasGhostty.SurfaceView?
    @ObservationIgnored private var bridge: PeerConsoleBridge?
    @ObservationIgnored private let send: @MainActor (PeerConsoleRequest) -> Void
    @ObservationIgnored private var order = PeerConsoleStreamOrder()
    @ObservationIgnored private var relay = PeerConsoleInputRelay()
    /// Only the newest Escape timer may release a held ESC.
    @ObservationIgnored private var escapeTimerToken = 0
    @ObservationIgnored private var batchTimerArmed = false
    @ObservationIgnored private var writeGate = PeerConsoleWriteGate()
    @ObservationIgnored private var fallbackToken = 0
    /// Takes control once the first snapshot arrives: set for a console this
    /// Mac just opened.
    @ObservationIgnored private var takesControlWhenLive: Bool
    /// The host resizes its console to this Mac's pane while it holds control.
    @ObservationIgnored private let supportsResize: Bool
    @ObservationIgnored private let supportsResizeToViewport: Bool
    @ObservationIgnored private var requestedGrid: AlasGhostty.SurfaceView.GridSize?
    /// How long held bytes wait for the surface to reach the host grid.
    static let gridFallback: Duration = .seconds(2)

    var isControlling: Bool { phase == .live && control.owner == .you }

    init(
        serverId: String,
        consoleId: String,
        title: String,
        scrollbackRows: Int,
        send: @escaping @MainActor (PeerConsoleRequest) -> Void,
        makeSurface: MakeSurface,
        takesControlWhenLive: Bool = false,
        supportsResize: Bool = false,
        supportsResizeToViewport: Bool = false
    ) {
        self.serverId = serverId
        self.consoleId = consoleId
        self.title = title
        self.send = send
        self.takesControlWhenLive = takesControlWhenLive
        self.supportsResize = supportsResize
        self.supportsResizeToViewport = supportsResizeToViewport
        do {
            let bridge = try PeerConsoleBridge { [weak self] data in
                Task { @MainActor in self?.surfaceWrote(data) }
            }
            self.bridge = bridge
            surface = try makeSurface(bridge.command.executable, bridge.command.args) { [weak self] in
                Task { @MainActor in self?.end("The local terminal closed.", notifyHost: true) }
            }
        } catch {
            bridge?.close()
            bridge = nil
        }
        guard bridge != nil, let surface else {
            phase = .ended("Could not open a local terminal.")
            return
        }
        surface.setReadOnly(true)
        surface.onGridSizeChange = { [weak self] _, _ in self?.gridChanged() }
        // A manual zoom wins over Fit.
        surface.onUserFontZoom = { [weak self] in
            self?.fitsToPane = false
            self?.gridChanged()
        }
        send(.attach(consoleId: consoleId, attachmentId: attachmentId, scrollbackRows: scrollbackRows))
    }

    func receive(_ event: PeerConsoleEvent) {
        guard !isEnded else { return }
        switch event {
        case .attached(_, let rows, let columns, let control):
            self.rows = rows
            self.columns = columns
            apply(control)
            refit()
            gridChanged()
        case .snapshot(_, let sequence, _, let data):
            order.snapshot(sequence: sequence)
            let snapshot = Self.resetBeforeSnapshot + data
            relay.observeHostOutput(snapshot, isSnapshot: true)
            deliver(writeGate.snapshot(snapshot))
            phase = .live
            if takesControlWhenLive {
                takesControlWhenLive = false
                takeControl()
            }
        case .output(_, let sequence, let data):
            switch order.output(sequence: sequence) {
            case .write:
                relay.observeHostOutput(data)
                deliver(writeGate.output(data))
            case .drop: break
            case .resync: requestSnapshot()
            }
        case .control(_, let control):
            apply(control)
            requestHostGrid()
        case .geometry(_, let rows, let columns):
            self.rows = rows
            self.columns = columns
            refit()
            gridChanged()
        case .detached(_, let reason):
            end(Self.message(for: reason), notifyHost: false)
        case .inputAck, .list, .opened, .openFailed, .openNeedsRepoHookApproval:
            break
        }
    }

    func takeControl() {
        guard phase == .live else { return }
        send(.takeControl(attachmentId: attachmentId))
    }

    func releaseControl() {
        guard isControlling else { return }
        send(.releaseControl(attachmentId: attachmentId))
    }

    var canResizeToPane: Bool { viewportResizeTarget != nil }

    private var viewportResizeTarget: AlasGhostty.SurfaceView.GridSize? {
        guard supportsResizeToViewport, isControlling,
              let pane, let grid = unfittedMetrics?.grid(fitting: pane),
              PeerConsoleHost.gridLimits.contains(grid.rows), PeerConsoleHost.gridLimits.contains(grid.columns),
              grid.rows != rows || grid.columns != columns
        else { return nil }
        return grid
    }

    func resizeToPane() {
        guard let grid = viewportResizeTarget else { return }
        setFitsToPane(false)
        send(.resizeToViewport(attachmentId: attachmentId, generation: control.generation, rows: grid.rows, columns: grid.columns))
    }

    /// The peer went offline or revoked this Mac; the host already dropped
    /// the attachment with the connection.
    func connectionLost() {
        end("The connection to this Mac was lost.", notifyHost: false)
    }

    /// Closing the view detaches only this attachment; the console keeps running.
    func close() {
        end("Closed.", notifyHost: true)
        bridge?.close()
    }

    var isEnded: Bool {
        if case .ended = phase { true } else { false }
    }

    private func deliver(_ result: PeerConsoleWriteGate.Result) {
        switch result {
        case .write(let data): writeToSurface(data)
        case .hold(let armFallback):
            guard armFallback else { return }
            // For a surface that never reports a fitting grid (hidden view),
            // show the bytes rather than nothing.
            fallbackToken += 1
            let token = fallbackToken
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.gridFallback)
                guard let self, token == fallbackToken, let data = writeGate.fallback() else { return }
                writeToSurface(data)
            }
        case .resync:
            requestSnapshot()
        }
    }

    /// The host grid in points at the local font, once the surface has metrics.
    var gridExtent: CGSize? {
        guard let rows, let columns else { return nil }
        return displayedMetrics?.extent(for: .init(rows: rows, columns: columns))
    }

    /// The pane showing the console changed size.
    func layout(pane: CGSize) {
        guard pane != self.pane else { return }
        self.pane = pane
        refit()
        gridChanged()
    }

    /// The configured terminal font size, which Fit scales down from.
    func setBaseFontSize(_ size: Float) {
        guard size != baseFontSize else { return }
        baseFontSize = size
        refit()
        gridChanged()
    }

    func setFitsToPane(_ fits: Bool) {
        guard fits != fitsToPane else { return }
        fitsToPane = fits
        if fits { refit() } else { surface?.setFontSize(baseFontSize) }
        gridChanged()
    }

    /// Ghostty applies font changes synchronously, so the base size's cell
    /// can be read back before the fitted size replaces it. The base is set
    /// explicitly: the surface keeps the font configured when it was created.
    private func refit() {
        guard fitsToPane, let surface, let rows, let columns, let pane else { return }
        surface.setFontSize(baseFontSize)
        guard let metrics = surface.gridMetrics else { return }
        if metrics != unfittedMetrics { unfittedMetrics = metrics }
        surface.setFontSize(PeerConsoleLayout.fitFontSize(
            base: baseFontSize, baseCell: metrics.cellSize, rows: rows, columns: columns, pane: pane
        ))
    }

    private func gridChanged() {
        defer { requestHostGrid() }
        if let metrics = surface?.gridMetrics {
            if !fitsToPane, metrics != unfittedMetrics { unfittedMetrics = metrics }
            if metrics != displayedMetrics { displayedMetrics = metrics }
        }
        // Pan the pane, not the scrollback, along an axis the grid overflows.
        if let surface, let extent = gridExtent, let pane {
            surface.enclosingScrollAxes = (extent.width > pane.width, extent.height > pane.height)
        }
        guard let rows, let columns, let grid = surface?.gridSize else { return }
        let fits = grid.rows >= rows && grid.columns >= columns
        if let data = writeGate.gridChanged(surfaceFits: fits) { writeToSurface(data) }
    }

    /// Asks a host that resizes for the grid that fills this pane, only
    /// while controlling and not under Fit, which shows the host's grid
    /// as it is and so must never feed back into it.
    // ponytail: one request per pane change while dragging; debounce if hosts see bursts.
    private func requestHostGrid() {
        guard supportsResize, isControlling, !fitsToPane,
              let grid = PeerConsoleLayout.hostGridRequest(
                  pane: pane, cell: displayedMetrics?.cellSize, hostRows: rows, hostColumns: columns, lastRequested: requestedGrid
              )
        else { return }
        requestedGrid = grid
        send(.resize(attachmentId: attachmentId, rows: grid.rows, columns: grid.columns))
    }

    /// A surface that stopped draining has lost bytes, so the stream cannot
    /// continue: drop output until a fresh snapshot replaces the screen.
    private func writeToSurface(_ data: Data) {
        guard let bridge else { return }
        // The surface always reports the mouse in SGR, whatever the host
        // selected, so input never needs mode-dependent decoding.
        guard !bridge.write(relay.prepareForSurface(data)) else { return }
        requestSnapshot()
    }

    /// Output was lost, so the screen and the host's mouse modes are both
    /// unknown: drop output and stop forwarding mouse input until a
    /// replacement snapshot rebuilds them.
    private func requestSnapshot() {
        order = PeerConsoleStreamOrder()
        relay.forgetHostModes()
        send(.resync(attachmentId: attachmentId))
    }

    private func apply(_ control: PeerConsoleControl) {
        self.control = control
        surface?.setReadOnly(control.owner != .you)
        // Someone else may resize while this Mac doesn't hold control.
        if control.owner != .you { requestedGrid = nil }
    }

    /// How long a lone ESC may wait for the rest of a sequence before it is
    /// sent as the Escape key.
    static let escapeTimeout: Duration = .milliseconds(30)

    /// How long input after a send gathers before it goes out together.
    static let batchWindow: Duration = .milliseconds(8)

    private var inputOwner: PeerConsoleControl {
        phase == .live ? control : PeerConsoleControl(owner: .host, generation: 0, change: .current)
    }

    private func surfaceWrote(_ data: Data) {
        relay.relay(data, attachmentId: attachmentId, control: inputOwner).forEach(send)
        scheduleBatchFlush()
        scheduleAmbiguousPrefixFlush()
    }

    private func scheduleBatchFlush() {
        guard relay.isBatchWindowOpen, !batchTimerArmed else { return }
        batchTimerArmed = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.batchWindow)
            guard let self else { return }
            batchTimerArmed = false
            relay.flushBatch(attachmentId: attachmentId, control: inputOwner).forEach(send)
            scheduleBatchFlush()
        }
    }

    private func scheduleAmbiguousPrefixFlush() {
        guard relay.hasAmbiguousPrefix else { return }
        escapeTimerToken += 1
        let token = escapeTimerToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.escapeTimeout)
            guard let self, token == escapeTimerToken else { return }
            relay.flushAmbiguousPrefix(attachmentId: attachmentId, control: inputOwner).forEach(send)
            scheduleBatchFlush()
            // Keys typed after an Alt prefix may hold another prefix.
            scheduleAmbiguousPrefixFlush()
        }
    }

    private func end(_ message: String, notifyHost: Bool) {
        guard !isEnded else { return }
        // An attach was only sent if the local surface came up.
        if notifyHost, surface != nil {
            send(.detach(attachmentId: attachmentId))
        }
        phase = .ended(message)
        apply(PeerConsoleControl(owner: .host, generation: control.generation, change: .revoked))
    }

    static func message(for reason: PeerConsoleDetachReason) -> String {
        switch reason {
        case .detached: "Detached."
        case .unavailable: "This console is no longer available."
        case .targetExited: "The console's process exited."
        case .restartRequired:
            "This console runs on an older terminal daemon. Restart the console on the host Mac to share it."
        case .unauthorized: "This Mac does not share consoles with you."
        case .limitReached: "Too many consoles are open from this Mac. Close one and try again."
        case .protocolError: "The console stream failed."
        case .localOverflow: "The console produced more output than could be relayed."
        case .terminated: "The console was closed."
        case .unknown: "The console ended."
        }
    }
}
