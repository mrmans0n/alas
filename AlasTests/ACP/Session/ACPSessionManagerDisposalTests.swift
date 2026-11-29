import Foundation
import Combine
import Testing
@testable import Alas

@MainActor
@Suite("ACPSessionManager disposal")
struct ACPSessionManagerDisposalTests {
    private enum TestError: Error { case closeFailed }

    @Test("supported attached disposal closes once and keeps the persisted session resumable")
    func supportedDisposalClosesAndPreservesPersistence() async throws {
        let client = ACPMockClient()
        let resumeClient = ACPMockClient()
        client.script(method: "session/close") { _ in Data("{}".utf8) }
        let (manager, store, session) = try await attachedManager(
            client: client,
            supportsClose: true,
            laterClients: [resumeClient]
        )

        try await manager.disposeSession(id: session.id)
        await manager.flushPersistence()

        let closeCount = client.sent.filter { $0.method == "session/close" }.count
        #expect(closeCount == 1)
        #expect(manager.runners[session.id] == nil)
        #expect(try store.loadSession(id: session.id)?.remoteSessionId == "remote")

        let restored = try #require(manager.placeholderSession(id: session.id))
        await manager.attach(to: restored.id, freshlyCreated: false)
        #expect(resumeClient.sent.contains { $0.method == "session/resume" })
        #expect(manager.runners[restored.id] != nil)
        await manager.detach(sessionId: restored.id)
    }

    @Test("unsupported and disconnected sessions do not close remotely")
    func unsupportedAndDisconnectedSessionsDoNotClose() async throws {
        let unsupportedClient = ACPMockClient()
        let (unsupportedManager, _, unsupportedSession) = try await attachedManager(
            client: unsupportedClient,
            supportsClose: false
        )
        try await unsupportedManager.disposeSession(id: unsupportedSession.id)

        let disconnectedClient = ACPMockClient()
        let (disconnectedManager, _, disconnectedSession) = try await attachedManager(
            client: disconnectedClient,
            supportsClose: true
        )
        disconnectedSession.agentState = .disconnected
        try await disconnectedManager.disposeSession(id: disconnectedSession.id)

        #expect(!unsupportedClient.sent.contains { $0.method == "session/close" })
        #expect(!disconnectedClient.sent.contains { $0.method == "session/close" })
    }

    @Test("duplicate disposal sends at most one close")
    func duplicateDisposalClosesOnce() async throws {
        let client = ACPMockClient()
        let closeStarted = AsyncStream<Void>.makeStream()
        let releaseClose = AsyncStream<Void>.makeStream()
        client.scriptAsync(method: "session/close") { _ in
            closeStarted.continuation.yield()
            for await _ in releaseClose.stream { break }
            return Data("{}".utf8)
        }
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)

        let first = Task { @MainActor in try await manager.disposeSession(id: session.id) }
        for await _ in closeStarted.stream { break }
        let second = Task { @MainActor in try await manager.disposeSession(id: session.id) }
        await Task.yield()
        releaseClose.continuation.yield()
        try await first.value
        try await second.value

