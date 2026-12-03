import Darwin
import Foundation
import Testing
@testable import Alas

@Suite struct PeerConsoleInputFilterTests {
    private static let esc = "\u{1B}"

    @Test(arguments: [
        "ls -la\r",
        "\(esc)[A\(esc)OB",                                   // cursor keys, normal and application mode
        "\(esc)x",                                            // Alt+x
        "\(esc)[1;5C",                                        // Ctrl+Right
        "\(esc)[3~\(esc)[15;2~",                              // Delete, Shift+F5
        "\(esc)[97;5u",                                       // kitty-protocol Ctrl+a
        "\(esc)[200~pasted\ntext\(esc)[201~",                 // bracketed paste
        "\u{03}\u{7F}\t",                                     // Ctrl-C, backspace, tab
    ])
    func userInputPassesThrough(input: String) {
        var filter = PeerConsoleInputFilter()
        #expect(filter.filter(Data(input.utf8)) == Data(input.utf8))
    }

    @Test(arguments: [
        "\(esc)[?62;22c",                                     // DA1 reply
        "\(esc)[>1;10;0c",                                    // DA2 reply
        "\(esc)[24;80R",                                      // cursor position report
        "\(esc)[0n",                                          // status report
        "\(esc)[?2004;1$y",                                   // DECRPM
        "\(esc)[?1u",                                         // kitty keyboard status
        "\(esc)]11;rgb:0000/0000/0000\u{07}",                 // OSC color reply, BEL
        "\(esc)]10;rgb:ffff/ffff/ffff\(esc)\\",               // OSC color reply, ST
        "\(esc)P1+r544e=787465726d\(esc)\\",                  // XTGETTCAP reply
        "\(esc)[I\(esc)[O",                                   // focus in/out
        "\(esc)[8;40;120t",                                   // window size report
        "\(esc)[<0;10;5M",                                    // SGR mouse the host did not ask for
        "\(esc)[M !!",                                        // legacy X10 mouse
        "\(esc)[32;10;5M",                                     // legacy rxvt/1015 mouse
    ])
    func terminalRepliesAreDropped(reply: String) {
        var filter = PeerConsoleInputFilter()
        #expect(filter.filter(Data(reply.utf8)).isEmpty)
    }

    @Test func sgrMouseReportsGoThroughOnlyWhileTheHostUsesSGR() {
        var filter = PeerConsoleInputFilter()
        let press = Data("\(Self.esc)[<0;10;5M\(Self.esc)[<0;10;5m\(Self.esc)[<64;10;5M".utf8)
        #expect(filter.filter(press).isEmpty)
        filter.forwardedMouseEvents = .any
        #expect(filter.filter(press) == press)
        // A report split across reads goes out whole and only once.
        #expect(filter.filter(Data("\(Self.esc)[<0;1".utf8)).isEmpty)
        #expect(filter.filter(Data("0;5M".utf8)) == Data("\(Self.esc)[<0;10;5M".utf8))
        // Legacy formats are never forwarded.
        #expect(filter.filter(Data("\(Self.esc)[M !!k".utf8)) == Data("k".utf8))
    }

    @Test(arguments: [
        // (button code, release, events, forwarded)
        (0, false, .x10, true), (0, true, .x10, false), (64, false, .x10, true),
        (0, true, .normal, true), (64, false, .normal, true), (32, false, .normal, false),
        (32, false, .button, true), (35, false, .button, false), (96, false, .button, true),
        (163, false, .button, true),
        (35, false, .any, true), (0, false, .none, false),
    ] as [(Int, Bool, PeerConsoleMouseModeTracker.Events, Bool)])
    func sgrMouseReportsMatchTheHostsTrackingMode(
        button: Int, release: Bool, events: PeerConsoleMouseModeTracker.Events, forwarded: Bool
    ) {
        let parameters = Array("\(button);10;5".utf8)
        #expect(PeerConsoleInputFilter.sgrMouseReport(parameters, release: release, isWanted: events) == forwarded)
    }

    @Test func aSplitLegacyReportKeepsTheEncodingItStartedIn() {
        var filter = PeerConsoleInputFilter()
        filter.legacyMouseUTF8 = true
        #expect(filter.filter(Data([0x1B, 0x5B, 0x4D, 0x20, 0xC2])).isEmpty)
        // The surface is told to leave 1005 before the rest arrives.
        filter.legacyMouseUTF8 = false
        #expect(filter.filter(Data([0xA0, 0x21]) + Data("k".utf8)) == Data("k".utf8))
        // Only that report keeps the old encoding: a raw report after it in
        // the same read is sized as X10.
        filter.legacyMouseUTF8 = true
        #expect(filter.filter(Data([0x1B, 0x5B, 0x4D, 0x20, 0xC2])).isEmpty)
        filter.legacyMouseUTF8 = false
        let rest = Data([0xA0, 0x21, 0x1B, 0x5B, 0x4D, 0x20, 0xC5, 0x21]) + Data("k".utf8)
        #expect(filter.filter(rest) == Data("k".utf8))
    }

