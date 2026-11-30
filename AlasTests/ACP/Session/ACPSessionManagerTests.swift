import Foundation
import Combine
import SQLite3
import Testing
@testable import Alas

@MainActor
@Suite("ACPSessionManager")
struct ACPSessionManagerTests {
    private actor AsyncGate {
        private var entered = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseContinuation: CheckedContinuation<Void, Never>?

        func enterAndWait() async {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }

        func waitUntilEntered() async {
            if entered { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func release() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    @Test("a session-options preview reports the agent's models without starting a session",
          arguments: [true, false])
    func previewSessionOptionsReportsChips(agentPreviews: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        defer { try? FileManager.default.removeItem(at: url) }
        let client = ACPMockClient()
        let options = agentPreviews ? #","sessionCapabilities":{"options":{}}"# : ""
        client.script(method: "initialize") { _ in
            Data(#"{"protocolVersion":1,"agentCapabilities":{"loadSession":true\#(options)}}"#.utf8)
        }
        client.script(method: "session/options") { _ in
            Data(#"{"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"sonnet","options":[{"value":"sonnet","name":"Sonnet"},{"value":"opus","name":"Opus"}]}]}"#.utf8)
        }
        var reported: [(agent: String, models: [String])] = []
        let manager = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) },
            onChipsObserved: { agent, _, chips in reported.append((agent, chips.models?.options.map(\.id) ?? [])) }
        )

        #expect(await manager.previewSessionOptions(agentId: "claude") == agentPreviews)

        #expect(reported.map(\.agent) == (agentPreviews ? ["claude"] : []))
        #expect(reported.first?.models == (agentPreviews ? ["sonnet", "opus"] : nil))
        #expect(client.sent.contains { $0.method == "session/options" } == agentPreviews)
        #expect(!client.sent.contains { $0.method == "session/new" })
        #expect(client.shutdownCount == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func replacementReadsWaitForPreviousManagerWrites(afterFlush: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rebind-writes-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ACPSessionStore(path: url.path)
        let previous = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        defer { previous.shutdownBackgroundTasks() }
        let writes = AsyncGate()
        let disposal = Task { @MainActor in
            await writes.enterAndWait()
            _ = previous.createSession(id: "restored", agentId: "claude")
            previous.renameSession(id: "restored", title: "Flushed title", source: .manual)
            await previous.flushAllPersistence()
        }
        await writes.waitUntilEntered()
        let replacement = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            previousManagerDisposal: disposal
        )
        defer { replacement.shutdownBackgroundTasks() }
        #expect(replacement.placeholderSession(id: "restored") == nil)
        let lookup = Task {
            if afterFlush {
                await replacement.flushPersistence()
                return try? await replacement.persistence.loadSession(id: "restored")
            }
            return await replacement.persistedSessionRow(id: "restored")
        }
        await writes.waitUntilEntered()
        await writes.release()
        let row = await lookup.value
        await disposal.value
        await replacement.refreshRecentNow()
        #expect(row?.title == "Flushed title")
        #expect(!replacement.isKnownMissingSession(id: "restored"))
        let restored = try #require(replacement.placeholderSession(id: "restored"))
        await replacement.hydrateIfNeeded(id: restored.id)
        #expect(restored.title == "Flushed title")
    }

    @Test(.timeLimit(.minutes(1)))
    func replacementDiscoveryWaitsForPreviousImport() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rebind-import-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ACPSessionStore(path: url.path)
        let previous = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        defer { previous.shutdownBackgroundTasks() }
        let discovered = ACPDiscoveredSession(
            worktreeId: "wt", agentId: "claude", remoteSessionId: "remote",
            cwd: "/tmp/wt", title: "Imported", updatedAt: nil,
            additionalDirectories: [], localSessionId: nil
        )
        let writes = AsyncGate()
        var imported: ACPSessionRow?
        let disposal = Task { @MainActor in
            await writes.enterAndWait()
            imported = await previous.materializeDiscoveredSession(discovered)
            await previous.flushAllPersistence()
        }
        await writes.waitUntilEntered()
        let replacement = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            previousManagerDisposal: disposal
        )
        defer { replacement.shutdownBackgroundTasks() }
        var completed = false
        let lookup = Task { @MainActor in
            let row = await replacement.materializeDiscoveredSession(discovered)
            completed = true
            return row
        }
        #expect(!(await awaitCondition(within: .seconds(1)) { completed }))
        await writes.release()
        let row = try #require(await lookup.value)
        await disposal.value
        #expect(row.id == imported?.id)
        #expect(try store.recentSessions().count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func discoveryImportPublishesBusyUntilItsWriteCompletes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("busy-import-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        defer { manager.shutdownBackgroundTasks() }
        let writes = AsyncGate()
        manager.beforeDiscoveryImportForTesting = { await writes.enterAndWait() }
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        let importing = Task { @MainActor in
            await manager.materializeDiscoveredSession(.init(
                worktreeId: "wt", agentId: "claude", remoteSessionId: "remote",
                cwd: "/tmp/wt", title: "Imported", updatedAt: nil,
                additionalDirectories: [], localSessionId: nil
            ))
        }
        await writes.waitUntilEntered()
        #expect(!manager.isIdleForProjectRebinding)
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        #expect(try store.recentSessions().isEmpty)
        await writes.release()
        let row = try #require(await importing.value)
        #expect(try store.loadSession(id: row.id) != nil)
        #expect(await awaitCondition { readiness == true })
        #expect(manager.isIdleForProjectRebinding)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func discoveryHandleKeepsProjectBindingBusyUntilClosed(closeExplicitly: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("discovery-binding-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        let initializing = AsyncGate()
        client.scriptAsync(method: "initialize") { _ in
            await initializing.enterAndWait()
            return try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(sessionCapabilities: .init(list: .init())),
                authMethods: []
            ))
        }
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready }, connectionFactory: { _, _, _ in ACPConnection(client: client) })
        defer { manager.shutdownBackgroundTasks() }
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        var starting: Task<ACPSessionDiscoveryHandle, Error>? = Task { @MainActor in
            try await manager.makeSessionDiscoveryHandle(agentId: "claude")
        }
        await initializing.waitUntilEntered()
        #expect(!manager.isIdleForProjectRebinding)
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        await initializing.release()
        var handle = try await starting?.value
        starting = nil
        try #require(handle != nil)
        #expect(!manager.isIdleForProjectRebinding)
        if closeExplicitly { await handle?.close() }
        handle = nil
        #expect(await awaitCondition { manager.isIdleForProjectRebinding && readiness == true })
        #expect(client.shutdownCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func connectedIdleRunnerCanRebindAfterWorkFinishes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rebind-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitialize(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let manager = ACPSessionManager(
            worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        defer { manager.shutdownBackgroundTasks() }
        let session = manager.createSession(agentId: "claude")
        await manager.attach(to: session.id, freshlyCreated: true)
        let runner = try #require(manager.runners[session.id])
        #expect(manager.isIdleForProjectRebinding)
        let cancelled = await withCheckedContinuation { continuation in
            let accepted = manager.submit(
                sessionId: session.id, text: "preflight", attachments: [], intent: .auto,
                onCompleted: { continuation.resume(returning: !$0) }
            )
            #expect(accepted)
            #expect(session.transcript.streamingState == .idle)
            #expect(!manager.isIdleForProjectRebinding)
            runner.invalidateActivePrompt()
        }
        #expect(cancelled)
        #expect(manager.isIdleForProjectRebinding)
        session.transcript.streamingState = .streaming
        #expect(!manager.isIdleForProjectRebinding)
        session.transcript.streamingState = .idle
        session.nextPromptWorkCount += 1
        #expect(!manager.isIdleForProjectRebinding)
        session.nextPromptWorkCount -= 1
        #expect(manager.isIdleForProjectRebinding)
        session.registerSubagent(.init(subagentSessionId: "child"))
        #expect(!manager.isIdleForProjectRebinding)
        session.applySubagentState(.init(subagentSessionId: "child", state: .completed))
        #expect(manager.isIdleForProjectRebinding)
        session.applyBackgroundTask(.init(sessionUpdate: "async_task_spawned", asyncTaskId: "task"),
                                    ownerSessionId: session.id)
        #expect(!manager.isIdleForProjectRebinding)
        var readinessSubscription: AnyCancellable?
        defer { readinessSubscription?.cancel() }
        var sawBusy = false
        await withCheckedContinuation { continuation in
            readinessSubscription = manager.projectRebindingReadiness.sink { ready in
                if !ready && !sawBusy {
                    sawBusy = true
                    session.applyBackgroundTask(
                        .init(sessionUpdate: "async_task_completed", asyncTaskId: "task", state: "completed"),
                        ownerSessionId: session.id
                    )
                } else if ready && sawBusy {
                    continuation.resume()
                }
            }
        }
        readinessSubscription?.cancel()
        #expect(manager.isIdleForProjectRebinding)
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)
        #expect(manager.isIdleForProjectRebinding)
        manager.persistQueue(for: session)
        await manager.flushAllPersistence()
        let queueEditGate = AsyncGate()
        manager.beforeLeaseReadForTesting = { await queueEditGate.enterAndWait() }
        let scheduledItem = try #require(session.queue.first)
        let removal = Task { await manager.queueRemove(for: session.id, itemId: scheduledItem.id) }
        await queueEditGate.waitUntilEntered()
        #expect(!manager.isIdleForProjectRebinding)
        var queueEditReadiness: Bool?
        let queueEditSubscription = manager.projectRebindingReadiness.sink { queueEditReadiness = $0 }
        defer { queueEditSubscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { queueEditReadiness == false })
        manager.beforeLeaseReadForTesting = nil
        await queueEditGate.release()
        await removal.value
        await manager.flushAllPersistence()
        #expect(session.queue.isEmpty)
        #expect(try store.loadQueue(sessionId: session.id).isEmpty)
        #expect(await awaitCondition { queueEditReadiness == true })
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)
        session.markQueueHeadSending()
        #expect(!manager.isIdleForProjectRebinding)
        await manager.disposeAllLiveSessions()
    }

    private func scriptInitialize(_ client: ACPMockClient) {
        client.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }
    }

    private func scriptSessionResult(_ client: ACPMockClient, method: String, sessionId: String) {
        client.script(method: method) { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: sessionId,
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
    }

    @Test("manager queue writes preserve background confirmation across independent save ordering", arguments: [(true, false, false), (false, false, false), (true, true, false), (false, true, false), (true, false, true), (false, false, true), (true, true, true), (false, true, true)])
    func managerQueueWritesPreserveBackgroundConfirmation(committed: Bool, recovering: Bool, beforeConfirmation: Bool) async throws {
        let store = try ACPSessionStore(path: FileManager.default.temporaryDirectory.appendingPathComponent("mgr-wake-order-\(UUID()).sqlite").path)
        let client = ACPMockClient()
        scriptInitialize(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let promptResponse = AsyncGate()
        client.scriptAsync(method: "session/prompt") { _ in
            if beforeConfirmation { await promptResponse.enterAndWait() }
            return Data("{}".utf8)
        }
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready }, connectionFactory: { _, _, _ in ACPConnection(client: client) })
        let confirmation = AsyncGate()
        let managerWrite = AsyncGate()
        defer {
            manager.shutdownBackgroundTasks()
            Task {
                await confirmation.release()
                await managerWrite.release()
                await promptResponse.release()
            }
        }
        let session = manager.createSession(agentId: "codex", autoRunDefault: false)
        await manager.attach(to: session.id, freshlyCreated: true)
        await manager.flushPersistence()
        let runner = try #require(manager.runners[session.id])
        session.transcript.streamingState = .awaitingPermission
        session.applyBackgroundTask(.init(sessionUpdate: "async_task_state_update", asyncTaskId: "job",
            state: "completed"), ownerSessionId: "remote")
        await runner.reconcileBackgroundTasks(adapterSurvived: true, previousTaskIds: [])
        await runner.flushPersistence()
        let wakeID = try #require(session.queue.first?.id)
        var heldConfirmation = false
        runner.beforePersistenceForTesting = {
            if !heldConfirmation, session.backgroundTasks[0].wakeDelivered {
                heldConfirmation = true
                await confirmation.enterAndWait()
            }
        }
        if !committed {
            try store.db.exec("""
            CREATE TRIGGER reject_wake_confirmation BEFORE UPDATE OF payload ON messages
            WHEN CAST(NEW.payload AS TEXT) LIKE '%"wakeDelivered":true%'
            BEGIN SELECT RAISE(ABORT, 'confirmation failed'); END;
            """)
        }
        session.transcript.streamingState = .idle
        runner.flushQueueIfIdle()
        if beforeConfirmation { await promptResponse.waitUntilEntered() }
        else { await confirmation.waitUntilEntered() }
        session.transcript.streamingState = .awaitingPermission
        var heldManagerWrite = false
        manager.beforePersistenceForTesting = {
            if !heldManagerWrite {
                heldManagerWrite = true
                await managerWrite.enterAndWait()
            }
        }
        let enqueue = Task { @MainActor in
            if recovering {
                return await withCheckedContinuation { continuation in
                    manager.enqueueWhileRecovering(text: "Later report", attachments: [], into: session.id,
                        onPersisted: { continuation.resume(returning: $0) })
                }
            }
            return await manager.enqueueDelegatedPrompt(text: "Later report",
                source: .init(sessionId: "child", messageId: "result"), into: session.id)
        }
        #expect(await awaitCondition { session.queue.count == 2 })
        let reportID = try #require(session.queue.last?.id)
        await managerWrite.waitUntilEntered()
        if beforeConfirmation {
            await promptResponse.release()
            await confirmation.waitUntilEntered()
        } else {
            // This writer must wait for the runner's independent callback.
            await managerWrite.release()
        }
        await confirmation.release()
        await runner.flushPersistence()
        // A response that was held before confirmation returns the session
        // to idle. Keep the later report queued while comparing both stores.
        session.transcript.streamingState = .awaitingPermission
        await managerWrite.release()
        #expect(await enqueue.value)
        await manager.flushPersistence()
        #expect(session.queue.map(\.id) == (committed ? [reportID] : [wakeID, reportID]))
        let storedQueue = try store.loadQueue(sessionId: session.id)
        #expect(storedQueue == session.queue)
        #expect(session.backgroundTasks[0].wakeDelivered == committed)
        #expect(client.sent.filter { $0.method == "session/prompt" }.count == 1)
    }

    @Test("ordinary stable prompt is persisted only once")
    func ordinaryStablePromptIsPersistedOnlyOnce() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-stable-prompt-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        _ = manager.createSession(id: "session", agentId: "codex", autoRunDefault: false)
        let promptID = UUID(uuidString: "C4A54F3E-C70B-4EB6-B20D-FC51E22D5C22")!

        #expect(await manager.enqueuePrompt(
            id: promptID,
            text: "Investigate.",
            into: "session"
        ))
        #expect(await manager.enqueuePrompt(
            id: promptID,
            text: "Investigate.",
            into: "session"
        ))

        let session = try #require(manager.liveSession(for: "session"))
        #expect(session.queue.count == 1)
        #expect(session.queue.first?.id == promptID)
        #expect(session.queue.first?.delegatedSource == ACPDelegatedPromptSource(
            sessionId: "mission:session",
            messageId: promptID.uuidString
        ))
        #expect(try store.loadQueue(sessionId: "session").map(\.id) == [promptID])
    }

    @Test("a delivered mission prompt is not queued again when only its card differs")
    func deliveredMissionPromptIgnoresCard() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-mission-card-dedupe-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = manager.createSession(id: "session", agentId: "codex", autoRunDefault: false)
        let promptID = UUID()
        _ = session.recordUserPrompt(
            text: "Investigate.", attachments: [],
            delegatedSource: ACPDelegatedPromptSource(sessionId: "mission:session", messageId: promptID.uuidString))

        #expect(await manager.enqueuePrompt(
            id: promptID, text: "Investigate.",
            card: ACPPromptCard(origin: .shepherd, title: "GitHub #7 · Fix login"), into: "session"))

        #expect(session.queue.isEmpty)
    }

    @Test("mission prompts stay ahead of scheduled prompts")
    func missionPromptStaysAheadOfScheduledPrompt() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-mission-schedule-order-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = manager.createSession(id: "session", agentId: "codex", autoRunDefault: false)
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)
        let promptID = UUID()

        #expect(await manager.enqueuePrompt(id: promptID, text: "now", into: session.id))
        #expect(session.queue.map(\.blocks) == [[.text("now")], [.text("later")]])
        #expect(session.queue.map(\.scheduledAt) == [nil, .distantFuture])
    }

    @Test("remote queue clear notifies queue change")
    func remoteQueueClearNotifiesQueueChange() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-remote-queue-change-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        var changedSessions: [ACPSession.ID] = []
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            onQueueChanged: { sessionId, _ in changedSessions.append(sessionId) }
        )
        let session = manager.createSession(id: "session", agentId: "codex", autoRunDefault: false)
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)

        #expect(await manager.acquireWriterLease(sessionId: session.id))
        await manager.queueClear(for: session.id)

        #expect(changedSessions == [session.id])
        #expect(session.queue.isEmpty)
    }

    @Test("remote queue remove ignores sending items without notifying")
    func remoteQueueRemoveSendingItemDoesNotNotify() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-remote-queue-remove-sending-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        var changedSessions: [ACPSession.ID] = []
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            onQueueChanged: { sessionId, _ in changedSessions.append(sessionId) }
        )
        let session = manager.createSession(id: "session", agentId: "codex", autoRunDefault: false)
        let itemId = UUID()
        session.queue.append(QueuedPrompt(id: itemId, blocks: [.text("sending")], status: .sending))

        #expect(await manager.acquireWriterLease(sessionId: session.id))
        await manager.queueRemove(for: session.id, itemId: itemId)

        #expect(changedSessions.isEmpty)
        #expect(session.queue.map(\.id) == [itemId])
    }

    @Test("remote queue move takes the target's slot and never passes the sending head")
    func remoteQueueMoveFollowsTheLocalRowRules() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-remote-queue-move-\(UUID()).sqlite")
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt",
                                        store: try ACPSessionStore(path: url.path))
        let session = manager.createSession(id: "session", agentId: "codex", autoRunDefault: false)
        let (head, a, b, c) = (UUID(), UUID(), UUID(), UUID())
        session.queue = [QueuedPrompt(id: head, blocks: [.text("head")], status: .sending)]
            + [a, b, c].map { QueuedPrompt(id: $0, blocks: [.text("item")]) }
        #expect(await manager.acquireWriterLease(sessionId: session.id))

        await manager.queueMove(for: session.id, itemId: c, targetItemId: a)
        #expect(session.queue.map(\.id) == [head, c, a, b])

        await manager.queueMove(for: session.id, itemId: c, targetItemId: head)
        #expect(session.queue.map(\.id) == [head, c, a, b])
    }

    @Test("remote queue retry ignores stale retry requests")
    func remoteQueueRetryIgnoresStaleRequests() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-remote-queue-retry-stale-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        var changedSessions: [ACPSession.ID] = []
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            onQueueChanged: { sessionId, _ in changedSessions.append(sessionId) }
        )
        let session = manager.createSession(id: "session", agentId: "codex", autoRunDefault: false)
        let sendingId = UUID()
        let pendingId = UUID()
        session.queue.append(QueuedPrompt(id: sendingId, blocks: [.text("sending")], status: .sending))
        session.queue.append(QueuedPrompt(id: pendingId, blocks: [.text("pending")], status: .pending))

        #expect(await manager.acquireWriterLease(sessionId: session.id))
        await manager.queueRetry(for: session.id, itemId: sendingId)
        await manager.queueRetry(for: session.id, itemId: pendingId)

        #expect(changedSessions.isEmpty)
        #expect(session.queue.map(\.id) == [sendingId, pendingId])
    }

    @Test("delegated prompt already recorded in the transcript is not requeued")
    func delegatedPromptRecordedInTranscriptIsNotRequeued() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-delegated-dedupe-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = manager.createSession(agentId: "claude")
        let source = ACPDelegatedPromptSource(sessionId: "parent", messageId: "message")
        session.transcript.messages.append(.user(
            id: UUID(),
            messageId: nil,
            text: "already sent",
            attachments: [],
            delegatedSource: source
        ))

        #expect(await manager.enqueueDelegatedPrompt(
            text: "already sent",
            source: source,
            into: session.id
        ))
        #expect(session.queue.isEmpty)
    }

    @Test("queued child reports share one durable wake and dedupe after delivery")
    func queuedChildReportsShareOneWake() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-child-batch-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        defer { manager.shutdownBackgroundTasks() }
        let session = manager.createSession(agentId: "claude")
        session.transcript.streamingState = .streaming
        let sources = ["planner", "reviewer"].map {
            ACPDelegatedPromptSource(sessionId: $0, messageId: "report-\($0)", senderRelationship: "child")
        }
        for source in sources {
            #expect(await manager.enqueueDelegatedPrompt(text: "Result from \(source.sessionId)", source: source, into: session.id))
        }
        #expect(session.queue.count == 1)
        let item = try #require(try store.loadQueue(sessionId: session.id).first)
        #expect(item.blocks == [.text("Result from planner\n\nResult from reviewer")])
        let provenance = try #require(item.delegatedSource)
        #expect(ACPDelegatedPromptSource.transcriptLabel(for: provenance) { $0 } == "Updates from 2 child sessions")
        session.queue = []
        session.transcript.messages.append(.user(id: UUID(), messageId: nil, text: "delivered batch", attachments: [], delegatedSource: item.delegatedSource))
        for source in sources {
            #expect(await manager.enqueueDelegatedPrompt(text: "Result from \(source.sessionId)", source: source, into: session.id))
        }
        #expect(session.queue.isEmpty)
        let replay = sources.map { (text: "Repeated result", source: $0) }
            + [(text: "New result", source: ACPDelegatedPromptSource(sessionId: "implementer", messageId: "third", senderRelationship: "child"))]
        #expect(await manager.enqueueDelegatedPrompts(replay, into: session.id))
        #expect(session.queue.map(\.blocks) == [[.text("New result")]])
    }

    @Test("child reports do not extend a prompt that crossed dispatch or needs recovery", arguments: ["sending", "recorded", "failed", "uncertain"])
    func childReportsKeepDispatchedPromptsIntact(state: String) async throws {
        let store = try ACPSessionStore(path: FileManager.default.temporaryDirectory.appendingPathComponent("mgr-batch-boundary-\(UUID()).sqlite").path)
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        defer { manager.shutdownBackgroundTasks() }
        let session = manager.createSession(agentId: "claude")
        let first = ACPDelegatedPromptSource(sessionId: "planner", messageId: "first", senderRelationship: "child")
        var item = QueuedPrompt(blocks: [.text("Plan")], delegatedSource: first)
        switch state {
        case "sending": item.status = .sending
        case "recorded": item.transcriptRecorded = true
        case "failed": item.lastError = "Retry required"
        default: item.deliveryUncertain = true
        }
        session.queue = [item]
        #expect(await manager.enqueueDelegatedPrompt(text: "Review", source: .init(sessionId: "reviewer", messageId: "second", senderRelationship: "child"), into: session.id))
        #expect(session.queue.map(\.blocks) == [[.text("Plan")], [.text("Review")]])
        #expect(session.queue.first == item)
    }

    @Test("creating a session inserts it and persists the row")
    func create() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "/tmp/wt", worktreePath: "/tmp/wt", store: store)
        let s = mgr.createSession(agentId: "claude")
        #expect(mgr.sessions[s.id] != nil)
        #expect(!s.restoredFromPersistence)
        await mgr.flushPersistence()
        let row = try store.loadSession(id: s.id)
        #expect(row?.agentId == "claude")
    }

    @Test("createSession seeds autoRun from the default when true")
    func createSessionSeedsAutoRunTrue() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-autorun-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "/tmp/wt", worktreePath: "/tmp/wt", store: store)
        let s = mgr.createSession(agentId: "claude", autoRunDefault: true)
        #expect(s.autoRunEnabled == true)
        await mgr.flushPersistence()
        let row = try store.loadSession(id: s.id)
        #expect(row?.autoRun == true)
    }

    @Test("noteMessageActivity bumps the cached row's updatedAt without a store round-trip")
    func noteMessageActivityBumpsCachedRow() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-activity-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "/tmp/wt", worktreePath: "/tmp/wt", store: store)
        let s = mgr.createSession(agentId: "claude")
        let created = mgr.sessionRows.first(where: { $0.id == s.id })?.updatedAt

        mgr.noteMessageActivity(sessionId: s.id, at: (created ?? 0) + 100)

        #expect(mgr.sessionRows.first(where: { $0.id == s.id })?.updatedAt == (created ?? 0) + 100)
    }

    @Test("noteMessageActivity never moves the cached updatedAt backward")
    func noteMessageActivityNeverRegresses() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-activity-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "/tmp/wt", worktreePath: "/tmp/wt", store: store)
        let s = mgr.createSession(agentId: "claude")
        let created = mgr.sessionRows.first(where: { $0.id == s.id })?.updatedAt

        mgr.noteMessageActivity(sessionId: s.id, at: (created ?? 0) - 100)

        #expect(mgr.sessionRows.first(where: { $0.id == s.id })?.updatedAt == created)
    }

    @Test("createSession defaults autoRun to false")
    func createSessionDefaultsAutoRunFalse() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-autorun-off-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "/tmp/wt", worktreePath: "/tmp/wt", store: store)
        let s = mgr.createSession(agentId: "claude")
        #expect(s.autoRunEnabled == false)
        await mgr.flushPersistence()
        let row = try store.loadSession(id: s.id)
        #expect(row?.autoRun == false)
    }

    @Test("placeholderSession marks store-backed sessions as restored from persistence")
    func placeholderSessionMarksRestoredFromPersistence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-restored-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: "stored",
            agentId: "claude",
            title: "Stored",
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: 0,
            updatedAt: 0,
            lastOpenedAt: 0,
            archived: false
        ))
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)

        let session = try #require(mgr.placeholderSession(id: "stored"))
        let cached = try #require(mgr.placeholderSession(id: "stored"))

        #expect(session.restoredFromPersistence)
        #expect(cached === session)
        #expect(cached.restoredFromPersistence)
    }

    @Test("attach freshness uses persisted origin and remote id")
    func attachFreshnessUsesPersistedOriginAndRemoteId() {
        #expect(ACPSessionAttachFreshness.isFresh(
            restoredFromPersistence: false,
            remoteSessionId: nil
        ))
        #expect(!ACPSessionAttachFreshness.isFresh(
            restoredFromPersistence: false,
            remoteSessionId: "remote"
        ))
        #expect(!ACPSessionAttachFreshness.isFresh(
            restoredFromPersistence: true,
            remoteSessionId: nil
        ))
        #expect(!ACPSessionAttachFreshness.isFresh(
            restoredFromPersistence: true,
            remoteSessionId: "remote"
        ))
    }

    @Test("openSession restores persisted composer draft")
    func openSessionRestoresComposerDraft() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(id: "s", agentId: "claude", title: "t",
            currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 0, updatedAt: 0, lastOpenedAt: 0, archived: false))
        let draft = ACPComposerDraft(segments: [.text("unsent prompt")])
        try store.upsertComposerDraft(sessionId: "s", draft: draft, updatedAt: 123)

        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = try #require(mgr.placeholderSession(id: "s"))
        await mgr.hydrateIfNeeded(id: "s")
        #expect(session.composerDraft == draft)
    }

    @Test("persistComposerDraft stores non-empty drafts and clears empty drafts")
    func persistComposerDraftStoresAndClears() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-clear-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        let draft = ACPComposerDraft(segments: [.text("keep me")])

        mgr.persistComposerDraft(draft, for: session)
        #expect(session.composerDraft == draft)
        #expect(session.composerDraftRevision == 1)
        mgr.flushPendingDraftWrites()
        await mgr.flushPersistence()
        #expect(try store.loadComposerDraft(sessionId: session.id) == draft)

        mgr.persistComposerDraft(.empty, for: session)
        #expect(session.composerDraft == .empty)
        #expect(session.composerDraftRevision == 2)
        mgr.flushPendingDraftWrites()
        await mgr.flushPersistence()
        #expect(try store.loadComposerDraft(sessionId: session.id) == nil)
    }

    @Test("persisting composer drafts does not publish the whole session")
    func persistingComposerDraftDoesNotPublishWholeSession() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-observation-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        let sessionStorageLabels = Set(Mirror(reflecting: session).children.compactMap(\.label))
        var sessionPublishCount = 0
        var composerPublishCount = 0
        let sessionCancellable = session.objectWillChange.sink { _ in
            sessionPublishCount += 1
        }
        let composerCancellable = session.composer.objectWillChange.sink { _ in
            composerPublishCount += 1
        }

        withExtendedLifetime((sessionCancellable, composerCancellable)) {
            mgr.persistComposerDraft(ACPComposerDraft(segments: [.text("typing")]), for: session)
        }

        #expect(!sessionStorageLabels.contains("_composerDraft"))
        #expect(!sessionStorageLabels.contains("_composerDraftRevision"))
        #expect(sessionPublishCount == 0)
        #expect(composerPublishCount == 1)
    }

    @Test("clearComposerDraft removes draft from memory and store")
    func clearComposerDraft() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-clear-explicit-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        mgr.persistComposerDraft(ACPComposerDraft(segments: [.text("sent")]), for: session)

        mgr.clearComposerDraft(for: session)
        await mgr.flushPersistence()

        #expect(session.composerDraft == .empty)
        #expect(try store.loadComposerDraft(sessionId: session.id) == nil)
    }

    @Test("suspendComposerDraftForSubmission empties memory and durably saves SQLite")
    func suspendComposerDraftForSubmissionFlushesAndClears() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-suspend-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        await mgr.flushPersistence()
        let existingMessage: ACPMessage = .user(id: UUID(), text: "old", attachments: [])
        session.transcript.messages.append(existingMessage)
        try store.appendMessage(
            sessionId: session.id,
            id: "m0",
            kind: existingMessage.kind,
            seq: 0,
            payload: try ACPMessageCodec.encode(existingMessage),
            createdAt: 1
        )
        let submitted = ACPComposerDraft(segments: [.text("sent")])

        // Schedule a debounced write but DO NOT flush — simulates the
        // common path where the user types and immediately submits before
        // the 300ms timer fires.
        mgr.persistComposerDraft(submitted, for: session)

        let suspendedRevision = mgr.suspendComposerDraftForSubmission(submitted, for: session)
        await mgr.flushPersistence()
        #expect(session.composerDraft == .empty)
        #expect(session.composerDraftRevision == suspendedRevision)
        // The explicit persistence barrier makes the recovery row durable.
        #expect(try store.loadComposerDraft(sessionId: session.id) == submitted)
        #expect(try store.loadComposerDraftRecord(sessionId: session.id)?.submittedAfterSeq == 0)
    }

    @Test("purgeSuspendedComposerDraft deletes SQLite only when revision matches")
    func purgeSuspendedComposerDraftRespectsRevision() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-purge-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        let submitted = ACPComposerDraft(segments: [.text("sent")])

        mgr.persistComposerDraft(submitted, for: session)
        let suspendedRevision = mgr.suspendComposerDraftForSubmission(submitted, for: session)

        // Success path with no intervening typing: SQLite row is purged.
        mgr.purgeSuspendedComposerDraft(for: session, suspendedRevision: suspendedRevision)
        await mgr.flushPersistence()
        #expect(try store.loadComposerDraft(sessionId: session.id) == nil)

        // Re-suspend, then simulate the user typing while the prompt is
        // in flight: the new draft must survive a late completion's purge.
        mgr.persistComposerDraft(submitted, for: session)
        let suspendedAgain = mgr.suspendComposerDraftForSubmission(submitted, for: session)
        let newer = ACPComposerDraft(segments: [.text("newer")])
        mgr.persistComposerDraft(newer, for: session)
        mgr.purgeSuspendedComposerDraft(for: session, suspendedRevision: suspendedAgain)
        #expect(session.composerDraft == newer)
        mgr.flushPendingDraftWrites()
        await mgr.flushPersistence()
        #expect(try store.loadComposerDraft(sessionId: session.id) == newer)
    }

    @Test("reinstateSuspendedComposerDraft restores memory only when revision matches")
    func reinstateSuspendedComposerDraftRespectsRevision() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-reinstate-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        let submitted = ACPComposerDraft(segments: [.text("sent")])

        // Failure with no intervening typing: in-memory draft is restored
        // so a still-mounted composer (or next re-mount) shows the text.
        mgr.persistComposerDraft(submitted, for: session)
        let suspendedRevision = mgr.suspendComposerDraftForSubmission(submitted, for: session)
        mgr.reinstateSuspendedComposerDraft(submitted, for: session, suspendedRevision: suspendedRevision)
        #expect(session.composerDraft == submitted)

        // Re-suspend, then simulate the user typing a new draft while the
        // prompt is in flight — a late failure must not stomp it.
        let suspendedAgain = mgr.suspendComposerDraftForSubmission(submitted, for: session)
        let newer = ACPComposerDraft(segments: [.text("newer")])
        mgr.persistComposerDraft(newer, for: session)
        mgr.reinstateSuspendedComposerDraft(submitted, for: session, suspendedRevision: suspendedAgain)
        #expect(session.composerDraft == newer)
    }

    @Test("re-mounting the composer after submit reads an empty initial draft")
    func remountAfterSubmitSeesEmptyDraft() async throws {
        // Regression for #353 follow-up: the second commit of #353 deferred
        // the in-memory draft clear to onPromptFinished. While the agent's
        // prompt RPC is in flight, a worktree switch dismantles the ACP
        // composer; re-mounting reads `session.composerDraft`, which was
        // never cleared, and the sent text reappears in the input. The new
        // suspend hook clears in-memory eagerly so a fresh coordinator
        // sees an empty initial draft.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-draft-remount-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        let submitted = ACPComposerDraft(segments: [.text("hello")])

        mgr.persistComposerDraft(submitted, for: session)
        _ = mgr.suspendComposerDraftForSubmission(submitted, for: session)
        await mgr.flushPersistence()

        // What `ACPInputField.makeCoordinator()` reads as `initialDraft`.
        #expect(session.composerDraft.isEmpty)
        // …while the persisted row is still durable for crash recovery
        // until the prompt is recorded and the completion fires.
        #expect(try store.loadComposerDraft(sessionId: session.id) == submitted)
    }

    @Test("detach normalizes a .sending queue head so re-attach can flush")
    func detachNormalizesSendingHead() async throws {
        // Regression: closing a tab while the flusher had promoted the
        // head to .sending used to leave the cached ACPSession with a
        // .sending head. The next openSession returns the cached object
        // (no `restoreQueue`), and the post-attach `flushQueueIfIdle`
        // sees `.sending` and no-ops — the queue is stuck until a full
        // app restart reloads from SQLite.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-detach-q-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        session.enqueue(blocks: [.text("queued")])
        session.markQueueHeadSending()
        #expect(session.queue[0].status == .sending)

        await mgr.detach(sessionId: session.id)
        #expect(session.queue[0].status == .pending)
    }

    @Test("attach keeps a legacy sending schedule uncertain until explicit retry")
    func attachKeepsLegacySendingScheduleUncertainUntilRetry() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-attach-sending-schedule-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitialize(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        client.script(method: "session/prompt") { _ in Data("null".utf8) }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.enqueueScheduled(blocks: [.text("queued")], scheduledAt: Date().addingTimeInterval(-1))
        session.markQueueHeadSending()
        let itemID = try #require(session.queue.first?.id)

        await mgr.attach(to: session.id, freshlyCreated: true)
        #expect(session.queue.first?.status == .pending)
        #expect(session.queue.first?.deliveryUncertain == true)
        #expect(!client.sent.contains { $0.method == "session/prompt" })

        await mgr.queueRetry(for: session.id, itemId: itemID)
        for _ in 0 ..< 20 where !session.queue.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        #expect(session.queue.isEmpty)
        #expect(client.sent.filter { $0.method == "session/prompt" }.count == 1)
    }

    @Test("attach replays a provenance-carrying sending row")
    func attachReplaysProvenanceCarryingSendingRow() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-attach-provenance-send-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitialize(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        client.script(method: "session/prompt") { _ in Data("null".utf8) }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.enqueueScheduled(blocks: [.text("queued")], scheduledAt: Date().addingTimeInterval(-1))
        session.markQueueHeadSending()
        // Dispatch provenance is what separates "in flight when the app died,
        // outcome unknown but the request did cross the handoff" from a
        // legacy row with no provenance at all. The latter is held as
        // delivery-uncertain on restore instead of being resent; only a
        // provenance-carrying row normalizes back to `.pending` and flushes.
        let headID = try #require(session.queue.first?.id)
        #expect(session.markQueueHeadDispatched(id: headID, brokerGeneration: ACPBrokerGeneration(rawValue: 1)))

        await mgr.attach(to: session.id, freshlyCreated: true)
        for _ in 0 ..< 20 where !session.queue.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        #expect(client.sent.contains { $0.method == "session/prompt" })
    }

    @Test("disconnected forced sending row stays retained")
    func disconnectedForcedSendingRowStaysRetained() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-disconnected-force-send-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitialize(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        await mgr.attach(to: session.id, freshlyCreated: true)
        session.queue.append(QueuedPrompt(blocks: [.text("forced")], status: .sending))
        session.transcript.streamingState = .sending
        session.agentState = .disconnected

        #expect(
            AppState(store: TestPersistenceStore()).retainedACPSessionCleanupDelayForTesting(
                manager: mgr,
                sessionId: session.id
            ) == .milliseconds(250)
        )
    }

    private func scriptInitializeAdvertisingAuthStatus(_ client: ACPMockClient) {
        client.script(method: "initialize") { _ in
            """
            {
              "protocolVersion": 1,
              "agentCapabilities": { "_meta": { "authStatus": {} } },
              "authMethods": []
            }
            """.data(using: .utf8)!
        }
    }

    @Test("attach preserves a previously known authStatus when no fresh notification arrives")
    func attachPreservesAuthStatusWithoutFreshNotification() async throws {
        // Regression: a broker-adopted reattach to an already-running agent
        // serves `initialize` from a cached snapshot instead of re-running
        // it against the live process, so the agent never re-emits
        // `_auth/status_update` for this attach. Clearing the status
        // unconditionally would blank out an otherwise still-accurate
        // status; it must survive an attach that yields no new update, as
        // long as this attach's agent still advertises the extension.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-preserved-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .account, label: "Known-good status from a prior attach")

        await mgr.attach(to: session.id, freshlyCreated: true)

        #expect(session.authStatus?.label == "Known-good status from a prior attach")
    }

    @Test("attach clears a stale authStatus when the adapter no longer advertises the extension")
    func attachClearsAuthStatusWhenAdapterLacksExtension() async throws {
        // A session that previously had a signed-in status must not keep
        // showing it forever if it later attaches to an adapter/version
        // whose `initialize` response omits `_meta.authStatus` — that
        // adapter will never send an update to replace it.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-unsupported-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitialize(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .account, label: "Stale status from an extension-capable agent")

        await mgr.attach(to: session.id, freshlyCreated: true)

        #expect(session.authStatus == nil)
    }

    @Test("a losing attach does not clear authStatus after standing down mid-flight")
    func losingAttachDoesNotClearAuthStatusAfterStandDown() async throws {
        // Regression: `leaseFence(sessionId:)` returning nil is not "no
        // fencing needed" (the persistence overload treats that as
        // permission to write unconditionally) — it means this attach lost
        // ownership while awaiting `initialize`. The clear must be skipped
        // entirely then, not performed unfenced.
        let gate = AsyncGate()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-standdown-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        client.scriptAsync(method: "initialize") { _ in
            await gate.enterAndWait()
            return try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .account, label: "Persisted by the new owner")

        let attachTask = Task { @MainActor in
            await mgr.attach(to: session.id, freshlyCreated: true)
        }
        await gate.waitUntilEntered()

        // Simulate a takeover landing while `initialize` is in flight:
        // `standDown` would remove this instance's ownership before the
        // attach resumes and reaches the clear.
        #expect(mgr._ownedLeases.contains(session.id))
        mgr._ownedLeases.remove(session.id)
        await gate.release()
        await attachTask.value

        #expect(session.authStatus?.label == "Persisted by the new owner")
    }

    @Test("a failed session creation clears a stale preserved authStatus")
    func failedSessionCreationClearsStaleAuthStatus() async throws {
        // Regression: preservation assumes a fresh process's own first
        // notification will arrive and correct a stale value moments
        // later — true only once the runner starts. If session creation
        // fails first (e.g. because the fresh process is actually signed
        // out), that notification is still buffered and never applied,
        // and the stale signed-in pill would otherwise sit right next to
        // the auth-required banner this same failure correctly triggers.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-failed-new-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(client)
        client.script(method: "session/new") { _ in
            throw JSONRPCError(code: -32000, message: "Internal error: auth_required", data: nil)
        }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .account, label: "Stale, from before the agent lost auth")

        await mgr.attach(to: session.id, freshlyCreated: true)

        guard case .needsAuth = session.setupState else {
            Issue.record("expected .needsAuth setupState, got \(session.setupState)")
            return
        }
        #expect(session.authStatus == nil)
    }

    @Test("a non-auth session-creation failure still applies the agent's fresh authStatus")
    func nonAuthSessionCreationFailureAppliesFreshAuthStatus() async throws {
        // Regression (#1389): a restored `kind == .none` status re-applies
        // `.needsAuth` right after `initialize`, on the assumption that a
        // signed-in agent will correct it with its own `_auth/status_update`.
        // That notification used to be consumed only once the runner started,
        // i.e. after session creation succeeded — so a failure unrelated to
        // auth left the runner unstarted, the notification buffered, and the
        // stale signed-out banner up. The listener now runs from before the
        // session-creation call, so the live status wins either way.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-nonauth-failure-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(client)
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .none, label: "Not logged in")
        client.scriptAsync(method: "session/new") { _ in
            // A real agent announces its auth state as soon as the connection
            // is up, well before it answers `session/new`.
            client.emitAuthStatus(.init(kind: .account, label: "Claude Max"))
            for _ in 0 ..< 200 {
                if await MainActor.run(body: {
                    session.authStatus?.kind == ACPAuthStatus.Kind.account
                }) { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw JSONRPCError(code: -32000, message: "connection reset by peer", data: nil)
        }

        await mgr.attach(to: session.id, freshlyCreated: true)

        #expect(session.authStatus?.label == "Claude Max")
        if case .needsAuth = session.setupState {
            Issue.record("expected the stale auth banner to be dropped, got \(session.setupState)")
        }
    }

    @Test("a non-auth session-creation failure durably persists the agent's fresh authStatus")
    func nonAuthSessionCreationFailurePersistsFreshAuthStatus() async throws {
        // Regression (#1389, Codex review on this fix): the listener now
        // starts before session creation and enqueues its fenced authStatus
        // write onto the *runner's own* persistence queue — but a runner
        // that never gets registered (this failure path) is invisible to
        // `flushAllPersistence()`, which only walks registered runners.
        // Without an explicit flush of the abandoned runner before
        // `releaseWriterLease` releases the fence, that write races
        // `ACPSessionPersistence`'s actor mailbox against `releaseLease` and
        // can be silently rejected — correct in memory for this process, but
        // reverting to the stale status on the next restore. (The race is on
        // actor-call ordering, not wall-clock time, so it isn't reliably
        // reproducible by delaying this test; the flush closes it
        // unconditionally instead of relying on scheduling luck.) Assert the
        // durable side: a fresh manager instance over the same store must
        // see the live status, not the stale persisted one.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-nonauth-durable-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(client)
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .none, label: "Not logged in")
        await mgr.flushAllPersistence()
        client.scriptAsync(method: "session/new") { _ in
            client.emitAuthStatus(.init(kind: .account, label: "Claude Max"))
            for _ in 0 ..< 200 {
                if await MainActor.run(body: {
                    session.authStatus?.kind == ACPAuthStatus.Kind.account
                }) { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw JSONRPCError(code: -32000, message: "connection reset by peer", data: nil)
        }

        await mgr.attach(to: session.id, freshlyCreated: true)
        await mgr.releaseAllOwnedLeases()

        let secondClient = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(secondClient)
        let secondManager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: secondClient) }
        )
        guard let secondSession = secondManager.placeholderSession(id: "session") else {
            Issue.record("expected a placeholder session to hydrate from the persisted row")
            return
        }
        await secondManager.hydrateIfNeeded(id: secondSession.id)

        #expect(secondSession.authStatus?.label == "Claude Max")
    }

    @Test("a non-auth session-creation failure keeps a restored signed-out banner")
    func nonAuthSessionCreationFailureKeepsRestoredSignedOutBanner() async throws {
        // The flip side of the test above: when the failing attach produces no
        // fresh notification at all, the restored signed-out status is still
        // the best information available and its banner must stay up.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-nonauth-silent-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(client)
        client.script(method: "session/new") { _ in
            throw JSONRPCError(code: -32000, message: "connection reset by peer", data: nil)
        }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .none, label: "Not logged in")

        await mgr.attach(to: session.id, freshlyCreated: true)

        #expect(session.authStatus?.kind == ACPAuthStatus.Kind.none)
        guard case .needsAuth = session.setupState else {
            Issue.record("expected .needsAuth setupState, got \(session.setupState)")
            return
        }
    }

    @Test("a failed session creation keeps a signed-out authStatus the failure agrees with")
    func failedSessionCreationKeepsSignedOutAuthStatus() async throws {
        // The auth-failure branch clears the status because a signed-in pill
        // next to the banner it raises is contradictory. A signed-out status
        // is the one kind the failure corroborates, so clearing it just loses
        // the label the pill/banner can show — and, after a restart, leaves
        // nothing to restore the banner from before the next attach.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-failed-new-signed-out-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(client)
        client.script(method: "session/new") { _ in
            throw JSONRPCError(code: -32000, message: "Internal error: auth_required", data: nil)
        }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .none, label: "Not logged in")

        await mgr.attach(to: session.id, freshlyCreated: true)

        #expect(session.authStatus?.kind == ACPAuthStatus.Kind.none)
        guard case .needsAuth = session.setupState else {
            Issue.record("expected .needsAuth setupState, got \(session.setupState)")
            return
        }
    }

    @Test("a failed pending authenticate call clears a stale preserved authStatus")
    func failedPendingAuthenticateClearsStaleAuthStatus() async throws {
        // Same reasoning as the session-creation auth-failure case, but for
        // the earlier `connection.authenticate` early return: it also
        // happens before the runner starts, so a fresh process's buffered
        // initial notification is never consumed.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-failed-authenticate-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(client)
        client.script(method: "authenticate") { _ in
            throw JSONRPCError(code: -32000, message: "Internal error: auth_required", data: nil)
        }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.authStatus = .init(kind: .account, label: "Stale, from before the agent lost auth")
        session.pendingAuthMethodId = "claude-ai-login"

        await mgr.attach(to: session.id, freshlyCreated: true)

        guard case .needsAuth = session.setupState else {
            Issue.record("expected .needsAuth setupState, got \(session.setupState)")
            return
        }
        #expect(session.authStatus == nil)
    }

    @Test("authStatus survives an app restart and is restored before any attach")
    func authStatusSurvivesAppRestart() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-restart-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let firstClient = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(firstClient)
        scriptSessionResult(firstClient, method: "session/new", sessionId: "remote")
        let firstManager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: firstClient) }
        )
        let firstSession = firstManager.createSession(id: "session", agentId: "claude")
        await firstManager.attach(to: firstSession.id, freshlyCreated: true)
        firstClient.emitAuthStatus(.init(kind: .account, label: "Claude Max"))
        for _ in 0 ..< 100 where firstSession.authStatus == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(firstSession.authStatus?.label == "Claude Max")
        await firstManager.flushAllPersistence()
        // Release the writer lease so the second manager below can actually
        // become the writer instead of silently becoming a read-only mirror
        // (an app restart implies the first process, and its lease, is gone).
        await firstManager.releaseAllOwnedLeases()

        // Simulate an app restart: a brand-new manager instance reading the
        // same on-disk store, adopting an agent that (like a broker-served
        // cached `initialize`) sends no fresh notification this time.
        let secondClient = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(secondClient)
        scriptSessionResult(secondClient, method: "session/new", sessionId: "remote")
        let secondManager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: secondClient) }
        )
        guard let secondSession = secondManager.placeholderSession(id: "session") else {
            Issue.record("expected a placeholder session to hydrate from the persisted row")
            return
        }
        await secondManager.hydrateIfNeeded(id: secondSession.id)
        #expect(secondSession.authStatus?.label == "Claude Max")

        await secondManager.attach(to: secondSession.id, freshlyCreated: false)

        #expect(secondSession.authStatus?.label == "Claude Max")
    }

    @Test("a restored signed-out authStatus re-triggers the auth nudge banner")
    func restoredSignedOutAuthStatusReTriggersBanner() async throws {
        // Regression: `attach()` unconditionally resets `setupState` to
        // `.ready` before this point. A persisted `kind == .none` status
        // restored from a prior run (or preserved across a broker-adopted
        // reattach with no fresh notification) must re-trigger `.needsAuth`
        // here, or the user sees neither the banner (setupState says
        // `.ready`) nor the pill (hidden for `kind == .none` by design).
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-restart-none-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let firstClient = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(firstClient)
        scriptSessionResult(firstClient, method: "session/new", sessionId: "remote")
        let firstManager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: firstClient) }
        )
        let firstSession = firstManager.createSession(id: "session", agentId: "claude")
        await firstManager.attach(to: firstSession.id, freshlyCreated: true)
        firstClient.emitAuthStatus(.init(kind: .none, label: "Not logged in"))
        for _ in 0 ..< 100 where firstSession.authStatus == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await firstManager.flushAllPersistence()
        await firstManager.releaseAllOwnedLeases()

        let secondClient = ACPMockClient()
        scriptInitializeAdvertisingAuthStatus(secondClient)
        scriptSessionResult(secondClient, method: "session/new", sessionId: "remote")
        let secondManager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: secondClient) }
        )
        guard let secondSession = secondManager.placeholderSession(id: "session") else {
            Issue.record("expected a placeholder session to hydrate from the persisted row")
            return
        }
        await secondManager.hydrateIfNeeded(id: secondSession.id)

        await secondManager.attach(to: secondSession.id, freshlyCreated: false)

        #expect(secondSession.authStatus?.kind == ACPAuthStatus.Kind.none)
        guard case .needsAuth = secondSession.setupState else {
            Issue.record("expected .needsAuth setupState, got \(secondSession.setupState)")
            return
        }
    }

    @Test("a live authStatus update reaches the session after attach")
    func authStatusUpdateReachesSessionAfterAttach() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-auth-status-live-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        client.script(method: "initialize") { _ in
            """
            {
              "protocolVersion": 1,
              "agentCapabilities": { "_meta": { "authStatus": {} } },
              "authMethods": []
            }
            """.data(using: .utf8)!
        }
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")

        await mgr.attach(to: session.id, freshlyCreated: true)
        client.emitAuthStatus(.init(kind: .none, label: "Not logged in"))

        for _ in 0 ..< 100 where session.authStatus == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // `.none` through optional chaining is ambiguous between "the kind
        // is .none" and "the optional itself is nil" — spell out the type
        // to force the former (the classic Optional<Enum>.none gotcha).
        #expect(session.authStatus?.kind == ACPAuthStatus.Kind.none)
        guard case .needsAuth = session.setupState else {
            Issue.record("expected .needsAuth setupState, got \(session.setupState)")
            return
        }
    }

    @Test("queue force send reattaches disconnected sessions first")
    func queueForceSendReattachesDisconnectedSession() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-force-send-reattach-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(id: "session", agentId: "no-such-agent-\(UUID().uuidString)")
        session.agentState = .disconnected
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)
        let itemId = try #require(session.queue.first?.id)

        await mgr.queueForceSend(for: session.id, itemId: itemId)

        #expect(session.agentState != .disconnected)
    }

    @Test("queue force send during attach sends after ready", arguments: [false, true])
    func queueForceSendDuringAttachSendsAfterReady(previewEnabled: Bool) async throws {
        let gate = AsyncGate()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-force-send-spawning-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        client.scriptAsync(method: "initialize") { _ in
            await gate.enterAndWait()
            return try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        client.script(method: "session/prompt") { _ in Data("null".utf8) }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            experimentalACP2Enabled: { previewEnabled },
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)
        let itemId = try #require(session.queue.first?.id)
        let attachTask = Task { @MainActor in
            await mgr.attach(to: session.id, freshlyCreated: true)
        }
        await gate.waitUntilEntered()

        await mgr.queueForceSend(for: session.id, itemId: itemId)
        #expect(client.sent.contains(where: { $0.method == "session/prompt" }) == false)
        await gate.release()
        await attachTask.value
        #expect(await awaitCondition { client.sent.contains { $0.method == "session/prompt" } })
        #expect(session.runtimeKind == .v1)

        #expect(client.sent.contains(where: { $0.method == "session/prompt" }))
    }

    @Test("queue force send during attach preserves every requested item")
    func queueForceSendDuringAttachPreservesEveryRequestedItem() async throws {
        let gate = AsyncGate()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-force-send-spawning-many-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        client.scriptAsync(method: "initialize") { _ in
            await gate.enterAndWait()
            return try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        client.script(method: "session/prompt") { _ in Data("null".utf8) }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.enqueueScheduled(blocks: [.text("first")], scheduledAt: .distantFuture)
        session.enqueueScheduled(blocks: [.text("second")], scheduledAt: .distantFuture)
        let firstId = try #require(session.queue.first?.id)
        let secondId = try #require(session.queue.dropFirst().first?.id)
        let attachTask = Task { @MainActor in
            await mgr.attach(to: session.id, freshlyCreated: true)
        }
        await gate.waitUntilEntered()

        await mgr.queueForceSend(for: session.id, itemId: firstId)
        await mgr.queueForceSend(for: session.id, itemId: secondId)
        await gate.release()
        await attachTask.value
        for _ in 0 ..< 100 where client.sent.filter({ $0.method == "session/prompt" }).count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let prompts = try client.sent
            .filter { $0.method == "session/prompt" }
            .map { try #require($0.params as? ACPSessionPromptParams).prompt }
        #expect(prompts == [[.text("first")], [.text("second")]])
    }

    @Test("queue force send during pre-lease spawn is retained")
    func queueForceSendDuringPreLeaseSpawnIsRetained() async throws {
        var queueChanged = false
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-force-send-prelease-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            onQueueChanged: { _, _ in queueChanged = true }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.agentState = .spawning
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)
        let itemId = try #require(session.queue.first?.id)

        await mgr.queueForceSend(for: session.id, itemId: itemId)
        await mgr.flushPersistence()

        #expect(queueChanged)
        #expect(session.queue.first?.scheduledAt == nil)
        #expect(try store.loadQueue(sessionId: session.id).first?.scheduledAt == nil)
    }

    @Test("queue force send during recovering persistence keeps schedule parked")
    func queueForceSendDuringRecoveringPersistenceKeepsScheduleParked() async throws {
        var queueChanged = false
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-force-send-recovering-persistence-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            onQueueChanged: { _, _ in queueChanged = true }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.agentState = .spawning
        session.enqueueScheduled(blocks: [.text("later")], scheduledAt: .distantFuture)
        let itemId = try #require(session.queue.first?.id)
        session.pendingQueuePersistenceCount = 1

        await mgr.queueForceSend(for: session.id, itemId: itemId)

        #expect(queueChanged)
        #expect(session.queue.first?.scheduledAt != nil)
    }

    @Test("stale force send during attach falls back to queue flush")
    func staleForceSendDuringAttachFallsBackToQueueFlush() async throws {
        let gate = AsyncGate()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mgr-stale-force-send-spawning-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        client.scriptAsync(method: "initialize") { _ in
            await gate.enterAndWait()
            return try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        client.script(method: "session/prompt") { request in
            let params = try #require(request.params as? ACPSessionPromptParams)
            #expect(params.prompt == [.text("fallback")])
            return Data("null".utf8)
        }
        let mgr = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            setupEvaluator: { _ in .ready },
            connectionFactory: { _, _, _ in ACPConnection(client: client) }
        )
        let session = mgr.createSession(id: "session", agentId: "claude")
        session.enqueue(blocks: [.text("removed")])
        session.enqueue(blocks: [.text("fallback")])
        let removedId = try #require(session.queue.first?.id)
        let attachTask = Task { @MainActor in
            await mgr.attach(to: session.id, freshlyCreated: true)
        }
        await gate.waitUntilEntered()

        await mgr.queueForceSend(for: session.id, itemId: removedId)
        await mgr.queueRemove(for: session.id, itemId: removedId)
        await gate.release()
        await attachTask.value
        for _ in 0 ..< 50 where !client.sent.contains(where: { $0.method == "session/prompt" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(client.sent.contains(where: { $0.method == "session/prompt" }))
    }

    @Test("persistQueue writes to SQLite without requiring a runner")
    func persistQueueWithoutRunner() async throws {
        // Regression: ACPTabView's queue actions used to call
        // `manager.runners[sessionId]?.persistQueue()`, which silently
        // no-oped when no runner was attached (setup nudge / launch
        // failure). Edits then lived only in memory; relaunch restored
        // the supposedly-removed prompts from SQLite.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-persist-q-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let mgr = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store)
        let session = mgr.createSession(agentId: "claude")
        session.enqueue(blocks: [.text("a")])
        session.enqueue(blocks: [.text("b")])

        mgr.persistQueue(for: session)
        await mgr.flushPersistence()
        let persisted = try store.loadQueue(sessionId: session.id)
        #expect(persisted == session.queue)

        session.clearPendingQueue()
        mgr.persistQueue(for: session)
        await mgr.flushPersistence()
        let afterClear = try store.loadQueue(sessionId: session.id)
        #expect(afterClear.isEmpty)
    }

    private func attachedVisualAidManager() async throws -> (ACPSessionManager, ACPSession, ACPSessionStore, ACPMockClient) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-visual-aid-\(UUID()).sqlite")
        let store = try ACPSessionStore(path: url.path)
        let client = ACPMockClient()
        scriptInitialize(client)
        scriptSessionResult(client, method: "session/new", sessionId: "remote")
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: store,
            setupEvaluator: { _ in .ready }, connectionFactory: { _, _, _ in ACPConnection(client: client) })
        let session = manager.createSession(agentId: "codex", autoRunDefault: false)
        await manager.attach(to: session.id, freshlyCreated: true)
        await manager.flushPersistence()
        return (manager, session, store, client)
    }

    /// Makes the store reject every later write of a `visual_aid` row, through
    /// a second connection to the same file; with `answeredOnly`, only writes
    /// of a row that carries an answer, and with `unansweredOnly`, only writes of a row without one.
    private func rejectVisualAidWrites(
        _ store: ACPSessionStore, answeredOnly: Bool = false, unansweredOnly: Bool = false
    ) {
        var handle: OpaquePointer?
        #expect(sqlite3_open(store.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = """
        CREATE TRIGGER reject_visual_aid BEFORE INSERT ON messages
        WHEN NEW.kind = 'visual_aid'\(answeredOnly ? " AND CAST(NEW.payload AS TEXT) LIKE '%\"answer\"%'" : "")\(unansweredOnly ? " AND CAST(NEW.payload AS TEXT) NOT LIKE '%\"answer\"%'" : "")
        BEGIN SELECT RAISE(ABORT, 'rejected'); END
        """
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }

    /// Makes the store reject a `system` row written at sequence 0, through a second connection.
    private func rejectSystemWriteAtFirstIndex(_ store: ACPSessionStore) {
        var handle: OpaquePointer?
        #expect(sqlite3_open(store.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = """
        CREATE TRIGGER reject_first_system BEFORE INSERT ON messages
        WHEN NEW.kind = 'system' AND NEW.seq = 0
        BEGIN SELECT RAISE(ABORT, 'rejected'); END
        """
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func dropVisualAidRejection(_ store: ACPSessionStore) {
        var handle: OpaquePointer?
        #expect(sqlite3_open(store.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        #expect(sqlite3_exec(handle, "DROP TRIGGER reject_visual_aid", nil, nil, nil) == SQLITE_OK)
    }

    private func storedVisualAids(_ store: ACPSessionStore, sessionId: String) throws -> [ACPVisualAid] {
        try store.loadMessages(sessionId: sessionId).compactMap { stored in
            guard stored.kind == "visual_aid",
                  case .visualAid(let visual) = try ACPMessageCodec.decode(kind: stored.kind, payload: stored.payload)
            else { return nil }
            return visual
        }
    }

    private func questionVisual() -> ACPVisualAid {
        ACPVisualAid(
            id: UUID(), title: "Layouts", html: "<h2>Pick</h2>",
            question: .init(prompt: "Which?", options: [.init(id: "a", label: "One"), .init(id: "b", label: "Two")], allowMultiple: false),
            answer: nil, createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    @Test("showVisualAid appends the row, persists it, and answers true")
    func showVisualAidAppendsAndPersists() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()

        #expect(await manager.showVisualAid(visual, in: session.id))

        #expect(session.transcript.visualAid(id: visual.id) == visual)
        #expect(try storedVisualAids(store, sessionId: session.id) == [visual])
        #expect(await manager.showVisualAid(visual, in: "unknown") == false)
    }

    private func storedArtifacts(_ store: ACPSessionStore, sessionId: String) throws -> [ACPArtifactReference] {
        try store.loadMessages(sessionId: sessionId).compactMap { stored in
            guard stored.kind == "artifact",
                  case .artifact(let reference) = try ACPMessageCodec.decode(kind: stored.kind, payload: stored.payload)
            else { return nil }
            return reference
        }
    }

    private func statusArtifact(version: Int) -> ACPArtifactReference {
        ACPArtifactReference(
            id: UUID(), path: "status.html", version: version, title: "Status", kind: .html,
            byteSize: 10, publishedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func artifactRows(_ session: ACPSession) -> [ACPArtifactReference] {
        session.transcript.messages.compactMap {
            if case .artifact(let reference) = $0 { return reference }
            return nil
        }
    }

    @Test("recordArtifact appends the card, then replaces it for a republish in the same turn")
    func recordArtifactAppendsThenReplacesWithinTheTurn() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let first = statusArtifact(version: 1)

        #expect(await manager.recordArtifact(first, in: session.id))
        #expect(await manager.recordArtifact(statusArtifact(version: 2), in: session.id))

        let expected = statusArtifact(version: 2).withID(first.id)
        #expect(artifactRows(session) == [expected])
        #expect(try storedArtifacts(store, sessionId: session.id) == [expected])
        #expect(await manager.recordArtifact(first, in: "unknown") == false)
    }

    @Test("an unchanged republish after a new user message still adds a card")
    func anUnchangedRepublishStillAddsTheCard() async throws {
        let (manager, session, _, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }

        #expect(await manager.recordArtifact(statusArtifact(version: 1), in: session.id))
        session.transcript.appendMessage(.user(id: UUID(), text: "next", attachments: []))
        #expect(await manager.recordArtifact(statusArtifact(version: 1), in: session.id))

        let rows = artifactRows(session)
        #expect(rows.map(\.version) == [1, 1])
        #expect(Set(rows.map(\.id)).count == 2)
    }

    /// Makes the store reject every later write of an `artifact` row of `version`, through a second
    /// connection to the same file.
    private func rejectArtifactWrites(_ store: ACPSessionStore, version: Int) {
        var handle: OpaquePointer?
        #expect(sqlite3_open(store.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = """
        CREATE TRIGGER reject_artifact BEFORE INSERT ON messages
        WHEN NEW.kind = 'artifact' AND CAST(NEW.payload AS TEXT) LIKE '%"version":\(version)%'
        BEGIN SELECT RAISE(ABORT, 'rejected'); END
        """
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func dropArtifactRejection(_ store: ACPSessionStore) {
        var handle: OpaquePointer?
        #expect(sqlite3_open(store.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        #expect(sqlite3_exec(handle, "DROP TRIGGER reject_artifact", nil, nil, nil) == SQLITE_OK)
    }

    @Test("a republish after a failed replacement writes the row again instead of reporting the unstored card")
    func republishAfterAFailedReplacementWritesTheRow() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let first = statusArtifact(version: 1)
        let second = statusArtifact(version: 2)
        #expect(await manager.recordArtifact(first, in: session.id))

        rejectArtifactWrites(store, version: 2)
        #expect(await manager.recordArtifact(second, in: session.id) == false)
        dropArtifactRejection(store)
        // The row in memory already holds version 2; the store still holds version 1.
        #expect(await manager.recordArtifact(second, in: session.id))

        #expect(try storedArtifacts(store, sessionId: session.id) == [second.withID(first.id)])
    }

    @Test("a failed first write leaves a card that a republish replaced meanwhile")
    func failedFirstWriteKeepsTheReplacementThatLandedMeanwhile() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let first = statusArtifact(version: 1)
        let second = statusArtifact(version: 2)
        // Hold the first card's write while a republish replaces it in place.
        let initialWrite = AsyncGate()
        var held = false
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            }
        }
        let append = Task { @MainActor in await manager.recordArtifact(first, in: session.id) }
        await initialWrite.waitUntilEntered()
        let replace = Task { @MainActor in await manager.recordArtifact(second, in: session.id) }
        let deadline = ContinuousClock.now + .seconds(60)
        while artifactRows(session).first?.version != 2 {
            try #require(ContinuousClock.now < deadline, "the republish never replaced the held card")
            await Task.yield()
        }
        rejectArtifactWrites(store, version: 1)
        await initialWrite.release()

        #expect(await append.value == false)
        #expect(await replace.value)
        await runner.flushPersistence()

        let expected = second.withID(first.id)
        #expect(artifactRows(session) == [expected])
        #expect(try storedArtifacts(store, sessionId: session.id) == [expected])
    }

    @Test("a takeover while showVisualAid confirms the lease appends and persists nothing")
    func showVisualAidRefusesAfterTakeoverDuringConfirmation() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()
        manager.beforeLeaseReadForTesting = {
            try? store.seizeLease(sessionId: session.id, instanceId: "other", pid: Int64(getpid()),
                                  now: Int64(Date().timeIntervalSince1970))
        }

        #expect(await manager.showVisualAid(visual, in: session.id) == false)

        #expect(session.transcript.visualAid(id: visual.id) == nil)
        #expect(try storedVisualAids(store, sessionId: session.id).isEmpty)
    }

    @Test("answerVisualAid stores the answer once and refuses a second answer")
    func answerVisualAidStoresOnce() async throws {
        let (manager, session, store, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        let answer = ACPVisualAid.Answer.dismissed(at: Date(timeIntervalSince1970: 1))

        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id))
        #expect(session.transcript.visualAid(id: visual.id)?.answer == answer)
        #expect(try storedVisualAids(store, sessionId: session.id).first?.answer == answer)

        #expect(await manager.answerVisualAid(id: visual.id, answer: .dismissed(at: Date()), in: session.id) == false)
        #expect(session.transcript.visualAid(id: visual.id)?.answer == answer)
        // Dismissal sends no prompt to the agent.
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)
    }

    @Test("an answered visual has its prompt registered by the time answerVisualAid returns, so a following Stop finds the turn")
    func answerVisualAidRegistersThePromptBeforeReturning() async throws {
        let (manager, session, _, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))

        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id))

        #expect(runner.activePromptIDForTesting != nil || !session.queue.isEmpty)
    }

    @Test("raceWithTimeout returns true for work that finishes and false, without cancelling it, for work that does not")
    func raceWithTimeoutBoundsTheWait() async {
        #expect(await ACPSessionManager.raceWithTimeout({}, timeout: .seconds(30)))

        let gate = AsyncGate()
        var finished = false
        let started = ContinuousClock.now
        let result = await ACPSessionManager.raceWithTimeout({
            await gate.enterAndWait()
            finished = true
        }, timeout: .milliseconds(50))
        #expect(result == false)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(!finished)
        await gate.release()
        while !finished { await Task.yield() }
    }

    @Test("a visual answer cancelled while the lease is being confirmed sends nothing and is reverted")
    func cancelledVisualAnswerSendsNothingAfterTheLeaseCheck() async throws {
        let (manager, session, _, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        let leaseCheck = AsyncGate()
        manager.beforeLeaseConfirmationForTesting = { await leaseCheck.enterAndWait() }

        let answering = Task { @MainActor in await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id) }
        await leaseCheck.waitUntilEntered()
        answering.cancel()
        await leaseCheck.release()
        _ = await answering.value

        while session.transcript.visualAid(id: visual.id)?.answer != nil { await Task.yield() }
        #expect(session.visualAidSendStatus(for: visual.id).error == ACPVisualAidSendStatus.failureMessage)
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)
        #expect(session.queue.isEmpty)
    }

    @Test("a visual answer whose registration times out is reverted, returns false and never sends after the stall ends")
    func timedOutVisualAnswerIsInvalidated() async throws {
        let (manager, session, _, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        manager.visualAidPromptRegistrationWait = .milliseconds(50)
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        let leaseCheck = AsyncGate()
        manager.beforeLeaseConfirmationForTesting = { await leaseCheck.enterAndWait() }

        let sent = await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id)

        #expect(sent == false)
        #expect(session.transcript.visualAid(id: visual.id)?.answer == nil)
        #expect(session.visualAidSendStatus(for: visual.id).error == ACPVisualAidSendStatus.failureMessage)
        await leaseCheck.release()
        await manager.flushPersistence()
        for _ in 0..<50 { await Task.yield() }
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)
        #expect(session.queue.isEmpty)
    }

    @Test("a cancelled visual answer cannot commit and a committed one cannot be cancelled")
    func visualAnswerCancellationStateMachine() {
        let cancelFirst = VisualAidAnswerCancellation()
        #expect(cancelFirst.cancelIfNotCommitted())
        #expect(cancelFirst.commit() == false)
        #expect(cancelFirst.isCancelled)

        let commitFirst = VisualAidAnswerCancellation()
        #expect(commitFirst.commit())
        #expect(commitFirst.cancelIfNotCommitted() == false)
        #expect(commitFirst.commit())
        #expect(commitFirst.isCancelled == false)
    }

    @Test("sendPrompt that is no longer wanted after the lease check reports failure and sends nothing")
    func sendPromptHonoursIsStillWanted() async throws {
        let (manager, session, _, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        var results: [Bool] = []

        await manager.sendPrompt(for: session.id, text: "hi", attachments: [], isStillWanted: { false }) { results.append($0) }

        #expect(results == [false])
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)
        #expect(session.queue.isEmpty)
    }

    @Test("answerVisualAid reverts the answer and sends nothing when its row is not written")
    func answerVisualAidRevertsWhenTheWriteFails() async throws {
        let (manager, session, store, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        rejectVisualAidWrites(store)

        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id) == false)

        #expect(session.transcript.visualAid(id: visual.id)?.answer == nil)
        #expect(session.visualAidSendStatus(for: visual.id).error == ACPVisualAidSendStatus.failureMessage)
        #expect(try storedVisualAids(store, sessionId: session.id) == [visual])
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)
    }

    @Test("a failed first write removes the visual again, so the retry leaves exactly one card")
    func showVisualAidDropsTheCardWhenItsWriteFails() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()
        _ = session.visualAidForm(for: visual)
        rejectVisualAidWrites(store)

        #expect(await manager.showVisualAid(visual, in: session.id) == false)

        #expect(session.transcript.visualAid(id: visual.id) == nil)
        #expect(session.transcript.messages.isEmpty)
        #expect(try storedVisualAids(store, sessionId: session.id).isEmpty)

        dropVisualAidRejection(store)
        #expect(await manager.showVisualAid(visual, in: session.id))
        #expect(session.transcript.messages.count == 1)
        #expect(try storedVisualAids(store, sessionId: session.id) == [visual])
    }

    @Test("a failed visual write with rows behind it keeps every row at its own sequence, now and after the next append")
    func failedVisualWriteWithRowsBehindShiftsNothing() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        // Hold the visual's write while a notice lands behind it at index 1.
        let initialWrite = AsyncGate()
        var held = false
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            }
        }
        let show = Task { @MainActor in await manager.showVisualAid(visual, in: session.id) }
        await initialWrite.waitUntilEntered()
        runner.appendAndPersistSystemNotice("after the visual")
        // The visual stays unwritable, retry included. A system row at sequence 0 is rejected too: that
        // is where an implementation that shifted the notice down would have to rewrite it.
        rejectVisualAidWrites(store)
        rejectSystemWriteAtFirstIndex(store)
        await initialWrite.release()

        #expect(await show.value == false)
        await runner.flushPersistence()

        func assertStoredRowsMatchTranscript() throws {
            let messages = session.transcript.messages
            let stored = try store.loadMessages(sessionId: session.id)
            for row in stored {
                let index = Int(row.seq)
                #expect(messages.indices.contains(index))
                guard messages.indices.contains(index) else { continue }
                #expect(row.kind == messages[index].kind)
                #expect(try row.payload == ACPMessageCodec.encode(messages[index]))
            }
        }
        // The card stays as an unstored row and nothing behind it moves.
        #expect(session.transcript.visualAid(id: visual.id) == visual)
        #expect(session.transcript.messages.count == 2)
        #expect(try store.loadMessages(sessionId: session.id).map(\.seq) == [1])
        try assertStoredRowsMatchTranscript()

        runner.appendAndPersistSystemNotice("appended after the failure")
        await runner.flushPersistence()
        #expect(session.transcript.messages.count == 3)
        #expect(try store.loadMessages(sessionId: session.id).map(\.seq) == [1, 2])
        try assertStoredRowsMatchTranscript()
    }

    @Test("a card kept after its first write failed for good never takes an answer, even once persistence recovers")
    func keptCardWhoseFirstWriteFailedRefusesAnswers() async throws {
        let (manager, session, store, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        let initialWrite = AsyncGate()
        var held = false
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            }
        }
        let show = Task { @MainActor in await manager.showVisualAid(visual, in: session.id) }
        await initialWrite.waitUntilEntered()
        runner.appendAndPersistSystemNotice("after the visual")
        // Both the first write and its retry fail, and the notice behind the card keeps it in place.
        rejectVisualAidWrites(store)
        await initialWrite.release()
        #expect(await show.value == false)
        await runner.flushPersistence()
        #expect(session.transcript.visualAid(id: visual.id) == visual)

        dropVisualAidRejection(store)
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id) == false)

        await runner.flushPersistence()
        #expect(session.transcript.visualAid(id: visual.id)?.answer == nil)
        #expect(try storedVisualAids(store, sessionId: session.id).isEmpty)
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)
    }

    @Test("a visual whose first write fails once is written again when rows were appended behind it")
    func failedVisualWriteWithRowsBehindIsRetriedOnce() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        let initialWrite = AsyncGate()
        var held = false
        var flushes = 0
        var lifted = false
        runner.onPersistenceFlushForTesting = { flushes += 1 }
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            } else if flushes >= 2, !lifted {
                // Every awaited write flushes after enqueueing, so a write that starts after the second
                // flush is the retry; the rejection is lifted exactly there.
                lifted = true
                self.dropVisualAidRejection(store)
            }
        }
        let show = Task { @MainActor in await manager.showVisualAid(visual, in: session.id) }
        await initialWrite.waitUntilEntered()
        runner.appendAndPersistSystemNotice("after the visual")
        rejectVisualAidWrites(store)
        await initialWrite.release()

        #expect(await show.value)

        #expect(flushes == 2, "one attempt and one retry")
        #expect(lifted)
        #expect(session.transcript.visualAid(id: visual.id) == visual)
        #expect(try storedVisualAids(store, sessionId: session.id) == [visual])
        let stored = try store.loadMessages(sessionId: session.id)
        #expect(stored.map(\.seq) == [0, 1])
        #expect(try stored.map(\.payload) == session.transcript.messages.map { try ACPMessageCodec.encode($0) })
    }

    @Test("an answer is not confirmed by the visual's own earlier write of the same row")
    func answerWriteIgnoresTheEarlierWriteOfTheSameRow() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        // `answerVisualAid` now waits for the card's first write, so this ordering is only reachable
        // at the runner: hold the visual's own write in the queue while its row is already replaced.
        let initialWrite = AsyncGate()
        var held = false
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            }
        }
        let show = Task { @MainActor in await manager.showVisualAid(visual, in: session.id) }
        await initialWrite.waitUntilEntered()
        var answered = visual
        answered.answer = .answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        let replacing = Task { @MainActor in await runner.replaceAndPersistVisualAidAwaitingResult(answered) }
        #expect(await awaitCondition { session.transcript.visualAid(id: visual.id)?.answer == answered.answer })
        // The visual's own write may land; the answer's write must fail.
        rejectVisualAidWrites(store, answeredOnly: true)
        await initialWrite.release()

        #expect(await show.value)
        #expect(await replacing.value == false)
        #expect(try storedVisualAids(store, sessionId: session.id) == [visual])
    }

    @Test("an answer issued while the card's first write fails is refused, and sends nothing")
    func answerDuringAFailingFirstWriteIsRefused() async throws {
        let (manager, session, store, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        let initialWrite = AsyncGate()
        var held = false
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            }
        }
        let show = Task { @MainActor in await manager.showVisualAid(visual, in: session.id) }
        await initialWrite.waitUntilEntered()
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        let answering = Task { @MainActor in await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id) }
        // Only the answered payload may land, and the card's own write is rejected.
        rejectVisualAidWrites(store, unansweredOnly: true)
        await initialWrite.release()

        #expect(await show.value == false)
        #expect(await answering.value == false)
        await runner.flushPersistence()
        #expect(session.transcript.visualAid(id: visual.id) == nil)
        #expect(try storedVisualAids(store, sessionId: session.id).isEmpty)
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)
    }

    @Test("an answer issued while the card's first write is held is stored once that write lands")
    func answerWaitsForTheFirstWrite() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        let initialWrite = AsyncGate()
        var held = false
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            }
        }
        let show = Task { @MainActor in await manager.showVisualAid(visual, in: session.id) }
        await initialWrite.waitUntilEntered()
        let answer = ACPVisualAid.Answer.dismissed(at: Date(timeIntervalSince1970: 1))
        // Both answers must be waiting before the first write lands; resumption order is unspecified.
        let answering = Task { @MainActor in await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id) }
        #expect(await awaitCondition { runner.visualAidFirstWriteWaiterCountForTesting(id: visual.id) == 1 })
        let otherAnswer = ACPVisualAid.Answer.dismissed(at: Date(timeIntervalSince1970: 2))
        let second = Task { @MainActor in await manager.answerVisualAid(id: visual.id, answer: otherAnswer, in: session.id) }
        #expect(await awaitCondition { runner.visualAidFirstWriteWaiterCountForTesting(id: visual.id) == 2 })
        #expect(!manager.isIdleForProjectRebinding)
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        await initialWrite.release()

        #expect(await show.value)
        let firstSucceeded = await answering.value
        let secondSucceeded = await second.value
        #expect(firstSucceeded != secondSucceeded)
        let winningAnswer = firstSucceeded ? answer : otherAnswer
        #expect(session.transcript.visualAid(id: visual.id)?.answer == winningAnswer)
        #expect(try storedVisualAids(store, sessionId: session.id).first?.answer == winningAnswer)
        #expect(await awaitCondition { readiness == true })
    }

    @Test("an answer cancelled while the card's first write is held stores nothing, sends nothing and leaves the card answerable")
    func cancelledAnswerDuringTheFirstWriteMutatesNothing() async throws {
        let (manager, session, store, client) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        let initialWrite = AsyncGate()
        var held = false
        runner.beforePersistenceForTesting = {
            if !held {
                held = true
                await initialWrite.enterAndWait()
            }
        }
        let show = Task { @MainActor in await manager.showVisualAid(visual, in: session.id) }
        await initialWrite.waitUntilEntered()
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        let answering = Task { @MainActor in await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id) }
        answering.cancel()
        await initialWrite.release()

        #expect(await show.value)
        #expect(await answering.value == false)
        await runner.flushPersistence()
        #expect(session.transcript.visualAid(id: visual.id)?.answer == nil)
        #expect(session.visualAidSendStatus(for: visual.id).error == nil)
        #expect(try storedVisualAids(store, sessionId: session.id) == [visual])
        #expect(client.sent.filter { $0.method == "session/prompt" }.isEmpty)

        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id))
        #expect(session.transcript.visualAid(id: visual.id)?.answer == answer)
    }

    @Test("rollBackVisualAidAnswer clears only the answer it was given, confirms the row and records the failure on the session")
    func rollBackVisualAidAnswerClearsMatchingAnswer() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        let answer = ACPVisualAid.Answer.dismissed(at: Date(timeIntervalSince1970: 1))
        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id))

        await manager.rollBackVisualAidAnswer(id: visual.id, answer: .dismissed(at: Date(timeIntervalSince1970: 2)), in: session.id)
        #expect(session.transcript.visualAid(id: visual.id)?.answer == answer)
        #expect(session.visualAidSendStatus(for: visual.id).error == nil)

        let runner = try #require(manager.runners[session.id])
        let write = AsyncGate()
        runner.beforePersistenceForTesting = { await write.enterAndWait() }
        let rollback = Task { await manager.rollBackVisualAidAnswer(id: visual.id, answer: answer, in: session.id) }
        await write.waitUntilEntered()
        #expect(!manager.isIdleForProjectRebinding)
        var readiness: Bool?
        let subscription = manager.projectRebindingReadiness.sink { readiness = $0 }
        defer { subscription.cancel() }
        #expect(await awaitCondition(within: .seconds(1)) { readiness == false })
        runner.beforePersistenceForTesting = nil
        await write.release()
        await rollback.value
        #expect(await awaitCondition { readiness == true })
        #expect(session.transcript.visualAid(id: visual.id)?.answer == nil)
        #expect(session.visualAidSendStatus(for: visual.id).error == ACPVisualAidSendStatus.failureMessage)
        #expect(try storedVisualAids(store, sessionId: session.id).first?.answer == nil)

        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id))
        #expect(session.visualAidSendStatus(for: visual.id).error == nil)
    }

    @Test("a rollback whose row cannot be stored tells the user a reload may show the question answered")
    func rollBackVisualAidAnswerReportsAnUnsavedRevert() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id))
        rejectVisualAidWrites(store, unansweredOnly: true)

        await manager.rollBackVisualAidAnswer(id: visual.id, answer: answer, in: session.id)

        #expect(session.transcript.visualAid(id: visual.id)?.answer == nil)
        #expect(session.visualAidSendStatus(for: visual.id).error == ACPVisualAidSendStatus.unsavedMessage)
        // The accepted gap: the store still holds the answered row.
        #expect(try storedVisualAids(store, sessionId: session.id).first?.answer == answer)
    }

    @Test("a rollback write that fails once is retried and reports the ordinary failure when the retry lands")
    func rollBackVisualAidAnswerRetriesOnce() async throws {
        let (manager, session, store, _) = try await attachedVisualAidManager()
        defer { manager.shutdownBackgroundTasks() }
        let runner = try #require(manager.runners[session.id])
        let visual = questionVisual()
        #expect(await manager.showVisualAid(visual, in: session.id))
        let answer = ACPVisualAid.Answer.answered(selectedOptionIds: ["a"], note: nil, at: Date(timeIntervalSince1970: 1))
        #expect(await manager.answerVisualAid(id: visual.id, answer: answer, in: session.id))
        rejectVisualAidWrites(store, unansweredOnly: true)
        // Every write attempt flushes the queue after enqueueing, and queued writes run only once that
        // flush is waiting. So a write that starts after the second flush belongs to the retry, and the
        // rejection is lifted exactly there.
        var flushes = 0
        var lifted = false
        runner.onPersistenceFlushForTesting = { flushes += 1 }
        runner.beforePersistenceForTesting = {
            if flushes >= 2, !lifted {
                lifted = true
                self.dropVisualAidRejection(store)
            }
        }

        await manager.rollBackVisualAidAnswer(id: visual.id, answer: answer, in: session.id)

        #expect(flushes == 2, "one attempt and one retry")
        #expect(lifted)
        #expect(session.visualAidSendStatus(for: visual.id).error == ACPVisualAidSendStatus.failureMessage)
        #expect(try storedVisualAids(store, sessionId: session.id).first?.answer == nil)
    }
}
