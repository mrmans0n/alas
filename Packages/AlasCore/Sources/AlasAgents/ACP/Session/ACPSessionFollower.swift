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
    private let pollInterval: Duration
    private var poll: Task<Void, Never>?

    init(view: ACPSession, connection: ACPConnection, runner: ACPSessionRunner, pollInterval: Duration) {
        self.view = view
        self.connection = connection
        self.runner = runner
        self.pollInterval = pollInterval
    }

    func start(remoteSessionId: String, cwd: String) {
        // Everything a read replays is history, not a turn running here.
        runner.treatLoadReplayAsHistory(throughYieldedUpdateCount: .max)
        runner.start()
        poll = Task { [weak self] in
            var cursor: String?
            while !Task.isCancelled {
                guard let self else { return }
                cursor = await self.read(remoteSessionId, cwd: cwd, after: cursor)
                try? await Task.sleep(for: self.pollInterval)
            }
        }
    }

    /// One read. Returns the cursor for the next, or nil to read the whole
    /// history again: after an invalid cursor or a failed read, whose
    /// updates may be partial, the view is cleared and replayed from start.
    private func read(_ remoteSessionId: String, cwd: String, after cursor: String?) async -> String? {
        if cursor == nil {
            await runner.applyYieldedUpdates()
            view.replaceTranscriptMessages([])
        }
        do {
            let next = try await connection.readSession(sessionId: remoteSessionId, cwd: cwd, after: cursor)
            await runner.applyYieldedUpdates()
            // A cursor read answered without one replayed the whole history.
            return cursor != nil && next == nil ? nil : next
        } catch {
            return nil
        }
    }

    func stop() async {
        poll?.cancel()
        runner.stop()
        await connection.shutdown()
    }
}