    @Test func repliesSplitAcrossReadsAreDroppedAndKeysAroundThemKept() {
        var filter = PeerConsoleInputFilter()
        let first = filter.filter(Data("a\(Self.esc)]11;rgb:00".utf8))
        let second = filter.filter(Data("00/0000/0000\u{07}b\(Self.esc)[?6".utf8))
        let third = filter.filter(Data("2c\(Self.esc)".utf8))
        #expect(first + second + third == Data("ab".utf8))
        // A reply split right after its ESC is still dropped whole.
        #expect(filter.filter(Data("[?62c".utf8)).isEmpty)
        // A lone ESC nothing followed is the Escape key.
        #expect(filter.filter(Data("\(Self.esc)".utf8)).isEmpty)
        #expect(filter.flushAmbiguousPrefix() == Data("\(Self.esc)".utf8))
        #expect(filter.flushAmbiguousPrefix().isEmpty)
    }

    @Test(arguments: ["]", "P", "[", "O", "_"])
    func altKeysThatLookLikeSequenceIntroducersAreReleasedOnTimeout(key: String) {
        var filter = PeerConsoleInputFilter()
        let alt = Data("\(Self.esc)\(key)".utf8)
        #expect(filter.filter(alt).isEmpty)
        #expect(filter.flushAmbiguousPrefix() == alt)
        #expect(filter.filter(Data("x".utf8)) == Data("x".utf8))
    }

    @Test func keysTypedRightAfterAnAltStringIntroducerAreReleasedTogether() {
        var filter = PeerConsoleInputFilter()
        #expect(filter.filter(Data("\(Self.esc)]".utf8)).isEmpty)
        #expect(filter.filter(Data("ab".utf8)).isEmpty)
        #expect(filter.flushAmbiguousPrefix() == Data("\(Self.esc)]ab".utf8))
        // A terminated string in the same window is still a reply.
        #expect(filter.filter(Data("\(Self.esc)]11;rgb:0/0/0\u{07}c".utf8)) == Data("c".utf8))
    }

    @Test func oversizedReplyStringsAreDiscardedUntilTheirTerminator() {
        var filter = PeerConsoleInputFilter()
        // A huge OSC 52 clipboard reply, split across reads, with an ST
        // whose ESC ends one read and whose backslash starts the next.
        let body = Data(repeating: UInt8(ascii: "A"), count: 200 * 1024)
        var kept = filter.filter(Data("k\(Self.esc)]52;c;".utf8) + body.prefix(100 * 1024))
        kept += filter.filter(body.suffix(100 * 1024) + Data("\(Self.esc)".utf8))
        #expect(filter.flushAmbiguousPrefix().isEmpty)
        kept += filter.filter(Data("\\x".utf8))
        #expect(kept == Data("kx".utf8))
    }
}

@Suite struct PeerConsoleMouseModeTrackerTests {
    @Test func aSnapshotWithSeveralModesOfAGroupSetLeavesThemUnknownUntilLiveOutputSettlesThem() {
        var tracker = PeerConsoleMouseModeTracker()
        // Ghostty serializes set modes in fixed order, so this could have
        // been 1006 then 1005 (UTF-8 active) as easily as the reverse.
        tracker.observeSnapshot(Data("\u{1B}c\u{1B}[?1000h\u{1B}[?1005h\u{1B}[?1006h".utf8))
        #expect(!tracker.hostWantsSGRMouse)
        let live = tracker.observe(Data("\u{1B}[?1006h".utf8))
        #expect(live && tracker.hostWantsSGRMouse)
        // RIS clears every mode, which is a known state again.
        tracker.observeSnapshot(Data("\u{1B}c\u{1B}[?1005h\u{1B}[?1006h".utf8))
        _ = tracker.observe(Data("\u{1B}c".utf8))
        #expect(tracker.formatKnown && tracker.hostFormat == .x10)
        // The same holds for event modes: 1003 then 1000 replays as 1000, 1003.
        tracker.observeSnapshot(Data("\u{1B}c\u{1B}[?1000h\u{1B}[?1003h\u{1B}[?1006h".utf8))
        #expect(!tracker.hostWantsSGRMouse)
        let liveEvents = tracker.observe(Data("\u{1B}[?1000h".utf8))
        #expect(liveEvents && tracker.hostWantsSGRMouse)
        // A snapshot with a single format set is unambiguous.
        tracker.observeSnapshot(Data("\u{1B}c\u{1B}[?1000h\u{1B}[?1006h".utf8))
        #expect(tracker.hostWantsSGRMouse)
    }

