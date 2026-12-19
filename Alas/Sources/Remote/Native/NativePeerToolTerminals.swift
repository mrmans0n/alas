import Foundation

/// The terminal output of a peer session's expanded tool calls, read from
/// its host with `readToolTerminal` and kept in a terminal host of its own,
/// so the local tool card shows it as it shows a local terminal.
@MainActor
final class NativePeerToolTerminals {
    let sessionId: String
    /// Output-only terminals, filled from the host's replies.
    let host = ACPTerminalHost(sessionCwd: "", sessionEnv: [:])

    /// How the host last answered for a terminal.
    struct Tail: Equatable {
        let exited: Bool
        /// False when the host no longer has the terminal.
        let retained: Bool

        /// The host still has the terminal and it has not exited.
        var isAwaitingExit: Bool { retained && !exited }
    }

    private let calls: () -> [ACPToolCall]
    private let read: (String) -> Bool
    private var expanded: Set<String> = []
    private var tails: [String: Tail] = [:]
    /// Terminals read once after their call ended; their output no longer changes.
    private var settledReads: Set<String> = []
    private var poll: Task<Void, Never>?

    /// `calls` lists the session's tool calls; `read` asks the host for a
    /// terminal, false when it can't.
    init(sessionId: String, calls: @escaping () -> [ACPToolCall], read: @escaping (String) -> Bool) {
        self.sessionId = sessionId
        self.calls = calls
        self.read = read
    }

    func setExpanded(_ toolCallId: String, _ isExpanded: Bool) {
        let changed = isExpanded ? expanded.insert(toolCallId).inserted : expanded.remove(toolCallId) != nil
        if changed { refresh() }
    }

    /// Reads what the transcript or a reply changed: the running terminals
    /// of expanded calls once a second, the ended ones once more.
    func refresh() {
        guard !expanded.isEmpty else { return stop() }
        let (running, settled) = Self.terminals(of: calls().filter { expanded.contains($0.toolCallId) }, tails: tails)
        for id in settled where !settledReads.contains(id) {
            if read(id) { settledReads.insert(id) }
        }
        guard !running.isEmpty else { return stop() }
        // A running call's terminal shows empty until its first read, not as lost.
        for id in running where host.terminal(id: id) == nil && tails[id]?.retained != false {
            host.recordMetadataTerminalInfo(terminalId: id, cwd: nil)
        }
        guard poll == nil else { return }
        running.forEach { _ = read($0) }
        poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                // Ends with its owner, at the next tick.
                guard !Task.isCancelled, let self else { return }
                let running = Self.terminals(
                    of: self.calls().filter { self.expanded.contains($0.toolCallId) }, tails: self.tails).running
                guard !running.isEmpty else { return self.stop() }
                running.forEach { _ = self.read($0) }
            }
        }
    }

    /// A read sent on a lost link has no answer coming: ask again.
    func reconnected() {
        settledReads = settledReads.filter { tails[$0].map { !$0.isAwaitingExit } ?? false }
        stop()
        refresh()
    }

    func stop() {
        poll?.cancel()
        poll = nil
    }

    func receive(terminalId: String, text: String, exitCode: Int?, signal: String?, retained: Bool) {
        let tail = Tail(exited: exitCode != nil || signal != nil, retained: retained)
        tails[terminalId] = tail
        // A terminal the host no longer has is dropped, placeholder or earlier
        // output alike; the card says so.
        guard retained else {
            host.forgetMetadataTerminal(terminalId: terminalId)
            return refresh()
        }
        host.appendMetadataOutput(terminalId: terminalId, data: Data(text.utf8), replace: true)
        if tail.exited {
            host.recordMetadataExit(terminalId: terminalId, exitStatus: ACPTerminalExitStatus(exitCode: exitCode, signal: signal))
        }
        refresh()
    }

    /// The terminals of `calls`, split by whether they still run: their call
    /// runs, or the host's last answer has no exit yet.
    nonisolated static func terminals(of calls: [ACPToolCall], tails: [String: Tail]) -> (running: [String], settled: [String]) {
        var running: [String] = [], settled: [String] = []
        for call in calls {
            let live = call.status == "pending" || call.status == "in_progress"
            for id in call.terminalIds {
                if live || tails[id]?.isAwaitingExit == true { running.append(id) } else { settled.append(id) }
            }
        }
        return (running, settled)
    }
}
