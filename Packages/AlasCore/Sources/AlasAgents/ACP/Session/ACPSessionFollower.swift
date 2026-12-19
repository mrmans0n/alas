import Foundation
import AlasACP
import AlasSessions

/// Follows a session that another process holds (`ACPSessionHeld`): reads
/// its history with `_session/read` into `view`, an in-memory session, and
/// reads again every few seconds for what changed since. It never opens the
/// session, so the process the user works in keeps it, and it never
/// persists, so the real session's transcript stays as it was.
@MainActor
final class ACPSessionFollower {
    let view: ACPSession
    private let connection: ACPConnection
    private let runner: ACPSessionRunner

    init(view: ACPSession, connection: ACPConnection, runner: ACPSessionRunner) {
        self.view = view
        self.connection = connection
        self.runner = runner
    }

    /// Reads the history from the start, calls `shown` once that read
    /// succeeded, then reads what changed every `pollInterval`. Returns when
    /// the view needs a whole replay instead: after an invalid cursor, a
    /// failed read, or a cursor read answered without one. A replay into
    /// this view would keep state it cannot reset, such as its subagents, so
    /// the caller replays into a new follower.
    func run(remoteSessionId: String, cwd: String, pollInterval: Duration, shown: () -> Void) async {
        // Everything a read replays is history, not a turn running here.
        runner.treatLoadReplayAsHistory(throughYieldedUpdateCount: .max)
        runner.start()
        var cursor: String?
        var isFirstRead = true
        while !Task.isCancelled {
            let next: String?
            do {
                next = try await connection.readSession(sessionId: remoteSessionId, cwd: cwd, after: cursor)
            } catch {
                return
            }
            await runner.applyYieldedUpdates()
            if isFirstRead {
                isFirstRead = false
                shown()
            }
            // A cursor read answered without one replayed everything. A read
            // from the start without one has no anchor yet, which only a
            // history that is still empty can wait for here.
            if next == nil, cursor != nil || !view.transcript.messages.isEmpty { return }
            cursor = next
            try? await Task.sleep(for: pollInterval)
        }
    }

    func stop() async {
        runner.stop()
        await connection.shutdown()
    }
}