    @Test func sgrIsForcedRightAfterEachFormatChangeInsideAChunk() {
        var tracker = PeerConsoleMouseModeTracker()
        let sgr = "\u{1B}[?1006h"
        let output = tracker.forcingSGR(Data("a\u{1B}[?1005hbig tail\u{1B}cb\u{1B}[?25lc".utf8))
        #expect(output == Data("a\u{1B}[?1005h\(sgr)big tail\u{1B}c\(sgr)b\u{1B}[?25lc".utf8))
        #expect(tracker.hostFormat == .x10)
        let unchanged = Data("plain\u{1B}[?2004h".utf8)
        let passedThrough = tracker.forcingSGR(unchanged)
        #expect(passedThrough == unchanged)
    }

    @Test func followsTheHostsMouseFormatAcrossSplitsAndResets() {
        var tracker = PeerConsoleMouseModeTracker()
        func observe(_ output: String) -> Bool { tracker.observe(Data(output.utf8)) }
        #expect(tracker.hostFormat == .x10)
        #expect(!observe("\u{1B}[?1000;10"))
        #expect(observe("06h text"))
        #expect(tracker.hostFormat == .sgr)
        // Unrelated or malformed modes are not format changes.
        #expect(!observe("\u{1B}[?2004h\u{1B}[?10060l\u{1B}[1006l"))
        #expect(tracker.hostFormat == .sgr)
        #expect(observe("\u{1B}[?1015h"))
        #expect(tracker.hostFormat == .urxvt)
        // As in Ghostty, resetting any format mode falls back to X10.
        #expect(observe("\u{1B}[?1006l"))
        #expect(tracker.hostFormat == .x10)
        #expect(observe("\u{1B}c"))
        #expect(tracker.hostFormat == .x10)
        // Up to Ghostty's 24 parameters apply; one more drops the sequence.
        let fullest = String(repeating: "1000;", count: 23) + "1006h"
        #expect(observe("\u{1B}[?\(fullest)"))
        #expect(tracker.hostFormat == .sgr)
        let tooMany = String(repeating: "1;", count: 24) + "1005h"
        #expect(!observe("\u{1B}[?\(tooMany)"))
        #expect(tracker.hostFormat == .sgr)
        // Every recognized parameter counts, however many come first.
        #expect(observe("\u{1B}[?" + String(repeating: "1005;", count: 9) + "1006l"))
        #expect(tracker.hostFormat == .x10)
        // Save and restore around a temporary change.
        #expect(observe("\u{1B}[?1006h\u{1B}[?1006s\u{1B}[?1006l"))
        #expect(tracker.hostFormat == .x10)
        #expect(observe("\u{1B}[?1006r"))
        #expect(tracker.hostFormat == .sgr)
        #expect(observe("\u{1B}[?1005s\u{1B}[?1005h"))
        #expect(tracker.hostFormat == .utf8)
        #expect(observe("\u{1B}[?1005r"))
        #expect(tracker.hostFormat == .x10)
        // Parameters are numbers: zero padding names the same mode, and
        // values past any mode number never match one.
        #expect(observe("\u{1B}[?01006h"))
        #expect(tracker.hostFormat == .sgr)
        #expect(observe("\u{1B}[?0001006l"))
        #expect(tracker.hostFormat == .x10)
        #expect(!observe("\u{1B}[?99991006h\u{1B}[?1006000000h"))
        #expect(tracker.hostFormat == .x10)
        // Colon sub-parameters make Ghostty ignore a mode sequence.
        #expect(!observe("\u{1B}[?1005:0h"))
        #expect(tracker.hostFormat == .x10)
        // Embedded C0 controls and DEL do not end a sequence; CAN does.
        #expect(observe("\u{1B}[?1005\u{07}h"))
        #expect(tracker.hostFormat == .utf8)
        #expect(observe("\u{1B}[?10\u{7F}06h"))
        #expect(tracker.hostFormat == .sgr)
        #expect(!observe("\u{1B}[?1005\u{18}h"))
        #expect(tracker.hostFormat == .sgr)
        // Event modes follow the same rules in their own group.
        #expect(observe("\u{1B}[?1002h"))
        #expect(tracker.hostEvents == .button)
        #expect(observe("\u{1B}[?1000l"))
        #expect(tracker.hostEvents == .none)
        // A mode saved while another format was selected is still saved set.
        #expect(observe("\u{1B}[?1006h\u{1B}[?1015h\u{1B}[?1006s\u{1B}[?1006l"))
        #expect(tracker.hostFormat == .x10)
        #expect(observe("\u{1B}[?1006r"))
        #expect(tracker.hostFormat == .sgr)
    }
}