        let closeCount = client.sent.filter { $0.method == "session/close" }.count
        #expect(closeCount == 1)
    }

    @Test("failed close still removes the runner and shuts down the connection")
    func failedCloseStillTearsDown() async throws {
        let client = ACPMockClient()
        client.script(method: "session/close") { _ in throw TestError.closeFailed }
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)

        await #expect(throws: TestError.closeFailed) {
            try await manager.disposeSession(id: session.id)
        }

        #expect(manager.runners[session.id] == nil)
        #expect(client.shutdownCount == 1)
    }

    @Test("a dismissal scoped to a replaced question leaves the one that replaced it")
    func scopedSideQuestionDismissalKeepsReplacement() async throws {
        let (manager, _, parent) = try await attachedManager(client: ACPMockClient(), supportsClose: true)
        let stale = UUID(), current = UUID()
        await manager.replaceSideQuestion(parentID: parent.id, with: .init(id: stale, question: "old"))
        await manager.replaceSideQuestion(parentID: parent.id, with: .init(id: current, question: "new"))

        await manager.dismissSideQuestion(parentID: parent.id, id: stale)
        #expect(manager.sideQuestions[parent.id]?.id == current)

        await manager.dismissSideQuestion(parentID: parent.id, id: current)
        #expect(manager.sideQuestions[parent.id] == nil)
    }

    @Test("dismissing a side question whose close fails still discards it")
    func failedSideQuestionCloseStillDiscards() async throws {
        let client = ACPMockClient()
        client.script(method: "session/close") { _ in throw TestError.closeFailed }
        let (manager, store, parent) = try await attachedManager(client: client, supportsClose: true)
        let side = try await manager.startSideQuestion(parentID: parent.id, question: "why?")
        #expect(manager.runners[side.id] != nil)

        await manager.dismissSideQuestion(parentID: parent.id)
        await manager.flushPersistence()

        #expect(manager.runners[side.id] == nil)
        #expect(manager.liveSession(for: side.id) == nil)
        #expect(try store.loadSession(id: side.id) == nil)
        #expect(manager.runners[parent.id] != nil)
        await manager.detach(sessionId: parent.id)
    }

    @Test("dismissing a side question while its fork is created discards the fork")
    func dismissDuringSideQuestionCreation() async throws {
        let client = ACPMockClient()
        let (manager, store, parent) = try await attachedManager(client: client, supportsClose: true)
        let answer: ACPMessage = .agent(id: UUID(), StreamingText("answer"))
        parent.transcript.appendMessage(answer)
        try store.appendMessage(
            sessionId: parent.id, id: "msg-\(parent.id)-0", kind: answer.kind, seq: 0,
            payload: try ACPMessageCodec.encode(answer), createdAt: 0
        )
        let start = Task { @MainActor in
            try await manager.startSideQuestion(parentID: parent.id, question: "why?")
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while manager.sideQuestions[parent.id] == nil, ContinuousClock.now < deadline {
            await Task.yield()
        }

        await manager.dismissSideQuestion(parentID: parent.id)
        let side = try await start.value
        await manager.flushPersistence()

        #expect(manager.sideQuestions[parent.id] == nil)
        #expect(manager.liveSession(for: side.id) == nil)
        #expect(try store.loadSession(id: side.id) == nil)
        await manager.detach(sessionId: parent.id)
    }

    @Test("a newer side question is current while the one it replaces is still closing")
    func newerSideQuestionWinsDuringTeardown() async throws {
        // One adapter per session, as in the app: tearing down the first
        // side session must not drop the connection the second attaches on.
        let firstSideClient = ACPMockClient()
        let closeStarted = AsyncStream<Void>.makeStream()
        let releaseClose = AsyncStream<Void>.makeStream()
        firstSideClient.scriptAsync(method: "session/close") { _ in
            closeStarted.continuation.yield()
            for await _ in releaseClose.stream { break }
            return Data("{}".utf8)
        }
        let (manager, _, parent) = try await attachedManager(
            client: ACPMockClient(),
            supportsClose: true,
            laterClients: [firstSideClient, ACPMockClient()]
        )
        _ = try await manager.startSideQuestion(parentID: parent.id, question: "first")

        let second = Task { @MainActor in
            try await manager.startSideQuestion(parentID: parent.id, question: "second")
        }
        for await _ in closeStarted.stream { break }

        #expect(manager.sideQuestions[parent.id]?.question == "second")
        releaseClose.continuation.yield()
        let side = try await second.value
        #expect(manager.sideQuestions[parent.id]?.sessionID == side.id)
        await manager.detach(sessionId: side.id)
        await manager.detach(sessionId: parent.id)
    }

    @Test(
        "deleting the parent or disposing every session also deletes its side session",
        arguments: [true, false]
    )
    func sideSessionEndsWithParent(deletingParent: Bool) async throws {
        let client = ACPMockClient()
        client.script(method: "session/close") { _ in Data("{}".utf8) }
        let (manager, store, parent) = try await attachedManager(client: client, supportsClose: true)
        let side = try await manager.startSideQuestion(parentID: parent.id, question: "why?")

        if deletingParent {
            try await manager.deleteSession(id: parent.id)
        } else {
            await manager.disposeAllLiveSessions()
        }
        await manager.flushPersistence()

        #expect(manager.sideQuestions[parent.id] == nil)
        #expect(manager.runners[side.id] == nil)
        #expect(try store.loadSession(id: side.id) == nil)
    }

    @Test("keeping a side question twice promotes it once")
    func sideQuestionPromotesOnce() async throws {
        let client = ACPMockClient()
        let (manager, store, parent) = try await attachedManager(client: client, supportsClose: true)
        let side = try await manager.startSideQuestion(parentID: parent.id, question: "why?")
        #expect(await awaitCondition {
            side.transcript.streamingState == .idle
                && manager.runners.values.allSatisfy { !$0.hasRetainedCleanupPromptWork }
        })
        #expect(!manager.isIdleForProjectRebinding)
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        await manager.flushPersistence()
        #expect(try store.loadSession(id: side.id)?.ephemeralParentId == parent.id)

        async let first = manager.promoteSideQuestion(parentID: parent.id)
        async let second = manager.promoteSideQuestion(parentID: parent.id)
        let promoted = try await [first, second].compactMap { $0?.id }

        #expect(promoted == [side.id])
        #expect(manager.recent.filter { $0.id == side.id }.count == 1)
        #expect(try store.loadSession(id: side.id)?.ephemeralParentId == nil)
        #expect(await awaitCondition { readiness == true })
        await manager.detach(sessionId: side.id)
        await manager.detach(sessionId: parent.id)
    }

    @Test("goal submission clears only its own successful draft", arguments: ["success", "failure", "newer", "disposed"])
    func goalSubmissionPreservesUnsubmittedDrafts(outcome: String) async throws {
        let client = ACPMockClient()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        client.scriptAsync(method: "_session/goal") { _ in
            started.continuation.yield()
            for await _ in release.stream { break }
            if outcome == "failure" { throw TestError.closeFailed }
            return Data("{}".utf8)
        }
        let (manager, store, session) = try await attachedManager(client: client, supportsClose: true)
        session.goalCapability = .init(version: 1, controlMethod: "_session/goal", actions: [.set])
        manager.persistGoalDraft("finish", for: session)
        let control = Task { try await manager.controlGoal(for: session.id, action: .set, objective: "finish") }
        for await _ in started.stream { break }
        if outcome == "newer" { manager.persistGoalDraft("new draft", for: session) }
        if outcome == "disposed" { manager.prepareForDisposal() }
        release.continuation.yield()
        if outcome == "failure" {
            await #expect(throws: (any Error).self) { try await control.value }
        } else {
            try await control.value
        }
        await manager.flushPersistence()
        let expected = outcome == "newer" ? "new draft" : outcome == "failure" ? "finish" : ""
        #expect(session.goalDraft == expected)
        #expect(try store.loadSession(id: session.id)?.goalDraft == expected)
        await manager.disposeAllLiveSessions()
    }

    @Test("only an accepted goal control ends the late-replay window, and a rejected one keeps a prompt's",
          arguments: ["accepted", "rejected", "rejected after a prompt", "two rejected"])
    func goalControlReopensStreamingBoundary(outcome: String) async throws {
        let client = ACPMockClient()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        client.scriptAsync(method: "_session/goal") { request in
            // An overlapping second control is rejected while the first is in flight.
            if (request.params as? ACPGoalControlParams)?.objective == "second" { throw TestError.closeFailed }
            started.continuation.yield()
            for await _ in release.stream { break }
            guard outcome == "accepted" else { throw TestError.closeFailed }
            return Data("{}".utf8)
        }
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)
        session.goalCapability = .init(version: 1, controlMethod: "_session/goal", actions: [.set])
        session.allowsStreamingBoundaryCrossing = false
        let control = Task { try? await manager.controlGoal(for: session.id, action: .set, objective: "finish") }
        for await _ in started.stream { break }
        if outcome == "rejected after a prompt" { session.allowsStreamingBoundaryCrossing = true }
        if outcome == "two rejected" {
            _ = try? await manager.controlGoal(for: session.id, action: .set, objective: "second")
        }
        release.continuation.yield()
        await control.value
        #expect(session.allowsStreamingBoundaryCrossing == ["accepted", "rejected after a prompt"].contains(outcome))
        await manager.disposeAllLiveSessions()
    }

    @Test("goal control stays busy until the agent response completes")
    func goalControlBlocksProjectRebinding() async throws {
        let client = ACPMockClient()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        client.scriptAsync(method: "_session/goal") { _ in
            started.continuation.yield()
            for await _ in release.stream { break }
            return Data("{}".utf8)
        }
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)
        session.goalCapability = .init(version: 1, controlMethod: "_session/goal", actions: [.set])
        let control = Task { try await manager.controlGoal(for: session.id, action: .set, objective: "finish") }
        for await _ in started.stream { break }
        #expect(!manager.isIdleForProjectRebinding)
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        release.continuation.yield()
        try await control.value
        #expect(await awaitCondition { readiness == true })
        await manager.disposeAllLiveSessions()
    }

    @Test("unresponsive close times out and still tears down")
    func unresponsiveCloseTimesOutAndTearsDown() async throws {
        let client = ACPMockClient()
        client.scriptAsync(method: "session/close") { _ in
            try await Task.sleep(for: .seconds(3))
            return Data("{}".utf8)
        }
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)

        await #expect(throws: (any Error).self) {
            try await manager.disposeSession(id: session.id)
        }

        #expect(manager.runners[session.id] == nil)
        #expect(client.shutdownCount == 1)
    }

    @Test("view release and local cache eviction never close a session")
    func viewReleaseAndCacheEvictionDoNotClose() async throws {
        let client = ACPMockClient()
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)

        manager.retainSession(id: session.id)
        manager.releaseSession(id: session.id)
        #expect(manager.runners[session.id] != nil)
        #expect(!client.sent.contains { $0.method == "session/close" })

        let runner = try #require(manager.runners[session.id])
        let writing = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        runner.beforePersistenceForTesting = {
            writing.continuation.yield()
            for await _ in release.stream { break }
        }
        session.transcript.messages.append(.user(id: UUID(), text: "saved before detach", attachments: []))
        #expect(runner.persistIndices([0]))
        for await _ in writing.stream { break }
        let detaching = Task { await manager.detach(sessionId: session.id) }
        #expect(await awaitCondition { manager.runners[session.id] == nil })
        #expect(!manager.isIdleForProjectRebinding)
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        release.continuation.yield()
        await detaching.value
        #expect(await awaitCondition { readiness == true })
        #expect(manager.liveSession(for: session.id) == nil)
        #expect(!client.sent.contains { $0.method == "session/close" })
    }

    @Test("delete preparation uses disposal before deleting agent history")
    func deletePreparationUsesDisposal() async throws {
        let client = ACPMockClient()
        client.script(method: "session/close") { _ in Data("{}".utf8) }
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)

        try await manager.closeActiveSessionForDeletion(
            localSessionId: session.id,
            agentId: session.agentId,
            remoteSessionId: "remote"
        )

        let closeCount = client.sent.filter { $0.method == "session/close" }.count
        #expect(closeCount == 1)
        #expect(manager.runners[session.id] == nil)
    }

    @Test("local history deletion disposes an attached session")
    func localHistoryDeletionUsesDisposal() async throws {
        let client = ACPMockClient()
        let closeStarted = AsyncStream<Void>.makeStream()
        let releaseClose = AsyncStream<Void>.makeStream()
        client.scriptAsync(method: "session/close") { _ in
            closeStarted.continuation.yield()
            for await _ in releaseClose.stream { break }
            return Data("{}".utf8)
        }
        let (manager, store, session) = try await attachedManager(client: client, supportsClose: true)

        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        let deletion = Task { @MainActor in try await manager.deleteSession(id: session.id) }
        for await _ in closeStarted.stream { break }
        #expect(manager.runners[session.id] == nil)
        #expect(!manager.isIdleForProjectRebinding)
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        #expect(try store.loadSession(id: session.id) != nil)
        releaseClose.continuation.yield()
        try await deletion.value
        #expect(await awaitCondition { readiness == true })

        let closeCount = client.sent.filter { $0.method == "session/close" }.count
        #expect(closeCount == 1)
        #expect(manager.runners[session.id] == nil)
        #expect(try store.loadSession(id: session.id) == nil)
    }

    @Test("disposing while attach waits for providers closes the created remote session")
    func disposalClosesRemoteSessionBeforeRunnerRegistration() async throws {
        let client = ACPMockClient()
        let providersStarted = AsyncStream<Void>.makeStream()
        let releaseProviders = AsyncStream<Void>.makeStream()
        client.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(
                    sessionCapabilities: .init(close: .init()),
                    providerCapabilities: .init()
                ),
                authMethods: []
            ))
        }
        client.script(method: "session/new") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        client.scriptAsync(method: "providers/list") { _ in
            providersStarted.continuation.yield()
            for await _ in releaseProviders.stream { break }
            return Data("{\"providers\":[]}".utf8)
        }
        client.script(method: "session/close") { _ in Data("{}".utf8) }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-disposal-attach-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: path.path)
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = manager.createSession(agentId: "claude")
        let attach = Task { @MainActor in
            await manager.attach(to: session.id, freshlyCreated: true)
        }
        for await _ in providersStarted.stream { break }

        try await manager.disposeSession(id: session.id)
        releaseProviders.continuation.yield()
        await attach.value

        let closeCount = client.sent.filter { $0.method == "session/close" }.count
        #expect(closeCount == 1)
        #expect(client.shutdownCount >= 1)
        #expect(manager.runners[session.id] == nil)
    }

    @Test("disposing while session creation is in flight closes its late result")
    func disposalClosesLateRemoteSessionResult() async throws {
        let client = ACPMockClient()
        client.rejectsRequestsAfterShutdown = true
        let newStarted = AsyncStream<Void>.makeStream()
        let releaseNew = AsyncStream<Void>.makeStream()
        client.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(sessionCapabilities: .init(close: .init())),
                authMethods: []
            ))
        }
        client.scriptAsync(method: "session/new") { _ in
            newStarted.continuation.yield()
            for await _ in releaseNew.stream { break }
            return try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        client.script(method: "session/close") { _ in Data("{}".utf8) }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-disposal-late-new-\(UUID()).sqlite")
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: try ACPSessionStore(path: path.path),
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = manager.createSession(agentId: "claude")
        let attach = Task { @MainActor in await manager.attach(to: session.id, freshlyCreated: true) }
        for await _ in newStarted.stream { break }

        let disposal = Task { @MainActor in try await manager.disposeSession(id: session.id) }
        try await waitUntil { session.agentState == .idle }
        #expect(client.shutdownCount == 0)
        releaseNew.continuation.yield()
        try await disposal.value
        await attach.value

        let closeCount = client.sent.filter { $0.method == "session/close" }.count
        #expect(closeCount == 1)
        #expect(client.shutdownCount == 1)
        #expect(client.requestsAfterShutdownCount == 0)
        #expect(manager.runners[session.id] == nil)
    }

    @Test("late session close failures are reported after creation completes")
    func disposalReportsLateSessionCloseFailure() async throws {
        let client = ACPMockClient()
        client.rejectsRequestsAfterShutdown = true
        let newStarted = AsyncStream<Void>.makeStream()
        let releaseNew = AsyncStream<Void>.makeStream()
        client.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(sessionCapabilities: .init(close: .init())),
                authMethods: []
            ))
        }
        client.scriptAsync(method: "session/new") { _ in
            newStarted.continuation.yield()
            for await _ in releaseNew.stream { break }
            return try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        client.script(method: "session/close") { _ in throw TestError.closeFailed }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-disposal-late-close-error-\(UUID()).sqlite")
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: try ACPSessionStore(path: path.path),
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = manager.createSession(agentId: "claude")
        let attach = Task { @MainActor in await manager.attach(to: session.id, freshlyCreated: true) }
        for await _ in newStarted.stream { break }

        let disposal = Task { @MainActor in try await manager.disposeSession(id: session.id) }
        try await waitUntil { session.agentState == .idle }
        releaseNew.continuation.yield()
        await #expect(throws: TestError.closeFailed) { try await disposal.value }
        await attach.value

        #expect(client.sent.filter { $0.method == "session/close" }.count == 1)
        #expect(client.shutdownCount == 1)
        #expect(client.requestsAfterShutdownCount == 0)
    }

    @Test("a late creation after the disposal wait bound retains its cleanup connection")
    func disposalKeepsConnectionForLateResultAfterTimeout() async throws {
        let client = ACPMockClient()
        client.rejectsRequestsAfterShutdown = true
        let newStarted = AsyncStream<Void>.makeStream()
        let releaseNew = AsyncStream<Void>.makeStream()
        client.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(sessionCapabilities: .init(close: .init())),
                authMethods: []
            ))
        }
        client.scriptAsync(method: "session/new") { _ in
            newStarted.continuation.yield()
            for await _ in releaseNew.stream { break }
            return try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        client.script(method: "session/close") { _ in Data("{}".utf8) }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-disposal-late-timeout-\(UUID()).sqlite")
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: try ACPSessionStore(path: path.path),
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = manager.createSession(agentId: "claude")
        let attach = Task { @MainActor in await manager.attach(to: session.id, freshlyCreated: true) }
        for await _ in newStarted.stream { break }

        let disposal = Task { @MainActor in try await manager.disposeSession(id: session.id) }
        try await waitUntil { session.agentState == .idle }
        await #expect(throws: (any Error).self) { try await disposal.value }
        #expect(client.shutdownCount == 0)

        releaseNew.continuation.yield()
        await attach.value
        try await waitUntil { client.shutdownCount == 1 }
        #expect(client.sent.filter { $0.method == "session/close" }.count == 1)
        #expect(client.requestsAfterShutdownCount == 0)
    }

    @Test("a superseded startup result is not closed when its replacement replays it")
    func supersededStartupResultDoesNotCloseReplayedSession() async throws {
        let oldClient = ACPMockClient(providesDurableOperationKeyDeduplication: true)
        let replacementClient = ACPMockClient(providesDurableOperationKeyDeduplication: true)
        let newStarted = AsyncStream<Void>.makeStream()
        let releaseNew = AsyncStream<Void>.makeStream()
        for client in [oldClient, replacementClient] {
            client.script(method: "initialize") { _ in
                try JSONEncoder().encode(ACPInitializeResult(
                    protocolVersion: 1,
                    agentCapabilities: .init(sessionCapabilities: .init(close: .init())),
                    authMethods: []
                ))
            }
            client.script(method: "session/close") { _ in Data("{}".utf8) }
        }
        oldClient.scriptAsync(method: "session/new") { _ in
            newStarted.continuation.yield()
            for await _ in releaseNew.stream { break }
            return try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "replayed",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        replacementClient.script(method: "session/new") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "replayed",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        var connectionIndex = 0
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-disposal-replayed-new-\(UUID()).sqlite")
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: try ACPSessionStore(path: path.path),
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in
                defer { connectionIndex += 1 }
                return ACPConnection(client: [oldClient, replacementClient][connectionIndex])
            }
        )
        let session = manager.createSession(agentId: "claude")
        let oldAttach = Task { @MainActor in await manager.attach(to: session.id, freshlyCreated: true) }
        for await _ in newStarted.stream { break }

        let restart = Task { @MainActor in await manager.restartConnection(to: session.id) }
        try await waitUntil {
            session.agentState == .ready
                && replacementClient.sent.contains { $0.method == "session/new" }
        }
        releaseNew.continuation.yield()
        await oldAttach.value
        await restart.value

        let oldStartupKey = oldClient.sent.first { $0.method == "session/new" }?.brokerOperationKey
        let replacementStartupKey = replacementClient.sent.first { $0.method == "session/new" }?.brokerOperationKey
        #expect(oldStartupKey != nil)
        #expect(oldStartupKey == replacementStartupKey)
        #expect(!oldClient.sent.contains { $0.method == "session/close" })
        #expect(!replacementClient.sent.contains { $0.method == "session/close" })
        #expect(manager.runners[session.id] != nil)
        await manager.detach(sessionId: session.id)
    }

    @Test("disposing all live sessions includes a restart waiting between runners")
    func disposeAllLiveSessionsIncludesRestartAttempt() async throws {
        let client = ACPMockClient()
        client.rejectsRequestsAfterShutdown = true
        let (manager, _, session) = try await attachedManager(client: client, supportsClose: true)
        let restartPaused = AsyncStream<Void>.makeStream()
        let resumeRestart = AsyncStream<Void>.makeStream()
        manager.beforeRestartRunnerStopForTesting = { _ in
            restartPaused.continuation.yield()
            for await _ in resumeRestart.stream { break }
        }
        defer { resumeRestart.continuation.yield() }

        let restart = Task { await manager.restartConnection(to: session.id) }
        for await _ in restartPaused.stream { break }

        await manager.disposeAllLiveSessions()

        #expect(manager.liveSession(for: session.id) == nil)
        #expect(manager.runners[session.id] == nil)
        #expect(client.sent.filter { $0.method == "session/close" }.count == 1)
        #expect(client.shutdownCount == 1)
        #expect(client.requestsAfterShutdownCount == 0)

        resumeRestart.continuation.yield()
        await restart.value
        #expect(manager.liveSession(for: session.id) == nil)
        #expect(manager.runners[session.id] == nil)
        #expect(client.shutdownCount == 1)
        #expect(client.requestsAfterShutdownCount == 0)
    }

    @Test("disposing during replacement initialization closes through the retiring connection")
    func disposalDuringRestartInitializationUsesRetiringConnection() async throws {
        let retiringClient = ACPMockClient()
        retiringClient.rejectsRequestsAfterShutdown = true
        let replacementClient = ACPMockClient()
        replacementClient.rejectsRequestsAfterShutdown = true
        let initializeStarted = AsyncStream<Void>.makeStream()
        let releaseInitialize = AsyncStream<Void>.makeStream()
        let (manager, _, session) = try await attachedManager(
            client: retiringClient,
            supportsClose: true,
            laterClients: [replacementClient]
        )
        retiringClient.script(method: "session/close") { _ in Data("{}".utf8) }
        replacementClient.script(method: "session/close") { _ in Data("{}".utf8) }
        replacementClient.scriptAsync(method: "initialize") { _ in
            initializeStarted.continuation.yield()
            for await _ in releaseInitialize.stream { break }
            return try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(sessionCapabilities: .init(
                    resume: .init(),
                    close: .init()
                )),
                authMethods: []
            ))
        }
        defer { releaseInitialize.continuation.yield() }

        let restart = Task { await manager.restartConnection(to: session.id) }
        for await _ in initializeStarted.stream { break }

        try await manager.disposeSession(id: session.id)

        #expect(retiringClient.sent.filter { $0.method == "session/close" }.count == 1)
        #expect(retiringClient.requestsAfterShutdownCount == 0)
        #expect(replacementClient.sent.filter { $0.method == "session/close" }.isEmpty)
        #expect(manager.liveSession(for: session.id) == nil)

        releaseInitialize.continuation.yield()
        await restart.value

        #expect(retiringClient.shutdownCount == 1)
        #expect(replacementClient.shutdownCount == 1)
        #expect(retiringClient.requestsAfterShutdownCount == 0)
        #expect(replacementClient.requestsAfterShutdownCount == 0)
    }

    @Test("disposing after replacement initialization closes through the replacement connection")
    func disposalAfterRestartInitializationUsesReplacementConnection() async throws {
        let retiringClient = ACPMockClient()
        retiringClient.rejectsRequestsAfterShutdown = true
        let replacementClient = ACPMockClient()
        replacementClient.rejectsRequestsAfterShutdown = true
        let detachPaused = AsyncStream<Void>.makeStream()
        let resumeDetach = AsyncStream<Void>.makeStream()
        let (manager, _, session) = try await attachedManager(
            client: retiringClient,
            supportsClose: true,
            laterClients: [replacementClient]
        )
        retiringClient.script(method: "session/close") { _ in Data("{}".utf8) }
        replacementClient.script(method: "session/close") { _ in Data("{}".utf8) }
        manager.afterRestartRetiringConnectionDetachForTesting = { _ in
            detachPaused.continuation.yield()
            for await _ in resumeDetach.stream { break }
        }
        defer { resumeDetach.continuation.yield() }

        let restart = Task { await manager.restartConnection(to: session.id) }
        for await _ in detachPaused.stream { break }

        try await manager.disposeSession(id: session.id)

        #expect(retiringClient.sent.filter { $0.method == "session/close" }.isEmpty)
        #expect(retiringClient.shutdownCount == 1)
        #expect(replacementClient.sent.filter { $0.method == "session/close" }.count == 1)
        #expect(replacementClient.requestsAfterShutdownCount == 0)
        #expect(manager.liveSession(for: session.id) == nil)

        resumeDetach.continuation.yield()
        await restart.value

        #expect(replacementClient.shutdownCount == 1)
        #expect(retiringClient.requestsAfterShutdownCount == 0)
        #expect(replacementClient.requestsAfterShutdownCount == 0)
    }

    @Test("dismissed SSH side failures retain identity for cold fenced cleanup",
          arguments: ["session/close", "proc/kill", "lease/delete", "local-delete", "foreign-owner"])
    func dismissedRemoteSideRetainsIdentityUntilColdCleanup(failure: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = ACPMockClient()
        client.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(sessionCapabilities: .init(resume: .init(), close: .init())),
                authMethods: []
            ))
        }
        client.script(method: "session/resume") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "crashed-side-conversation", availableModels: [], availableModes: [],
                currentModel: nil, currentMode: nil, promptSuggestions: []
            ))
        }
        client.script(method: "session/close") { _ in
            if failure == "session/close" { throw TestError.closeFailed }
            return Data("{}".utf8)
        }
        let (manager, store, endpoint, previous, cleanup) = try await remoteOrphanManager(
            in: folder, idleSeconds: 0, client: client
        )
        defer {
            manager.shutdownBackgroundTasks()
            previous.shutdown()
            cleanup.shutdown()
        }
        await previous.release(sessionId: "side", expectedFence: try #require(previous.fence(sessionId: "side")))
        try store.db.exec("DELETE FROM session_leases WHERE session_id = 'side'")
        let parentMessage = ACPMessage.agent(id: UUID(), StreamingText("original parent answer"))
        try store.appendMessage(
            sessionId: "parent", id: "parent-answer", kind: parentMessage.kind, seq: 0,
            payload: try ACPMessageCodec.encode(parentMessage), createdAt: Int64(Date().timeIntervalSince1970)
        )
        let parentMessages = try store.loadMessages(sessionId: "parent").map(\.payload)
        let parentRow = try #require(try store.loadSession(id: "parent"))
        _ = await manager.persistedSessionRow(id: "side")
        let side = try #require(manager.placeholderSession(id: "side"))
        await manager.attach(to: side.id, freshlyCreated: false)
        _ = try #require(manager.runners[side.id], "Attach state: \(side.agentState)")
        await manager.replaceSideQuestion(parentID: "parent", with: .init(question: "why?", sessionID: side.id))
        if failure == "proc/kill" || failure == "lease/delete" {
            await endpoint.setUnavailableMethod(failure)
        } else if failure == "local-delete" {
            try store.db.exec("""
            CREATE TRIGGER fail_side_delete BEFORE DELETE ON sessions
            WHEN OLD.id = 'side' BEGIN SELECT RAISE(FAIL, 'side deletion failed'); END
            """)
        } else if failure == "foreign-owner" {
            _ = try await previous.claim(
                sessionId: "side", key: remoteOrphanKey, proposedProcId: "foreign-proc",
                requestedToken: "foreign-fence", seize: true
            )
        }

        await manager.dismissSideQuestion(parentID: "parent")
        await manager.flushPersistence()

        #expect(manager.sideQuestions["parent"] == nil)
        #expect(manager.runners[side.id] == nil)
        #expect(manager.liveSession(for: side.id) == nil)
        #expect(try store.loadSession(id: side.id)?.remoteSessionId == remoteOrphanKey.remoteSessionId)
        #expect(try store.loadSession(id: side.id)?.ephemeralParentId == "parent")
        #expect(try store.loadSession(id: side.id)?.ephemeralCleanupPending == true)
        #expect(!manager.recent.contains { $0.id == side.id })
        if failure == "proc/kill" || failure == "foreign-owner" {
            #expect(await endpoint.runningProcId == "crashed-side-proc")
            #expect(try await previous.observe(sessionId: "observer", key: remoteOrphanKey)?.owner
                == (failure == "foreign-owner" ? previous.owner : cleanup.owner))
        }
        if failure == "local-delete" { try store.db.exec("DROP TRIGGER fail_side_delete") }
        await endpoint.setUnavailableMethod(nil)
        manager.shutdownBackgroundTasks()
        cleanup.shutdown()
        let restartedCoordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-c", instanceId: "cold-instance")) {
            method, data in try await endpoint.request(method, data)
        }
        let restarted = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/work", store: store,
            instanceId: "cold-instance", remoteHost: "fixture", remoteSessionCoordinator: restartedCoordinator
        )
        defer {
            restarted.shutdownBackgroundTasks()
            restartedCoordinator.shutdown()
        }
        if failure == "proc/kill" || failure == "foreign-owner" {
            await restarted.purgeOrphanedEphemeralSessions()
            #expect(try store.loadSession(id: side.id) != nil)
            #expect(await endpoint.runningProcId == "crashed-side-proc")
            await endpoint.advanceTime(by: 61)
        }
        await restarted.purgeOrphanedEphemeralSessions()

        #expect(try store.loadSession(id: side.id) == nil)
        #expect(await endpoint.runningProcId == nil)
        #expect(try await previous.observe(sessionId: "observer", key: remoteOrphanKey) == nil)
        let replica = try JSONDecoder().decode(RemoteSessionReadResult.self, from: await endpoint.request(
            "replica/read", JSONEncoder().encode(RemoteSessionReadParams(recordId: "record", afterRevision: 0, pageToken: nil))
        ))
        #expect(replica.entries.isEmpty)
        #expect(try store.loadSession(id: "parent") == parentRow)
        #expect(try store.loadMessages(sessionId: "parent").map(\.payload) == parentMessages)
    }

    @Test("a cold manager cleans crashed SSH side sessions before forgetting their identity", arguments: [false, true])
    func coldManagerPurgesRemoteOrphan(ownerless: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let (manager, store, endpoint, previous, cleanup) = try await remoteOrphanManager(
            in: folder, idleSeconds: 0, beforeCleanupRequest: { method in
                if method == "proc/kill" {
                    started.continuation.yield()
                    for await _ in release.stream { break }
                }
            }
        )
        defer {
            manager.shutdownBackgroundTasks()
            previous.shutdown()
            cleanup.shutdown()
        }
        if ownerless {
            await previous.release(sessionId: "side", expectedFence: try #require(previous.fence(sessionId: "side")))
        } else {
            await endpoint.advanceTime(by: 61)
        }
        #expect(cleanup.fence(sessionId: "side") == nil)
        #expect(await endpoint.runningProcId == "crashed-side-proc")

        let purging = Task { await manager.purgeOrphanedEphemeralSessions() }
        for await _ in started.stream { break }
        #expect(manager.sessions.isEmpty)
        #expect(!manager.isIdleForProjectRebinding)
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        release.continuation.yield()
        await purging.value
        #expect(await awaitCondition { readiness == true })

        #expect(try store.loadSession(id: "side") == nil)
        #expect(try store.loadSession(id: "parent")?.remoteSessionId == "parent-conversation")
        #expect(await endpoint.runningProcId == nil)
        #expect(try await previous.observe(sessionId: "observer", key: remoteOrphanKey) == nil)
        let replica = try JSONDecoder().decode(RemoteSessionReadResult.self, from: await endpoint.request(
            "replica/read", JSONEncoder().encode(RemoteSessionReadParams(recordId: "record", afterRevision: 0, pageToken: nil))
        ))
        #expect(replica.entries.isEmpty)
    }

    @Test("SSH orphan cleanup keeps local identity when ownership or native cleanup is unavailable",
          arguments: ["foreign-owner", "helper-unavailable", "proc/kill", "lease/delete"])
    func remoteOrphanCleanupRetainsIdentityUntilRetry(failure: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (manager, store, endpoint, previous, cleanup) = try await remoteOrphanManager(in: folder)
        defer {
            manager.shutdownBackgroundTasks()
            previous.shutdown()
            cleanup.shutdown()
        }
        if failure != "foreign-owner" { await endpoint.advanceTime(by: 61) }
        if failure == "helper-unavailable" {
            await endpoint.setCoordinationSupported(false)
        } else if failure != "foreign-owner" {
            await endpoint.setUnavailableMethod(failure)
        }

        await manager.purgeOrphanedEphemeralSessions()

        #expect(try store.loadSession(id: "side")?.remoteSessionId == remoteOrphanKey.remoteSessionId)
        #expect(try store.loadSession(id: "side")?.ephemeralParentId == "parent")
        #expect(try store.loadLease(sessionId: "side") == nil)
        let retained = try #require(try await previous.observe(sessionId: "observer", key: remoteOrphanKey))
        #expect(retained.key == remoteOrphanKey)
        if failure == "foreign-owner" { #expect(retained.owner == previous.owner) }
        #expect(await endpoint.runningProcId == (failure == "lease/delete" ? nil : "crashed-side-proc"))
        if failure == "proc/kill" {
            let intruder = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-c", instanceId: "intruder")) {
                method, data in try await endpoint.request(method, data)
            }
            defer { intruder.shutdown() }
            let denied = try await intruder.claim(
                sessionId: "intruder", key: remoteOrphanKey, proposedProcId: "intruder-proc", requestedToken: "intruder-token"
            )
            #expect(denied.fence == nil)
            #expect(denied.lease.owner == cleanup.owner)
        }

        await endpoint.setCoordinationSupported(true)
        await endpoint.setUnavailableMethod(nil)
        if failure == "foreign-owner" { await endpoint.advanceTime(by: 61) }
        await manager.purgeOrphanedEphemeralSessions()

        #expect(try store.loadSession(id: "side") == nil)
        #expect(try store.loadSession(id: "parent") != nil)
        #expect(await endpoint.runningProcId == nil)
        #expect(try await previous.observe(sessionId: "observer", key: remoteOrphanKey) == nil)
    }

    @Test("SSH orphan cleanup leaves a locally leased side session and its native process alone")
    func remoteOrphanCleanupProtectsLiveLocalLease() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (manager, store, endpoint, previous, cleanup) = try await remoteOrphanManager(in: folder)
        defer {
            manager.shutdownBackgroundTasks()
            previous.shutdown()
            cleanup.shutdown()
        }
        await endpoint.advanceTime(by: 61)
        try store.db.exec("""
        UPDATE session_leases SET pid = ?, heartbeat_at = ? WHERE session_id = 'side'
        """, bindings: [Int64(ProcessInfo.processInfo.processIdentifier), Int64(Date().timeIntervalSince1970)])

        await manager.purgeOrphanedEphemeralSessions()

        #expect(try store.loadSession(id: "side")?.remoteSessionId == remoteOrphanKey.remoteSessionId)
        #expect(try store.loadLease(sessionId: "side")?.ownerInstance == "crashed-instance")
        #expect(await endpoint.runningProcId == "crashed-side-proc")
        #expect(try await previous.observe(sessionId: "observer", key: remoteOrphanKey)?.owner == previous.owner)
    }

    @Test("orphan cleanup never discards a side session with an active runner")
    func orphanCleanupProtectsActiveRunner() async throws {
        let (manager, store, parent) = try await attachedManager(client: ACPMockClient(), supportsClose: true)
        let side = try await manager.startSideQuestion(parentID: parent.id, question: "why?")
        try store.db.exec("UPDATE session_leases SET heartbeat_at = 0 WHERE session_id = ?", bindings: [side.id])

        await manager.purgeOrphanedEphemeralSessions()

        #expect(manager.runners[side.id] != nil)
        #expect(try store.loadSession(id: side.id)?.ephemeralParentId == parent.id)
        await manager.dismissSideQuestion(parentID: parent.id)
        await manager.detach(sessionId: parent.id)
    }

    private var remoteOrphanKey: RemoteSessionKey {
        .init(worktreePath: "/work", agentId: "codex", remoteSessionId: "crashed-side-conversation")
    }

    private func remoteOrphanManager(
        in folder: URL, idleSeconds: Int64 = 100, client: ACPMockClient? = nil,
        beforeCleanupRequest: @escaping @Sendable (String) async -> Void = { _ in }
    ) async throws -> (
        ACPSessionManager, ACPSessionStore, ReplicaEndpoint, ACPRemoteSessionCoordinator, ACPRemoteSessionCoordinator
    ) {
        let path = folder.appendingPathComponent("orphan.sqlite").path
        let store = try ACPSessionStore(path: path)
        let now = Int64(Date().timeIntervalSince1970)
        for (id, remoteID, parentID) in [
            ("parent", "parent-conversation", nil as String?),
            ("side", "crashed-side-conversation", "parent"),
        ] {
            try store.upsertSession(.init(
                id: id, agentId: "codex", title: id, remoteSessionId: remoteID,
                currentModel: nil, currentMode: nil, ephemeralParentId: parentID,
                autoRun: false, createdAt: now - idleSeconds, updatedAt: now - idleSeconds,
                lastOpenedAt: now - idleSeconds, archived: false
            ))
        }
        try store.db.exec("""
        INSERT INTO session_leases (session_id, owner_instance, pid, heartbeat_at, status, lease_token)
        VALUES ('side', 'crashed-instance', -1, ?, 'busy', 'crashed-token')
        """, bindings: [now])
        let endpoint = ReplicaEndpoint()
        let previous = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "crashed-instance")) {
            method, data in try await endpoint.request(method, data)
        }
        let claimed = try await previous.claim(
            sessionId: "side", key: remoteOrphanKey, proposedProcId: "crashed-side-proc", requestedToken: "crashed-fence"
        )
        let fence = try #require(claimed.fence)
        await endpoint.startClaimedProc()
        _ = try await endpoint.request("replica/publish", JSONEncoder().encode(RemoteSessionPublishParams(
            fence: fence, batchId: "crashed-batch",
            entries: [.init(kind: .message, key: "0",
                payload: try JSONSerialization.data(withJSONObject: [
                    "kind": "agent", "seq": 0, "createdAt": now,
                    "payload": try ACPMessageCodec.encode(.agent(id: UUID(), StreamingText("side reply"))).base64EncodedString(),
                ]), revision: 0)], status: "busy"
        )))
        let cleanup = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-b", instanceId: "restarted-instance")) {
            method, data in
            await beforeCleanupRequest(method)
            return try await endpoint.request(method, data)
        }
        let manager = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/work", store: store,
            instanceId: "restarted-instance", remoteHost: "fixture", remoteSessionCoordinator: cleanup,
            setupEvaluator: { _ in .ready },
            remoteAdapterResolver: { _, _, _ in .ready(.init(adapterPath: "/fixture/codex-acp", nodeBinDirectory: "")) },
            connectionFactory: client.map { client -> ACPSessionManager.ACPConnectionFactory in
                { _, _, _ in ACPConnection(client: client) }
            }
        )
        return (manager, store, endpoint, previous, cleanup)
    }

    /// `client` serves the first connection and `laterClients` the following
    /// ones in order; the last client serves any beyond them.
    private func attachedManager(
        client: ACPMockClient,
        supportsClose: Bool,
        laterClients: [ACPMockClient] = []
    ) async throws -> (ACPSessionManager, ACPSessionStore, ACPSession) {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-disposal-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: path.path)
        let clients = [client] + laterClients
        for client in clients {
            client.script(method: "initialize") { _ in
                try JSONEncoder().encode(ACPInitializeResult(
                    protocolVersion: 1,
                    agentCapabilities: .init(sessionCapabilities: .init(
                        resume: supportsClose ? .init() : nil,
                        close: supportsClose ? .init() : nil
                    )),
                    authMethods: []
                ))
            }
            client.script(method: "session/new") { _ in
                try JSONEncoder().encode(ACPSessionNewResult(
                    sessionId: "remote",
                    availableModels: [],
                    availableModes: [ACPModeInfo(id: "plan", name: "Plan")],
                    currentModel: nil,
                    currentMode: "plan",
                    promptSuggestions: []
                ))
            }
            client.script(method: "session/resume") { _ in
                try JSONEncoder().encode(ACPSessionNewResult(
                    sessionId: "remote",
                    availableModels: [],
                    availableModes: [ACPModeInfo(id: "plan", name: "Plan")],
                    currentModel: nil,
                    currentMode: "plan",
                    promptSuggestions: []
                ))
            }
        }
        var connectionIndex = 0
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in
                defer { connectionIndex += 1 }
                return ACPConnection(client: clients[min(connectionIndex, clients.count - 1)])
            }
        )
        let session = manager.createSession(agentId: "claude")
        await manager.attach(to: session.id, freshlyCreated: true)
        _ = try #require(manager.runners[session.id])
        return (manager, store, session)
    }

    private func waitUntil(
        timeoutNanos: UInt64 = 1_000_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition() {
            if DispatchTime.now().uptimeNanoseconds - start >= timeoutNanos {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
