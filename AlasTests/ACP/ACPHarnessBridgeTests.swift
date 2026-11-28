import Foundation
import Testing
@testable import Alas

@MainActor
@Suite("ACPHarnessBridge")
struct ACPHarnessBridgeTests {
    private func waitUntil(timeout: Duration = .seconds(10), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeHarness() -> HarnessService {
        HarnessService(
            socketServer: AgentHookSocketServer(socketPath: "/dev/null"),
            cursorIdleDebounceInterval: 2.0
        )
    }

    @Test("streamingState .sending writes .busy")
    func sendingMapsToBusy() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .sending
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .busy)
        #expect(harness.activityBySession["s1"]?.agent == .claude)
    }

    @Test("transitioning from awaiting input to sending acknowledges the session interaction")
    func sendingFromAwaitingInputAcknowledgesSessionInteraction() async {
        let harness = makeHarness()
        var acknowledged: [(SessionOwnerID, ACPSession.ID)] = []
        let bridge = ACPHarnessBridge(harness: harness) { owner, sessionID in
            acknowledged.append((owner, sessionID))
        }
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .awaitingInput
        await Task.yield()
        session.transcript.streamingState = .sending
        await Task.yield()

        #expect(acknowledged.count == 1)
        #expect(acknowledged.first?.0 == session.owner)
        #expect(acknowledged.first?.1 == "s1")
        #expect(harness.activityBySession["s1"]?.requiresUserInput == false)
    }

    @Test("transitioning from awaiting permission to streaming acknowledges the session interaction")
    func streamingFromAwaitingPermissionAcknowledgesSessionInteraction() async {
        let harness = makeHarness()
        var acknowledged: [(SessionOwnerID, ACPSession.ID)] = []
        let bridge = ACPHarnessBridge(harness: harness) { owner, sessionID in
            acknowledged.append((owner, sessionID))
        }
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .awaitingPermission
        await Task.yield()
        session.transcript.streamingState = .streaming
        await Task.yield()

        #expect(acknowledged.count == 1)
        #expect(acknowledged.first?.0 == session.owner)
        #expect(acknowledged.first?.1 == "s1")
    }

    @Test("a hidden side session reports activity only once promoted")
    func sideSessionReportsAfterPromotion() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "side", agentId: "claude", worktreeId: "wt", title: "/btw: why?")
        session.readOnlyRestricted = true
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        #expect(harness.activityBySession["side"] == nil)

        session.readOnlyRestricted = false
        await Task.yield()
        #expect(harness.activityBySession["side"]?.state == .busy)
    }

    @Test("streamingState .streaming writes .busy")
    func streamingMapsToBusy() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "codex", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .busy)
        #expect(harness.activityBySession["s1"]?.agent == .codex)
    }

    @Test("streamingState .awaitingPermission writes .permissionRequest")
    func awaitingPermissionMapsToPermissionRequest() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        var transitions: [HarnessActivityTransition] = []
        harness.onActivityTransition = { transitions.append($0) }
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .awaitingPermission
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .permissionRequest)
        #expect(harness.activityBySession["s1"]?.requiresUserInput == true)
        #expect(transitions.last?.requiresUserInput == true)
    }

    @Test("streamingState .awaitingInput writes .awaitingInput")
    func awaitingInputMapsToAwaitingInput() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        var transitions: [HarnessActivityTransition] = []
        harness.onActivityTransition = { transitions.append($0) }
        let session = ACPSession(id: "s1", agentId: "cursor-agent", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .awaitingInput
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .awaitingInput)
        #expect(harness.activityBySession["s1"]?.agent == .cursor)
        #expect(harness.activityBySession["s1"]?.requiresUserInput == true)
        #expect(transitions.last?.requiresUserInput == true)
        #expect(transitions.last?.isSnapshot == false)
    }

    @Test("observing a pending question upgrades quiet readiness without changing activity state")
    func observingPendingQuestionPreservesInputIntent() {
        let harness = makeHarness()
        harness.setExternalActivity(sessionId: "s1", agent: .claude, state: .awaitingInput)
        var transitions: [HarnessActivityTransition] = []
        harness.onActivityTransition = { transitions.append($0) }
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        session.transcript.streamingState = .awaitingInput

        bridge.observe(session: session)

        #expect(harness.activityBySession["s1"]?.requiresUserInput == true)
        #expect(transitions.map(\.requiresUserInput) == [true])
        #expect(transitions.first?.isSnapshot == true)
        #expect(transitions.first?.previousState == .awaitingInput)
        #expect(transitions.first?.state == .awaitingInput)
    }

    @Test("streamingState .idle removes the entry")
    func idleClearsEntry() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        session.transcript.streamingState = .idle
        await Task.yield()
        #expect(harness.activityBySession["s1"] == nil)
    }

    @Test("a turn that ends at a usage limit badges Limited instead of finishing")
    func usageLimitIsLimitedNotFinished() async {
        let harness = makeHarness()
        var transitions: [HarnessActivityTransition] = []
        harness.onActivityTransition = { transitions.append($0) }
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        session.usageLimit = ACPUsageLimit(
            detectedAt: Date(), resetsAt: nil, resetSource: .unknown, probeAttempt: 0, resettable: true
        )
        session.transcript.streamingState = .idle
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .limited)
        #expect(!transitions.contains { $0.state == nil || $0.state == .idle })
    }

    @Test("a failed turn badges Failed instead of finishing until the next turn")
    func failedTurnIsFailedNotFinished() async {
        let harness = makeHarness()
        var transitions: [HarnessActivityTransition] = []
        harness.onActivityTransition = { transitions.append($0) }
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        session.turnFailure = "overloaded"
        session.transcript.streamingState = .idle
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .failed)
        #expect(harness.activityBySession["s1"]?.lastBody == "overloaded")
        #expect(!transitions.contains { $0.state == nil || $0.state == .idle })

        session.transcript.streamingState = .streaming
        await Task.yield()
        session.turnFailure = nil
        session.transcript.streamingState = .idle
        await Task.yield()
        #expect(harness.activityBySession["s1"] == nil)
    }

    @Test("a resume that fails after a usage limit badges Failed, not Limited")
    func failedResumeAfterLimitIsFailed() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        session.usageLimit = ACPUsageLimit(
            detectedAt: Date(), resetsAt: nil, resetSource: .unknown, probeAttempt: 0, resettable: true
        )
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        session.turnFailure = "connection reset"
        session.transcript.streamingState = .idle
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .failed)
    }

    @Test("a turn that settles at its result finishes once, when its background work and follow-up end", arguments: [true, false])
    func backgroundWorkDefersFinish(settles: Bool) async throws {
        let harness = makeHarness()
        var transitions: [HarnessActivityTransition] = []
        harness.onActivityTransition = { transitions.append($0) }
        let bridge = ACPHarnessBridge(harness: harness, backgroundSettleGrace: .milliseconds(200))
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.settlesAtResult = settles
        bridge.observe(session: session)
        let idleTransitions = { transitions.filter { $0.state == .idle }.count }

        session.transcript.streamingState = .streaming
        session.registerSubagent(.init(subagentSessionId: "child"))
        await Task.yield()
        session.transcript.streamingState = .idle
        await Task.yield()
        if !settles {
            #expect(harness.activityBySession["s1"] == nil)
            #expect(idleTransitions() == 1)
            return
        }
        #expect(harness.activityBySession["s1"]?.state == .busy)

        // A child permission after the parent's result, answered.
        session.transcript.streamingState = .awaitingPermission
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .permissionRequest)
        session.transcript.streamingState = .idle
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .busy)
        #expect(idleTransitions() == 0)

        // Claude marks the child idle about a second before it announces the
        // cycle that answers for it: the session stays busy across the gap.
        session.applySubagentState(.init(subagentSessionId: "child", state: .completed))
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.state == .busy)
        var cycle = ACPAsyncTaskUpdate(sessionUpdate: "async_task_spawned", asyncTaskId: "cycle", name: "Autonomous turn")
        cycle.taskType = "turn"
        session.applyBackgroundTask(cycle, ownerSessionId: "s1")
        await Task.yield()
        var done = ACPAsyncTaskUpdate(sessionUpdate: "async_task_state_update", asyncTaskId: "cycle", name: "Autonomous turn")
        done.taskType = "turn"
        done.state = "completed"
        session.applyBackgroundTask(done, ownerSessionId: "s1")

        try await waitUntil { harness.activityBySession["s1"] == nil }
        #expect(idleTransitions() == 1)
    }

    /// Background work cut off with the connection is no finish. A stopping
    /// runner marks its children disconnected while the agent still reads
    /// ready; otherwise the agent leaves ready with the work still live.
    @Test("background work a disconnect cuts off clears the badge without finishing", arguments: [true, false])
    func disconnectedBackgroundWorkDoesNotFinish(childrenMarkedFirst: Bool) {
        let harness = makeHarness()
        var transitions: [HarnessActivityTransition] = []
        harness.onActivityTransition = { transitions.append($0) }
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "claude", worktreeId: "wt", title: "t")
        session.agentState = .ready
        session.settlesAtResult = true
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        session.registerSubagent(.init(subagentSessionId: "child"))
        session.transcript.streamingState = .idle
        #expect(harness.activityBySession["s1"]?.state == .busy)

        if childrenMarkedFirst { _ = session.markSubagentsDisconnected() }
        session.agentState = .idle

        #expect(harness.activityBySession["s1"] == nil)
        #expect(!transitions.contains { $0.state == .idle })
    }

    @Test("ACP idle preserves a Pi background workflow")
    func idlePreservesBackgroundWorkflow() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "pi", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        harness.handleSocketEvent(
            AgentHookEvent(
                version: 1,
                event: .backgroundStarted,
                agent: .pi,
                sessionId: "s1",
                pid: nil,
                timestamp: nil,
                body: nil,
                activityId: "run-1"
            ),
            stateLookup: { _ in nil },
            shouldNotifyOnAwaiting: { false }
        )

        session.transcript.streamingState = .streaming
        await Task.yield()
        session.transcript.streamingState = .idle
        await Task.yield()

        #expect(harness.summary(forSessionIds: ["s1"])?.state == .running)
        #expect(harness.summary(forSessionIds: ["s1"])?.agent == .pi)

        harness.handleSocketEvent(
            AgentHookEvent(
                version: 1,
                event: .backgroundEnded,
                agent: .pi,
                sessionId: "s1",
                pid: nil,
                timestamp: nil,
                body: nil,
                activityId: "run-1"
            ),
            stateLookup: { _ in nil },
            shouldNotifyOnAwaiting: { false }
        )

        #expect(harness.summary(forSessionIds: ["s1"]) == nil)
    }

    @Test("cursor-agent agentId maps to .cursor AgentKind")
    func cursorAgentMaps() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "cursor-agent", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.agent == .cursor)
    }

    @Test("omp agentId maps to .omp AgentKind")
    func ompAgentMaps() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "omp", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.agent == .omp)
    }

    @Test("unknown agentId falls back to .claude")
    func unknownAgentFallsBack() async {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let session = ACPSession(id: "s1", agentId: "made-up-agent", worktreeId: "wt", title: "t")
        bridge.observe(session: session)
        session.transcript.streamingState = .streaming
        await Task.yield()
        #expect(harness.activityBySession["s1"]?.agent == .claude)
    }

    @Test("attach observes existing sessions and writes their state")
    func attachObservesExistingSessions() async throws {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = manager.createSession(agentId: "claude")

        bridge.attach(manager: manager)
        session.transcript.streamingState = .streaming
        await Task.yield()

        #expect(harness.activityBySession[session.id]?.state == .busy)
    }

    @Test("attach observes sessions added after attach")
    func attachObservesSessionsAddedLater() async throws {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        bridge.attach(manager: manager)

        let session = manager.createSession(agentId: "claude")
        await Task.yield()
        session.transcript.streamingState = .streaming
        await Task.yield()

        #expect(harness.activityBySession[session.id]?.state == .busy)
    }

    @Test("removing a session from the manager forgets its harness entry")
    func removingSessionForgetsHarnessEntry() async throws {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = manager.createSession(agentId: "claude")
        bridge.attach(manager: manager)
        session.transcript.streamingState = .streaming
        await Task.yield()
        #expect(harness.activityBySession[session.id]?.state == .busy)

        manager.closeSession(id: session.id)
        await Task.yield()

        #expect(harness.activityBySession[session.id] == nil)
    }

    @Test("manager.detach resets streamingState so the bridge clears its harness entry")
    func managerDetachClearsBridgeEntry() async throws {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = manager.createSession(agentId: "claude")
        bridge.attach(manager: manager)
        session.transcript.streamingState = .awaitingPermission
        await Task.yield()
        #expect(harness.activityBySession[session.id]?.state == .permissionRequest)

        await manager.detach(sessionId: session.id)
        await Task.yield()

        #expect(session.transcript.streamingState == .idle)
        #expect(harness.activityBySession[session.id] == nil)
    }

    @Test("detach stops observing and clears all the manager's sessions")
    func detachStopsObservation() async throws {
        let harness = makeHarness()
        let bridge = ACPHarnessBridge(harness: harness)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = manager.createSession(agentId: "claude")
        bridge.attach(manager: manager)
        session.transcript.streamingState = .streaming
        await Task.yield()

        bridge.detach(worktreeId: "wt")
        await Task.yield()

        #expect(harness.activityBySession[session.id] == nil)

        // Further streamingState changes are not mirrored.
        session.transcript.streamingState = .awaitingPermission
        await Task.yield()
        #expect(harness.activityBySession[session.id] == nil)
    }
}