@Suite struct PeerConsoleStreamOrderTests {
    @Test func gapRequestsOneResyncAndOutputWaitsForTheNextSnapshot() {
        var order = PeerConsoleStreamOrder()
        #expect(order.output(sequence: 0) == .drop)
        order.snapshot(sequence: 4)
        #expect(order.output(sequence: 5) == .write)
        #expect(order.output(sequence: 7) == .resync)
        #expect(order.output(sequence: 8) == .drop)
        order.snapshot(sequence: 9)
        #expect(order.output(sequence: 10) == .write)
    }
}

@Suite struct PeerConsoleWriteGateTests {
    @Test func bytesWaitUntilTheSurfaceCoversTheHostGrid() {
        var gate = PeerConsoleWriteGate()
        // Nothing is held before the first snapshot, so no fallback is armed.
        #expect(gate.fallback() == nil)
        #expect(gate.output(Data("stale".utf8)) == .hold(armFallback: true))
        // A snapshot supersedes held output and starts a new hold.
        #expect(gate.snapshot(Data("S".utf8)) == .hold(armFallback: true))
        #expect(gate.output(Data("o".utf8)) == .hold(armFallback: false))
        #expect(gate.gridChanged(surfaceFits: false) == nil)
        #expect(gate.gridChanged(surfaceFits: true) == Data("So".utf8))
        #expect(gate.fallback() == nil)
        #expect(gate.output(Data("live".utf8)) == .write(Data("live".utf8)))
        _ = gate.gridChanged(surfaceFits: false)
        #expect(gate.output(Data(count: PeerConsoleWriteGate.maxHeldBytes + 1)) == .resync)
        #expect(gate.gridChanged(surfaceFits: true) == nil)
    }

    @Test func theLargestCaptureWithItsResetPrefixIsHeldNotResynced() {
        var gate = PeerConsoleWriteGate()
        let snapshot = PeerConsoleViewer.resetBeforeSnapshot + Data(count: ZmxIPC.maxPayloadLength)
        #expect(gate.snapshot(snapshot) == .hold(armFallback: true))
    }

    @Test func fallbackReleasesHeldBytesForASurfaceThatNeverFits() {
        var gate = PeerConsoleWriteGate()
        #expect(gate.snapshot(Data("late".utf8)) == .hold(armFallback: true))
        #expect(gate.fallback() == Data("late".utf8))
        #expect(gate.output(Data("next".utf8)) == .write(Data("next".utf8)))
    }
}

@Suite struct PeerConsoleLayoutTests {
    /// An 80×24 grid of 8×16 cells at 13pt needs 648×400 points.
    @Test(arguments: [
        (CGSize(width: 1000, height: 1000), Float(13)),   // never grows past the configured size
        (CGSize(width: 486, height: 1000), Float(9.5)),   // narrower axis wins, snapped down to a half point
        (CGSize(width: 1000, height: 200), Float(6.5)),
        (CGSize(width: 100, height: 100), Float(6)),      // floor; the grid scrolls instead
    ])
    func fitFontSizeFitsTheGridInThePane(pane: CGSize, expected: Float) {
        let size = PeerConsoleLayout.fitFontSize(
            base: 13, baseCell: CGSize(width: 8, height: 16), rows: 24, columns: 80, pane: pane
        )
        #expect(size == expected)
    }

    @Test func theFittedGridIsTheInverseOfTheExtent() {
        let grid = PeerConsoleLayout.grid(fitting: CGSize(width: 648, height: 400), cell: CGSize(width: 8, height: 16))
        #expect(grid == .init(rows: 24, columns: 80))
    }

    @Test(arguments: [CGSize(width: 648, height: 400), CGSize(width: 655, height: 415), CGSize(width: 10, height: 10)])
    func theFittedGridFitsThePane(pane: CGSize) {
        let cell = CGSize(width: 8, height: 16)
        let grid = PeerConsoleLayout.grid(fitting: pane, cell: cell)
        let extent = PeerConsoleLayout.extent(rows: grid.rows, columns: grid.columns, cell: cell)
        #expect(grid.rows >= 1 && grid.columns >= 1)
        #expect(pane.width < 16 || extent.width <= pane.width)
        #expect(pane.height < 32 || extent.height <= pane.height)
    }

    typealias Grid = AlasGhostty.SurfaceView.GridSize

    /// A 648×400 pane of 8×16 cells fits 80×24.
    @Test(arguments: [
        (CGSize(width: 648, height: 400), Grid(rows: 24, columns: 80), nil, nil), // the host already has it
        (CGSize(width: 648, height: 400), Grid(rows: 30, columns: 100), Grid(rows: 24, columns: 80), nil), // already asked
        (CGSize(width: 648, height: 400), Grid(rows: 30, columns: 100), nil, Grid(rows: 24, columns: 80)),
        (CGSize(width: 10, height: 10), Grid(rows: 24, columns: 80), nil, Grid(rows: 2, columns: 2)), // the host's minimum
    ] as [(CGSize, Grid, Grid?, Grid?)])
    func theHostIsAskedOnlyForAGridThatChangesSomething(pane: CGSize, host: Grid, lastRequested: Grid?, expected: Grid?) {
        let request = PeerConsoleLayout.hostGridRequest(
            pane: pane, cell: CGSize(width: 8, height: 16),
            hostRows: host.rows, hostColumns: host.columns, lastRequested: lastRequested
        )
        #expect(request == expected)
    }

    @MainActor
    @Test func explicitResizeSendsTheViewportAndLeaseOnlyWhenClicked() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-peer-console-\(UUID().uuidString).config")
        try "font-size = 13".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let app = try AlasGhostty.App(configPath: url.path)
        let surface = AlasGhostty.SurfaceView(app: app, configuration: .init(command: "/bin/cat"))
        var sent: [PeerConsoleRequest] = []
        let viewer = PeerConsoleViewer(
            serverId: "host", consoleId: "c", title: "Console", scrollbackRows: 0,
            send: { sent.append($0) }, makeSurface: { _, _, _ in surface }, supportsResizeToViewport: true
        )
        defer { viewer.close() }
        let id = viewer.attachmentId
        viewer.receive(.attached(
            attachmentId: id, rows: 36, columns: 120, control: .init(owner: .host, generation: 0, change: .current)
        ))
        viewer.receive(.snapshot(attachmentId: id, sequence: 0, reason: .initial, data: Data()))
        let metrics = try #require(surface.gridMetrics)
        viewer.layout(pane: metrics.extent(for: Grid(rows: 30, columns: 88)))
        #expect(!viewer.canResizeToPane)
        viewer.receive(.control(attachmentId: id, control: .init(owner: .you, generation: 3, change: .granted)))
        viewer.setFitsToPane(true)
        #expect(viewer.canResizeToPane)
        #expect(sent == [.attach(consoleId: "c", attachmentId: id, scrollbackRows: 0)])

        viewer.resizeToPane()
        #expect(sent.last == .resizeToViewport(attachmentId: id, generation: 3, rows: 30, columns: 88))
        viewer.receive(.geometry(attachmentId: id, rows: 30, columns: 88))
        #expect(!viewer.canResizeToPane)
    }
}

@Suite struct PeerConsoleInputRelayTests {
    private func control(_ owner: PeerConsoleControl.Owner, _ generation: Int) -> PeerConsoleControl {
        PeerConsoleControl(owner: owner, generation: generation, change: .current)
    }

    @Test func onlyTheLeaseHolderRelaysFilteredGenerationStampedInput() {
        var relay = PeerConsoleInputRelay()
        let reply = Data("\u{1B}[?62c".utf8)
        for owner in [PeerConsoleControl.Owner.host, .anotherPeer] {
            #expect(relay.relay(Data("x".utf8), attachmentId: "a", control: control(owner, 1)).isEmpty)
        }
        #expect(relay.relay(Data("ls".utf8) + reply, attachmentId: "a", control: control(.you, 3)) == [
            .input(attachmentId: "a", generation: 3, sequence: 1, data: Data("ls".utf8)),
        ])
        #expect(relay.flushBatch(attachmentId: "a", control: control(.you, 3)).isEmpty)
        #expect(relay.relay(reply, attachmentId: "a", control: control(.you, 3)).isEmpty)
        // A reply that starts in view mode and ends after control is
        // granted is still dropped whole.
        #expect(relay.relay(Data("\u{1B}[".utf8), attachmentId: "a", control: control(.host, 4)).isEmpty)
        #expect(relay.relay(Data("?62c".utf8), attachmentId: "a", control: control(.you, 5)).isEmpty)
        // A reply that starts in view mode and keeps streaming after a grant
        // keeps its view-mode lease, so the timeout cannot release it.
        #expect(relay.relay(Data("\u{1B}]11;rgb".utf8), attachmentId: "a", control: control(.host, 4)).isEmpty)
        #expect(relay.relay(Data(":00/".utf8), attachmentId: "a", control: control(.you, 5)).isEmpty)
        #expect(relay.flushAmbiguousPrefix(attachmentId: "a", control: control(.you, 5)).isEmpty)
        // A key split across reads does not complete under a newer lease.
        #expect(relay.relay(Data("\u{1B}[1;".utf8), attachmentId: "a", control: control(.you, 5)).isEmpty)
        #expect(relay.relay(Data("5C".utf8), attachmentId: "a", control: control(.you, 6)).isEmpty)
        // A held ESC is released only under the lease it was held under.
        let esc = Data("\u{1B}".utf8)
        #expect(relay.relay(esc, attachmentId: "a", control: control(.host, 4)).isEmpty)
        #expect(relay.flushAmbiguousPrefix(attachmentId: "a", control: control(.you, 5)).isEmpty)
        #expect(relay.relay(esc, attachmentId: "a", control: control(.you, 5)).isEmpty)
        #expect(relay.flushAmbiguousPrefix(attachmentId: "a", control: control(.you, 7)).isEmpty)
        #expect(relay.relay(esc, attachmentId: "a", control: control(.you, 3)).isEmpty)
        #expect(relay.flushAmbiguousPrefix(attachmentId: "a", control: control(.you, 3)) == [
            .input(attachmentId: "a", generation: 3, sequence: 2, data: esc),
        ])
    }

    @Test func aPasteInSmallReadsGoesOutInChunksAndALoneKeyAtOnce() {
        var relay = PeerConsoleInputRelay()
        let lease = control(.you, 1)
        let paste = Data((0..<96 * 1024).map { UInt8(ascii: "a") + UInt8($0 % 26) })
        var sent: [PeerConsoleRequest] = []
        // The surface writes a paste in pieces of about 68 bytes.
        for offset in stride(from: 0, to: paste.count, by: 68) {
            sent += relay.relay(paste[offset..<min(offset + 68, paste.count)], attachmentId: "a", control: lease)
        }
        sent += relay.flushBatch(attachmentId: "a", control: lease)
        #expect(sent.count == 3)
        #expect(sent.compactMap(\.inputData).allSatisfy { $0.count <= PeerConsoleInputRelay.maxChunk })
        #expect(sent.compactMap(\.inputData).reduce(Data(), +) == paste)
        // A window that gathered nothing closes, so the next key is not delayed.
        #expect(relay.flushBatch(attachmentId: "a", control: lease).isEmpty)
        #expect(relay.relay(Data("k".utf8), attachmentId: "a", control: lease).compactMap(\.inputData) == [Data("k".utf8)])
    }

    @Test func batchedKeysOnlyLeaveUnderTheLeaseTheyWereTypedUnder() {
        var relay = PeerConsoleInputRelay()
        #expect(relay.relay(Data("a".utf8), attachmentId: "a", control: control(.you, 1)).count == 1)
        #expect(relay.relay(Data("b".utf8), attachmentId: "a", control: control(.you, 1)).isEmpty)
        // A regrant drops keys batched under the previous grant.
        #expect(relay.relay(Data("c".utf8), attachmentId: "a", control: control(.you, 2)).isEmpty)
        #expect(relay.flushBatch(attachmentId: "a", control: control(.you, 2)) == [
            .input(attachmentId: "a", generation: 2, sequence: 2, data: Data("c".utf8)),
        ])
        // A revoke before the window elapses drops the batch and closes it.
        #expect(relay.relay(Data("d".utf8), attachmentId: "a", control: control(.you, 2)).isEmpty)
        #expect(relay.flushBatch(attachmentId: "a", control: control(.host, 3)).isEmpty)
        #expect(!relay.isBatchWindowOpen)
        // A released Escape joins the batch behind keys typed before it.
        let lease = control(.you, 4)
        #expect(relay.relay(Data("e".utf8), attachmentId: "a", control: lease).count == 1)
        #expect(relay.relay(Data("f\u{1B}".utf8), attachmentId: "a", control: lease).isEmpty)
        #expect(relay.flushAmbiguousPrefix(attachmentId: "a", control: lease).isEmpty)
        #expect(relay.flushBatch(attachmentId: "a", control: lease).compactMap(\.inputData) == [Data("f\u{1B}".utf8)])
    }

    @Test func forwardingFollowsAcceptedOutputEvenBeforeItReachesTheSurface() {
        var relay = PeerConsoleInputRelay()
        let lease = PeerConsoleControl(owner: .you, generation: 1, change: .current)
        let click = Data("\u{1B}[<0;10;5M".utf8)
        // Each read waits out its batch window, so it is judged on its own.
        func forwarded(_ data: Data) -> [PeerConsoleRequest] {
            relay.relay(data, attachmentId: "a", control: lease) + relay.flushBatch(attachmentId: "a", control: lease)
        }
        relay.observeHostOutput(Data("\u{1B}[?1000;1006h".utf8))
        #expect(forwarded(click).count == 1)
        // The host turns SGR off; the bytes may still be held by the write
        // gate, but forwarding already stops.
        relay.observeHostOutput(Data("\u{1B}[?1006l".utf8))
        #expect(forwarded(click).isEmpty)
        // Likewise when it stops wanting mouse events while keeping SGR.
        relay.observeHostOutput(Data("\u{1B}[?1006h".utf8))
        #expect(forwarded(click).count == 1)
        relay.observeHostOutput(Data("\u{1B}[?1000l".utf8))
        #expect(forwarded(click).isEmpty)
        // A gap in the output stops forwarding until the snapshot rebuilds
        // the modes the missing bytes may have changed.
        relay.observeHostOutput(Data("\u{1B}[?1000h".utf8))
        relay.forgetHostModes()
        #expect(forwarded(click).isEmpty)
        relay.observeHostOutput(Data("\u{1B}c\u{1B}[?1000h\u{1B}[?1006h".utf8), isSnapshot: true)
        #expect(forwarded(click).count == 1)
        // A legacy report the surface emits before the override lands is
        // dropped whole, sized by the format the surface was just told.
        _ = relay.prepareForSurface(Data("\u{1B}[?1005h".utf8))
        let utf8Report = Data([0x1B, 0x5B, 0x4D, 0x20, 0xC2, 0xA0, 0x21]) + Data("k".utf8)
        #expect(forwarded(utf8Report).compactMap(\.inputData) == [Data("k".utf8)])
        _ = relay.prepareForSurface(Data("\u{1B}[?1005l".utf8))
        let x10Report = Data([0x1B, 0x5B, 0x4D, 0x20, 0xC2, 0xA0]) + Data("k".utf8)
        #expect(forwarded(x10Report).compactMap(\.inputData) == [Data("k".utf8)])
        // The surface still gets its SGR override when the bytes arrive.
        #expect(relay.prepareForSurface(Data("\u{1B}[?1006l".utf8)) == Data("\u{1B}[?1006l\u{1B}[?1006h".utf8))
    }
}

@Suite struct PeerConsoleBridgeTests {
    @Test func bytesQueuedBeforeConnectArriveInOrderAndInputComesBack() async throws {
        let input = ZmxEventLog<Data>()
        let bridge = try PeerConsoleBridge { input.append($0) }
        bridge.write(Data("snap".utf8))
        bridge.write(Data("shot".utf8))

        let socket = try ZmxIPCSocket.connect(path: bridge.socketPath)
        var received = Data()
        while received.count < 8, let chunk = socket.read(), !chunk.isEmpty { received += chunk }
        #expect(received == Data("snapshot".utf8))
        // Single use: the path is gone once the surface connected.
        try await eventually("socket unlinked") { !FileManager.default.fileExists(atPath: bridge.socketPath) }

        socket.write(Data("keys".utf8))
        try await eventually("input") { input.all.reduce(Data(), +) == Data("keys".utf8) }

        bridge.close()
        #expect(socket.read() == Data())
    }

    @Test func aSurfaceThatStopsDrainingIsBoundedThenRecovers() async throws {
        let bridge = try PeerConsoleBridge(maxPendingBytes: 256 * 1024) { _ in }
        defer { bridge.close() }
        let socket = try ZmxIPCSocket.connect(path: bridge.socketPath)
        // Nobody reads: the socket buffer fills, then the bridge's queue.
        let chunk = Data(repeating: 0x61, count: 64 * 1024)
        var accepted = 0
        while accepted < 64, bridge.write(chunk) { accepted += 1 }
        #expect(accepted < 64)

        let drain = Task.detached { while let data = socket.read(), !data.isEmpty {} }
        defer { drain.cancel() }
        try await eventually("bridge drains") { bridge.write(Data("x".utf8)) }
    }
}

@MainActor
@Suite struct NativePeerConsolesTests {
    @Test func listsAreRequestedFromCapablePeersAndKeptOnlyWhileOnline() {
        var sent: [(String, RemoteClientMessage)] = []
        let consoles = NativePeerConsoles(
            send: { sent.append(($0, $1)) },
            supportsConsoles: { $0 == "srv-new" },
            makeSurface: { _, _, _ in throw CancellationError() }
        )
        let summary = PeerConsoleSummary(
            consoleId: "c", title: "zsh", worktreeId: nil, projectId: nil,
            projectName: nil, worktreeName: nil, rows: 24, columns: 80)

        consoles.peersChanged(online: ["srv-new", "srv-old"])
        #expect(sent.map(\.0) == ["srv-new"])
        #expect(sent.map(\.1) == [.console(.list)])

        consoles.receive(serverId: "srv-new", .list(consoles: [summary]))
        consoles.receive(serverId: "srv-gone", .list(consoles: [summary]))
        #expect(consoles.consoles == ["srv-new": [summary]])

        consoles.peersChanged(online: ["srv-old"])
        #expect(consoles.consoles.isEmpty)
        // Only newly online peers are asked again.
        consoles.peersChanged(online: ["srv-old", "srv-new"])
        #expect(sent.count == 2)
    }

    @Test func onDemandListRequestsCoalesceWhileOneIsInFlight() {
        var sent: [(String, RemoteClientMessage)] = []
        let consoles = NativePeerConsoles(
            send: { sent.append(($0, $1)) }, supportsConsoles: { _ in true },
            makeSurface: { _, _, _ in throw CancellationError() })
        consoles.peersChanged(online: ["srv"])
        consoles.receive(serverId: "srv", .list(consoles: []))
        sent.removeAll()

        consoles.refresh(serverId: "srv")
        consoles.refresh(serverId: "srv")
        consoles.refresh(serverId: "srv")
        #expect(sent.count == 1)

        // The burst collapses into one follow-up once the reply lands.
        consoles.receive(serverId: "srv", .list(consoles: []))
        #expect(sent.count == 2)
        consoles.receive(serverId: "srv", .list(consoles: []))
        #expect(sent.count == 2)

        consoles.refresh(serverId: "srv")
        #expect(sent.count == 3)
        consoles.refresh(serverId: "other")
        #expect(sent.count == 3)
    }

    @Test func openingATerminalNeedsTheCapabilityAndAnswersOnlyItsOwnRequest() {
        var sent: [(String, RemoteClientMessage)] = []
        var opened: [String] = []
        var errors: [String] = []
        let consoles = NativePeerConsoles(
            send: { sent.append(($0, $1)) }, supportsConsoles: { _ in true },
            supportsOpen: { $0 == "srv" }, makeSurface: { _, _, _ in throw CancellationError() },
            showError: { errors.append("\($0): \($1)") })
        consoles.onOpened = { opened.append("\($0)/\($1)") }
        consoles.peersChanged(online: ["srv", "old"])
        sent.removeAll()

        consoles.openTerminal(serverId: "old", worktreeId: "w")
        #expect(sent.isEmpty)
        consoles.openTerminal(serverId: "srv", worktreeId: "w")
        guard case .console(.open(let first, "w", nil)) = sent.last?.1 else {
            Issue.record("no open")
            return
        }
        consoles.receive(serverId: "old", .opened(requestId: first, consoleId: "x"))
        consoles.receive(serverId: "srv", .opened(requestId: first, consoleId: "c"))
        consoles.receive(serverId: "srv", .opened(requestId: first, consoleId: "c"))
        #expect(opened == ["srv/c"])

        consoles.openTerminal(serverId: "srv", worktreeId: "w")
        guard case .console(.open(let second, _, _)) = sent.last?.1 else {
            Issue.record("no open")
            return
        }
        consoles.receive(serverId: "srv", .openFailed(requestId: second, message: "SSH"))
        #expect(errors == ["New Terminal Failed: SSH"])
    }

    @Test(arguments: [RepoHookApprovalDecision.approve, .skip, .cancel])
    func anOpenWaitingOnHookApprovalIsSentAgainWithTheAnswer(_ decision: RepoHookApprovalDecision) async throws {
        var sent: [RemoteClientMessage] = []
        var errors: [String] = []
        var asked: [PeerRepoHook] = []
        let hook = PeerRepoHook(event: .sessionOpen, text: "x", hash: "h")
        let consoles = NativePeerConsoles(
            send: { sent.append($1) }, supportsConsoles: { _ in true }, supportsOpen: { _ in true },
            makeSurface: { _, _, _ in throw CancellationError() },
            showError: { errors.append($1) },
            supportsRepoHookApproval: { _ in true },
            decideRepoHook: { _, shown, _ in
                asked.append(shown)
                return decision
            }
        )
        consoles.peersChanged(online: ["srv"])
        consoles.openTerminal(serverId: "srv", worktreeId: "w")
        guard case .console(.open(let first, "w", .ask))? = sent.last else {
            Issue.record("\(sent)")
            return
        }
        let sentBefore = sent.count

        consoles.receive(serverId: "srv", .openNeedsRepoHookApproval(requestId: first, hook: hook))
        // The resend runs in the same main-actor job that recorded the ask.
        try await eventually("asked") { !asked.isEmpty }
        #expect(asked == [hook])
        switch decision {
        case .approve, .skip:
            guard case .console(.open(let again, "w", let consent))? = sent.last else {
                Issue.record("\(sent)")
                return
            }
            #expect(again != first)
            let expected: RepoHookConsent = decision == .approve ? .approve(hash: "h") : .skip
            #expect(consent == expected)
        default:
            #expect(sent.count == sentBefore)
        }
        #expect(errors.isEmpty)
    }
}

private extension PeerConsoleRequest {
    var inputData: Data? {
        if case .input(_, _, _, let data) = self { data } else { nil }
    }
}
