import Foundation
import Synchronization
import Testing
@testable import Alas

@MainActor
@Suite("ACPSessionManager remote restore")
struct ACPSessionManagerRemoteRestoreTests {
    @Test(arguments: [false, true])
    func opaqueBrokerContextBlocksRemoteAuthorityBeforeTakeover(alreadyWriter: Bool) async throws {
        let endpoint = ReplicaEndpoint()
        let calls = Mutex<[String]>([])
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) { method, data in
            calls.withLock { $0.append(method) }
            return try await endpoint.request(method, data)
        }
        let (manager, store, client, session) = try await fixture(origin: .alasCreated, remoteCoordinator: coordinator)
        defer { manager.shutdownBackgroundTasks()
        coordinator.shutdown() }
        await manager.flushAllPersistence()
        if alreadyWriter {
            #expect(await manager.acquireWriterLease(sessionId: session.id))
            #expect(await coordinator.flush(sessionId: session.id))
            coordinator.stopPublishing(sessionId: session.id)
        }
        calls.withLock { $0.removeAll() }
        try store.db.exec("UPDATE sessions SET acp_broker_id = 'raw', acp_broker_generation = 7, acp_broker_wire_context = ? WHERE id = ?",
            bindings: [" {future context} ", session.id])
        await manager.attach(to: session.id, freshlyCreated: false)
        await manager.restartConnection(to: session.id)
        #expect(await manager.acquireWriterLease(sessionId: session.id) == false)
        #expect(await manager.takeOver(sessionId: session.id) == false)
        #expect(calls.withLock { $0 }.isEmpty)
        #expect(client.sent.isEmpty)
        #expect(try store.loadSession(id: session.id)?.acpBrokerWireContextJSON == " {future context} ")
        #expect(try store.loadSession(id: session.id)?.remoteSessionId == "remote-id")
    }

    @Test func takeoverRevalidatesContextAfterLosingTheWriterLease() async throws {
        let endpoint = ReplicaEndpoint()
        let calls = Mutex<[String]>([])
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) { method, data in
            calls.withLock { $0.append(method) }
            return try await endpoint.request(method, data)
        }
        let (manager, store, client, session) = try await fixture(origin: .alasCreated, instanceId: "A", remoteCoordinator: coordinator)
        defer { manager.shutdownBackgroundTasks()
        coordinator.shutdown() }
        #expect(await manager.acquireWriterLease(sessionId: session.id))
        manager.beforeLeaseReadForTesting = {
            manager.beforeLeaseReadForTesting = nil
            try? store.db.exec("UPDATE sessions SET acp_broker_id = 'raw', acp_broker_generation = 7, acp_broker_wire_context = ? WHERE id = ?",
                bindings: [" {future context} ", session.id])
            _ = try? store.seizeLease(sessionId: session.id, instanceId: "B", pid: Int64(getpid()), now: Int64(Date().timeIntervalSince1970))
        }
        calls.withLock { $0.removeAll() }
        #expect(await manager.takeOver(sessionId: session.id) == false)
        #expect(!calls.withLock { $0 }.contains("lease/seize"))
        #expect(!calls.withLock { $0 }.contains("proc/kill"))
        #expect(client.sent.isEmpty)
        #expect(try store.loadSession(id: session.id)?.acpBrokerWireContextJSON == " {future context} ")
    }

    @Test("loaded sessions refresh advertised provider state")
    func loadedSessionRefreshesProviders() async throws {
        let (manager, _, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: false, providers: true)
        scriptSessionResult(client, method: "session/load", sessionId: "remote-id")
        client.script(method: "providers/list") { _ in
            try JSONEncoder().encode(ACPProvidersListResult(providers: [.init(
                providerId: "claude",
                name: "Enterprise Gateway",
                supported: ["anthropic"],
                required: true,
                current: .init(apiType: "anthropic", baseUrl: "https://gateway.example")
            )]))
        }

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method) == ["initialize", "session/load", "providers/list"])
        #expect(session.availableProviders.first?.name == "Enterprise Gateway")
        #expect(session.currentProviderDisplayName == nil)
        await manager.detach(sessionId: session.id)
    }

    @Test("Alas-owned sessions use resume when advertised")
    func localSessionUsesResume() async throws {
        let (manager, store, client, session) = try await fixture(origin: .alasCreated)
        scriptInitialize(client, canLoad: true, canResume: true)
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method).contains("session/resume"))
        #expect(!client.sent.map(\.method).contains("session/load"))
        #expect(!client.sent.map(\.method).contains("session/new"))
        #expect(session.agentState == .ready)
        #expect(try store.loadSession(id: session.id)?.remoteSessionId == "remote-id")
        await manager.detach(sessionId: session.id)
    }

    @Test("Alas-owned resume suppresses helper stdout replay when locally hydrated")
    func localSessionResumeSuppressesHydratedHelperReplay() async throws {
        let persistedToolCall = ACPMessage.toolCall(.init(
            toolCallId: "tool-1",
            title: "Read file",
            kind: "read",
            status: "completed",
            content: "done"
        ))
        let (manager, store, client, session) = try await fixture(
            origin: .alasCreated,
            localMessage: persistedToolCall
        )
        scriptInitialize(client, canLoad: true, canResume: true)
        client.scriptAsync(method: "session/resume") { _ in
            client.emit(.init(sessionId: "remote-id", update: .toolCall(.init(
                toolCallId: "tool-1",
                title: "Read file",
                kind: "read",
                status: "completed",
                content: [.content(.text("done"))],
                locations: nil,
                rawInput: nil,
                rawOutput: nil
            ))))
            return Data("{}".utf8)
        }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(client.sent.map(\.method).contains("session/resume"))
        #expect(client.yieldedUpdateCount == 1)
        #expect(session.transcript.messages.count == 1)
        #expect(try store.messageCount(sessionId: session.id) == 1)

        client.emit(.init(sessionId: "remote-id", update: .agentMessageChunk(.text("live follow-up"))))
        try await waitUntil { session.transcript.messages.count == 2 }
        await manager.detach(sessionId: session.id)
    }

    @Test("Alas-owned sessions recover locally when resume fails")
    func localSessionResumeFailureRecoversWithNewSession() async throws {
        let (manager, store, client, session) = try await fixture(
            origin: .alasCreated,
            localMessage: .user(id: UUID(), text: "persisted context", attachments: [])
        )
        scriptInitialize(client, canLoad: true, canResume: true)
        client.script(method: "session/resume") { _ in
            throw JSONRPCError(code: -32000, message: "session expired", data: nil)
        }
        scriptSessionResult(client, method: "session/new", sessionId: "remote-new")
        client.script(method: "session/prompt") { _ in Data("null".utf8) }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)
        try await waitUntil {
            client.sent.map(\.method).contains("session/prompt")
                && session.contextRecoveryStatus == .restored
        }

        #expect(client.sent.map(\.method) == ["initialize", "session/resume", "session/new", "session/prompt"])
        #expect(session.agentState == .ready)
        #expect(session.remoteSessionId == "remote-new")
        // Recovery marks the session restored before its queued
        // `contextRecoveryPending` write lands; wait for it before reading.
        await manager.flushAllPersistence()
        #expect(try store.loadSession(id: session.id)?.remoteSessionId == "remote-new")
        #expect(try store.loadSession(id: session.id)?.contextRecoveryPending == false)
        await manager.detach(sessionId: session.id)
    }

    @Test("a session another process holds fails without a resume or a new session", arguments: [
        (ACPSessionOrigin.alasCreated, "session/resume"),
        (.agentImported, "session/load"),
    ])
    func heldSessionDoesNotFallBack(origin: ACPSessionOrigin, method: String) async throws {
        let (manager, _, client, session) = try await fixture(origin: origin)
        scriptInitialize(client, canLoad: true, canResume: true)
        for refused in ["session/load", "session/resume"] {
            client.script(method: refused) { _ in
                throw JSONRPCError(
                    code: -32600,
                    message: "This Codex session is in use by another Codex client. Close the session there or quit that client, then try again.",
                    data: AnyCodable(["reason": "thread_active_writer", "threadId": "remote-id"]))
            }
        }

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method) == ["initialize", method])
        #expect(session.heldElsewhere?.message.hasPrefix("This Codex session is in use") == true)
        guard case .failed = session.agentState else {
            Issue.record("expected a failed attach, got \(session.agentState)")
            return
        }
        await manager.detach(sessionId: session.id)
    }

    @Test("a held session is followed read-only with _session/read, and an invalid cursor replays into a new view")
    func heldSessionIsFollowed() async throws {
        let attach = ACPMockClient()
        let first = ACPMockClient()
        let second = ACPMockClient()
        let initialize = Data(#"""
        {"protocolVersion":1,"agentCapabilities":{"loadSession":true},"authMethods":[],"_meta":{"sessionRead":{"supported":true}}}
        """#.utf8)
        attach.script(method: "initialize") { _ in initialize }
        attach.script(method: "session/load") { _ in
            throw JSONRPCError(code: -32600, message: "In use by the Codex app.",
                               data: AnyCodable(["reason": "thread_active_writer"]))
        }
        var firstReads = 0
        first.script(method: "initialize") { _ in initialize }
        first.scriptAsync(method: "_session/read") { _ in
            firstReads += 1
            guard firstReads == 1 else {
                throw ACPClientError.jsonrpc(JSONRPCError(
                    code: -32602, message: "Invalid params", data: AnyCodable(["reason": "invalid_cursor"])))
            }
            first.emit(.init(sessionId: "remote-id", update: .agentMessageChunk(.text("Before the rewind"))))
            return Data(#"{"cursorId":"c1"}"#.utf8)
        }
        var secondReads = 0
        second.script(method: "initialize") { _ in initialize }
        second.scriptAsync(method: "_session/read") { _ in
            secondReads += 1
            if secondReads == 1 {
                second.emit(.init(sessionId: "remote-id", update: .agentMessageChunk(.text("After the rewind"))))
            }
            return Data(#"{"cursorId":"c2"}"#.utf8)
        }
        var clients = [attach, first, second]
        let (manager, _, _, session) = try await fixture(origin: .agentImported, connectionFactory: { _, _, _ in
            ACPConnection(client: clients.isEmpty ? ACPMockClient() : clients.removeFirst())
        })
        manager.followerPollInterval = .milliseconds(10)

        await manager.attach(to: session.id, freshlyCreated: false)
        try await waitUntil {
            guard secondReads >= 2, let view = session.followedView, view.transcript.messages.count == 1,
                  case .agent(_, _, let text) = view.transcript.messages[0] else { return false }
            return text.value == "After the rewind"
        }

        #expect(session.transcript.messages.isEmpty)
        #expect(!attach.sent.map(\.method).contains("_session/read"))
        await manager.detach(sessionId: session.id)
        #expect(session.followedView == nil)
    }

    @Test("stopping a follow shuts its connection down while a read is still unanswered")
    func stoppingAFollowShutsDownAWedgedRead() async throws {
        let attach = ACPMockClient()
        let follower = ACPMockClient()
        let initialize = Data(#"""
        {"protocolVersion":1,"agentCapabilities":{"loadSession":true},"authMethods":[],"_meta":{"sessionRead":{"supported":true}}}
        """#.utf8)
        attach.script(method: "initialize") { _ in initialize }
        attach.script(method: "session/load") { _ in
            throw JSONRPCError(code: -32600, message: "In use by the Codex app.",
                               data: AnyCodable(["reason": "thread_active_writer"]))
        }
        follower.script(method: "initialize") { _ in initialize }
        // Like a stdio request, the read is not cancellable: only a shutdown ends it.
        final class Unanswered: @unchecked Sendable { var continuation: CheckedContinuation<Void, Never>? }
        let unanswered = Unanswered()
        follower.scriptAsync(method: "_session/read") { _ in
            await withCheckedContinuation { unanswered.continuation = $0 }
            return Data("{}".utf8)
        }
        var clients = [attach, follower]
        let (manager, _, _, session) = try await fixture(origin: .agentImported, connectionFactory: { _, _, _ in
            ACPConnection(client: clients.isEmpty ? ACPMockClient() : clients.removeFirst())
        })

        await manager.attach(to: session.id, freshlyCreated: false)
        try await waitUntil { follower.sent.map(\.method).contains("_session/read") }
        await manager.detach(sessionId: session.id)

        try await waitUntil { follower.shutdownCount > 0 }
        unanswered.continuation?.resume()
    }

    @Test("imported sessions prefer strict load so history can replay")
    func importedSessionUsesLoad() async throws {
        let (manager, store, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: true)
        scriptSessionResult(client, method: "session/load", sessionId: "remote-id")

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method).contains("session/load"))
        #expect(!client.sent.map(\.method).contains("session/resume"))
        #expect(session.agentState == .ready)
        await manager.detach(sessionId: session.id)
        #expect(try store.loadSession(id: session.id)?.origin == .agentImported)
    }

    @Test("imported sessions resume the same remote session when strict load fails")
    func importedSessionResumesWhenLoadFails() async throws {
        let (manager, _, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: true)
        client.script(method: "session/load") { _ in
            throw JSONRPCError(code: -32603, message: "Internal error", data: nil)
        }
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method) == ["initialize", "session/load", "session/resume"])
        #expect(session.agentState == .ready)
        #expect(session.remoteSessionId == "remote-id")
        #expect(session.contextRestoreWarning?.canSendTranscript == false)
        #expect(session.contextRestoreWarning?.message.contains("remain in the agent") == true)
        await manager.detach(sessionId: session.id)
    }

    @Test("imported sessions retry a durably completed load before resuming")
    func importedSessionRetriesDurableLoadCompletion() async throws {
        let (manager, _, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: true)
        var loadAttempts = 0
        client.script(method: "session/load") { _ in
            loadAttempts += 1
            if loadAttempts == 1 {
                throw ACPBrokerDurableCompletionReplayError(
                    outcome: .init(result: .object(["sessionId": .string("remote-id")]), error: nil),
                    underlying: JSONRPCError(code: -32603, message: "Replay failed", data: nil)
                )
            }
            return Data("{}".utf8)
        }

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method) == ["initialize", "session/load", "session/load"])
        #expect(session.agentState == .ready)
        await manager.detach(sessionId: session.id)
    }

    @Test("strict load fallback keeps hydrated replay suppressed through resume")
    func importedSessionLoadFallbackSuppressesResumeReplay() async throws {
        let persistedToolCall = ACPMessage.toolCall(.init(
            toolCallId: "tool-1",
            title: "Read file",
            kind: "read",
            status: "completed",
            content: "done"
        ))
        let (manager, store, client, session) = try await fixture(
            origin: .agentImported,
            localMessage: persistedToolCall
        )
        scriptInitialize(client, canLoad: true, canResume: true)
        client.script(method: "session/load") { _ in
            throw JSONRPCError(code: -32603, message: "Internal error", data: nil)
        }
        client.scriptAsync(method: "session/resume") { _ in
            client.emit(.init(sessionId: "remote-id", update: .toolCall(.init(
                toolCallId: "tool-1",
                title: "Read file",
                kind: "read",
                status: "completed",
                content: [.content(.text("done"))],
                locations: nil,
                rawInput: nil,
                rawOutput: nil
            ))))
            return Data("{}".utf8)
        }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(client.sent.map(\.method) == ["initialize", "session/load", "session/resume"])
        #expect(session.transcript.messages.count == 1)
        #expect(try store.messageCount(sessionId: session.id) == 1)
        await manager.detach(sessionId: session.id)
    }

    @Test("strict load fallback discards partial load replay before resume")
    func importedSessionLoadFallbackDiscardsPartialLoadReplay() async throws {
        let (manager, store, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: true)
        client.scriptAsync(method: "session/load") { _ in
            client.emit(.init(
                sessionId: "remote-id",
                update: .agentMessageChunk(.text("partial failed load"))
            ))
            throw JSONRPCError(code: -32603, message: "Internal error", data: nil)
        }
        client.scriptAsync(method: "session/resume") { _ in
            client.emit(.init(
                sessionId: "remote-id",
                update: .agentMessageChunk(.text("resumed history"))
            ))
            return Data("{}".utf8)
        }

        await manager.attach(to: session.id, freshlyCreated: false)
        try await waitUntil { session.transcript.messages.count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(client.sent.map(\.method) == ["initialize", "session/load", "session/resume"])
        #expect(session.transcript.messages.count == 1)
        #expect(try store.messageCount(sessionId: session.id) == 1)
        guard case .agent(_, _, let text) = session.transcript.messages[0] else {
            Issue.record("Expected resumed history")
            return
        }
        #expect(text.value == "resumed history")
        await manager.detach(sessionId: session.id)
    }

    enum LoadAfterReplayEnd: CaseIterable {
        case succeeds
        case failsLater
        /// The error arrives while the end event may still be queued.
        case failsAtOnce
    }

    @Test("a strict load shows its history at the replay's end, before the session is ready, and keeps it",
          arguments: LoadAfterReplayEnd.allCases)
    func strictLoadShowsHistoryAtReplayEnd(outcome: LoadAfterReplayEnd) async throws {
        let (manager, store, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: true, loadReplayEnd: true)
        let gate = LoadResponseGate()
        client.scriptAsync(method: "session/load") { request in
            let loadID = (request.params as? ACPSessionLoadParams)?.meta?.loadReplayEnd?.id
            client.emit(.init(sessionId: "remote-id", update: .agentMessageChunk(.text("restored history"))))
            client.emit(.init(sessionId: "remote-id", update: .loadReplayEnd(id: loadID)))
            if outcome != .failsAtOnce { await gate.wait() }
            if outcome != .succeeds {
                throw JSONRPCError(code: -32603, message: "Claude Code process exited", data: nil)
            }
            return try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote-id", availableModels: [], availableModes: [],
                currentModel: nil, currentMode: nil, promptSuggestions: []))
        }
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        let attaching = Task { await manager.attach(to: session.id, freshlyCreated: false) }
        if outcome != .failsAtOnce {
            try await waitUntil { session.transcript.messages.count == 1 }
            #expect(manager.runners[session.id] == nil)
            #expect(session.agentState != .ready)
        }

        await gate.open()
        await attaching.value
        await manager.flushAllPersistence()

        #expect(manager.runners[session.id] != nil)
        #expect(client.sent.map(\.method)
            == ["initialize", "session/load"] + (outcome == .succeeds ? [] : ["session/resume"]))
        #expect(session.contextRestoreWarning == nil)
        #expect(session.transcript.messages.count == 1)
        #expect(try store.messageCount(sessionId: session.id) == 1)
        guard case .agent(_, _, let text) = session.transcript.messages.first else {
            Issue.record("Expected the restored history")
            return
        }
        #expect(text.value == "restored history")
        await manager.detach(sessionId: session.id)
    }

    @Test("a strict load without its own replay end shows its history only once it succeeds",
          arguments: [false, true])
    func strictLoadWithoutReplayEnd(loadFails: Bool) async throws {
        let (manager, store, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: true, loadReplayEnd: true)
        client.scriptAsync(method: "session/load") { _ in
            client.emit(.init(sessionId: "remote-id", update: .agentMessageChunk(.text("replayed history"))))
            // The end of another load, redelivered.
            client.emit(.init(sessionId: "remote-id", update: .loadReplayEnd(id: "earlier-load")))
            if loadFails {
                throw JSONRPCError(code: -32603, message: "Internal error", data: nil)
            }
            return try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote-id", availableModels: [], availableModes: [],
                currentModel: nil, currentMode: nil, promptSuggestions: []))
        }
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        await manager.attach(to: session.id, freshlyCreated: false)
        await manager.flushAllPersistence()

        #expect(manager.runners[session.id] != nil)
        #expect(session.transcript.messages.count == (loadFails ? 0 : 1))
        #expect(try store.messageCount(sessionId: session.id) == (loadFails ? 0 : 1))
        await manager.detach(sessionId: session.id)
    }

    @Test("imported sessions resume after their history has been persisted locally")
    func importedSessionWithLocalHistoryUsesResume() async throws {
        let (manager, store, client, session) = try await fixture(
            origin: .agentImported,
            localMessage: .agent(id: UUID(), StreamingText("persisted history"))
        )
        scriptInitialize(client, canLoad: true, canResume: true)
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method).contains("session/resume"))
        #expect(!client.sent.map(\.method).contains("session/load"))
        #expect(try store.messageCount(sessionId: session.id) == 1)
        await manager.detach(sessionId: session.id)
    }

    @Test("load-only imports suppress replay after history has been persisted locally")
    func loadOnlyImportSuppressesPersistedHistoryReplay() async throws {
        let (manager, store, client, session) = try await fixture(
            origin: .agentImported,
            localMessage: .agent(id: UUID(), StreamingText("persisted history"))
        )
        scriptInitialize(client, canLoad: true, canResume: false)
        client.scriptAsync(method: "session/load") { _ in
            client.emit(.init(
                sessionId: "remote-id",
                update: .agentMessageChunk(.text("persisted history"))
            ))
            return try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote-id",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(client.sent.map(\.method).contains("session/load"))
        #expect(try store.messageCount(sessionId: session.id) == 1)
        #expect(session.transcript.messages.count == 1)
        await manager.detach(sessionId: session.id)
    }

    @Test("resume-only imports stay connected and disclose unavailable local history")
    func importedSessionUsesResumeWithDisclosure() async throws {
        let (manager, _, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: false, canResume: true)
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(session.agentState == .ready)
        #expect(session.contextRestoreWarning?.canSendTranscript == false)
        #expect(session.contextRestoreWarning?.message.contains("remain in the agent") == true)
        await manager.detach(sessionId: session.id)
    }

    @Test("failed imports never fall back to a new unrelated session")
    func failedImportDoesNotCreateSession() async throws {
        let (manager, _, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: true, canResume: false)

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method).contains("session/load"))
        #expect(!client.sent.map(\.method).contains("session/new"))
        if case .failed = session.agentState {
            // Expected.
        } else {
            Issue.record("Imported session should remain failed when its remote load fails")
        }
        #expect(session.remoteSessionId == "remote-id")
    }

    @Test("imports without load or resume fail without issuing a lifecycle request")
    func unsupportedImportDoesNotCreateSession() async throws {
        let (manager, _, client, session) = try await fixture(origin: .agentImported)
        scriptInitialize(client, canLoad: false, canResume: false)

        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(client.sent.map(\.method) == ["initialize"])
        #expect(!client.sent.map(\.method).contains("session/new"))
        if case .failed = session.agentState {
            // Expected.
        } else {
            Issue.record("Unsupported imported session should surface a failed state")
        }
    }

    @Test("a foreign SSH mirror takes over and continues the same conversation with a persisted prompt reply", arguments: [ACPSessionOrigin.agentImported, .alasCreated])
    func sshMirrorTakeoverLoadsAndPromptsExistingConversation(origin: ACPSessionOrigin) async throws {
        let endpoint = ReplicaEndpoint()
        let coordinatorA = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) { method, data in
            try await endpoint.request(method, data)
        }
        let coordinatorB = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-b", instanceId: "B")) { method, data in
            try await endpoint.request(method, data)
        }
        let (a, _, clientA, sessionA) = try await fixture(
            origin: origin,
            localMessage: .agent(id: UUID(), StreamingText("Earlier reply")),
            localId: UUID().uuidString,
            instanceId: "A",
            remoteCoordinator: coordinatorA
        )
        let (b, storeB, clientB, sessionB) = try await fixture(
            origin: origin,
            localId: UUID().uuidString,
            instanceId: "B",
            remoteCoordinator: coordinatorB
        )
        defer {
            a.shutdownBackgroundTasks()
            b.shutdownBackgroundTasks()
        }
        for client in [clientA, clientB] {
            scriptInitialize(client, canLoad: true, canResume: true)
            scriptSessionResult(client, method: "session/load", sessionId: "remote-id")
        }
        clientA.script(method: "session/resume") { _ in Data("{}".utf8) }
        clientB.scriptAsync(method: "session/prompt") { request in
            let params = try #require(request.params as? ACPSessionPromptParams)
            #expect(params.sessionId == "remote-id")
            #expect(params.prompt.contains { block in
                if case .text("Continue from the other Mac") = block { return true }
                return false
            })
            clientB.emit(.init(sessionId: "remote-id", update: .agentMessageChunk(.text("Continued on Mac B"))))
            return Data(#"{"stopReason":"end_turn"}"#.utf8)
        }

        await a.hydrateIfNeeded(id: sessionA.id)
        await a.attach(to: sessionA.id, freshlyCreated: false)
        try #require(sessionA.agentState == .ready)
        await a.flushAllPersistence()
        await coordinatorA.flush(sessionId: sessionA.id)
        await b.hydrateIfNeeded(id: sessionB.id)
        await b.attach(to: sessionB.id, freshlyCreated: false)
        try #require(b.isMirror(sessionId: sessionB.id))
        #expect(a.isWriter(for: sessionA.id))
        #expect(clientB.sent.isEmpty)
        try await waitUntil { sessionB.transcript.messages.count == 1 }

        try #require(await b.takeOver(sessionId: sessionB.id))
        _ = await a.heartbeatTick(sessionId: sessionA.id)
        try await waitUntil { sessionB.agentState == .ready }
        #expect(b.isWriter(for: sessionB.id))
        #expect(!b.isMirror(sessionId: sessionB.id))
        #expect(!a.isWriter(for: sessionA.id))
        #expect(a.isMirror(sessionId: sessionA.id))
        #expect(clientB.sent.contains { $0.method == "session/load" })
        #expect(!clientB.sent.contains { $0.method == "session/new" })

        var promptSucceeded: Bool?
        await b.sendPrompt(for: sessionB.id, text: "Continue from the other Mac", attachments: []) {
            promptSucceeded = $0
        }
        try await waitUntil {
            promptSucceeded == true && sessionB.agentState == .ready
                && sessionB.transcript.messages.count == 3
        }
        await b.flushAllPersistence()

        let expected: [ACPMessageWire] = [
            .agent(messageId: nil, text: "Earlier reply", phase: nil, metadata: nil),
            .user(messageId: nil, text: "Continue from the other Mac", attachments: [], delegatedSource: nil),
            .agent(messageId: nil, text: "Continued on Mac B", phase: nil, metadata: nil)
        ]
        let transcript = try sessionB.transcript.messages.map {
            try ACPMessageWire.decode(kind: $0.kind, payload: ACPMessageCodec.encode($0))
        }
        let persisted = try storeB.loadMessages(sessionId: sessionB.id).map {
            try ACPMessageWire.decode(kind: $0.kind, payload: $0.payload)
        }
        #expect(transcript == expected)
        #expect(persisted == expected)
        #expect(try storeB.loadSession(id: sessionB.id)?.remoteSessionId == "remote-id")
        #expect(!clientB.sent.contains { $0.method == "session/new" })
        #expect(b.isWriter(for: sessionB.id))
        #expect(a.isMirror(sessionId: sessionA.id))
        await a.detach(sessionId: sessionA.id)
        await b.detach(sessionId: sessionB.id)
    }

    @Test("SSH context recovery creates a distinct fenced conversation and retains the original history", arguments: [false, true])
    func sshContextRecoveryPreservesOriginalConversation(canResume: Bool) async throws {
        let original = ReplicaEndpoint(recordId: "original"), recovered = ReplicaEndpoint(recordId: "recovered")
        let request: ACPRemoteSessionCoordinator.Request = { method, data in
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            let key = object["key"] as? [String: Any]
            let fence = object["fence"] as? [String: Any]
            let record = object["recordId"] as? String ?? fence?["recordId"] as? String
            let endpoint: ReplicaEndpoint
            if let key {
                endpoint = key["remoteSessionId"] as? String == "remote-id" ? original : recovered
            } else {
                endpoint = record == "recovered" ? recovered : original
            }
            return try await endpoint.request(method, data)
        }
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A"), request: request)
        let first = ACPMockClient(), next = ACPMockClient()
        scriptInitialize(first, canLoad: true, canResume: canResume)
        first.script(method: canResume ? "session/resume" : "session/load") { _ in
            throw JSONRPCError(code: -32602, message: "conversation unavailable", data: nil)
        }
        scriptInitialize(next, canLoad: true, canResume: true)
        scriptSessionResult(next, method: "session/new", sessionId: "recovered-id")
        next.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        var clients = [first, next]
        let (manager, store, _, session) = try await fixture(origin: .alasCreated,
            localMessage: .agent(id: UUID(), StreamingText("Original reply")), instanceId: "A",
            remoteCoordinator: coordinator, connectionFactory: { _, _, _ in ACPConnection(client: clients.removeFirst()) })
        defer { manager.shutdownBackgroundTasks() }
        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)
        try await waitUntil { session.agentState == .ready }
        #expect(manager.isWriter(for: session.id))
        #expect(session.remoteSessionId == "recovered-id")
        #expect(try store.loadSession(id: session.id)?.remoteSessionId == "recovered-id")
        #expect(try store.loadSession(id: session.id)?.recoveryProcId == nil)
        #expect(coordinator.lease(sessionId: session.id)?.recordId == "recovered")
        #expect(!first.sent.contains { $0.method == "session/new" })
        let observeParams = try JSONEncoder().encode(RemoteSessionObserveParams(key: .init(worktreePath: "/tmp/wt", agentId: "claude", remoteSessionId: "remote-id")))
        let oldData = try await original.request("lease/observe", observeParams)
        let old = try JSONDecoder().decode(RemoteSessionObserveResult.self, from: oldData)
        let oldLease = try #require(old.lease)
        #expect(oldLease.owner == nil)
        #expect(oldLease.procId != coordinator.lease(sessionId: session.id)?.procId)
        let mirror = ACPSessionPersistence(path: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path)
        try await mirror.upsertSession(.init(id: "original-reader", agentId: "claude", title: "Original", remoteSessionId: "remote-id", currentModel: nil, currentMode: nil, autoRun: false, createdAt: 1, updatedAt: 1, lastOpenedAt: 1, archived: false))
        let reader = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-b", instanceId: "B"), request: request)
        defer { reader.shutdown() }
        try await reader.syncMirror(sessionId: "original-reader", lease: oldLease, persistence: mirror, isCurrent: { true })
        #expect(try await mirror.mirrorSnapshot(sessionId: "original-reader").wireMessages == [.agent(messageId: nil, text: "Original reply", phase: nil, metadata: nil)])
        await manager.detach(sessionId: session.id)
    }

    @Test("failed SSH predecessor retirement keeps the original process and conversation reachable")
    func sshRecoveryRetirementFailureKeepsOriginalIdentity() async throws {
        let endpoint = ReplicaEndpoint(recordId: "original")
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) {
            method, data in try await endpoint.request(method, data)
        }
        let message = ACPMessage.agent(id: UUID(), StreamingText("Original reply"))
        let (manager, store, client, session) = try await fixture(origin: .alasCreated,
            localMessage: message, instanceId: "A", remoteCoordinator: coordinator)
        defer {
            manager.shutdownBackgroundTasks()
            coordinator.shutdown()
        }
        client.scriptAsync(method: "initialize") { _ in
            await endpoint.startClaimedProc()
            return try JSONEncoder().encode(ACPInitializeResult(protocolVersion: 1,
                agentCapabilities: .init(loadSession: true, sessionCapabilities: .init(resume: .init())),
                authMethods: []))
        }
        client.script(method: "session/resume") { _ in
            throw JSONRPCError(code: -32602, message: "conversation unavailable", data: nil)
        }
        await endpoint.setUnavailableMethod("proc/kill")
        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)
        manager.shutdownBackgroundTasks()
        let durable = try #require(try store.loadSession(id: session.id))
        #expect(durable.remoteSessionId == "remote-id")
        #expect(durable.recoveryProcId == nil)
        #expect(!durable.contextRecoveryPending)
        let native = try #require(try await coordinator.observe(sessionId: "original-reader",
            key: .init(worktreePath: "/tmp/wt", agentId: "claude", remoteSessionId: "remote-id")))
        #expect(await endpoint.runningProcId == native.procId)
        #expect(try store.loadMessages(sessionId: session.id).map(\.payload) == [try ACPMessageCodec.encode(message)])
        await endpoint.setUnavailableMethod(nil)
        await manager.detach(sessionId: session.id)
    }

    @Test("cold SSH recovery rediscovers its durable process across crash boundaries",
          arguments: RecoveryCrashBoundary.allCases, RecoveryRestartAction.allCases)
    func sshRecoveryLocatorSurvivesColdRestart(boundary: RecoveryCrashBoundary, action: RecoveryRestartAction) async throws {
        let endpoint = RecoveryCrashEndpoint(boundary: boundary)
        let request: ACPRemoteSessionCoordinator.Request = { method, data in try await endpoint.request(method, data) }
        let firstCoordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A"), request: request)
        let originalClient = ACPMockClient(), recoveryClient = ACPMockClient()
        scriptInitialize(originalClient, canLoad: true, canResume: true)
        originalClient.script(method: "session/resume") { _ in
            throw JSONRPCError(code: -32602, message: "conversation unavailable", data: nil)
        }
        recoveryClient.scriptAsync(method: "initialize") { _ in
            await endpoint.startRecoveryProc()
            return try JSONEncoder().encode(ACPInitializeResult(protocolVersion: 1,
                agentCapabilities: .init(loadSession: true,
                    sessionCapabilities: .init(resume: .init()),
                    providerCapabilities: boundary == .afterDurableBinding ? .init() : nil),
                authMethods: []))
        }
        recoveryClient.scriptAsync(method: "session/new") { _ in
            if boundary == .afterSpawn {
                await endpoint.cutPower()
                throw RecoveryCrashEndpoint.Crash()
            }
            return try JSONEncoder().encode(ACPSessionNewResult(sessionId: "recovered-id",
                availableModels: [], availableModes: [], currentModel: nil, currentMode: nil, promptSuggestions: []))
        }
        recoveryClient.scriptAsync(method: "providers/list") { _ in
            await endpoint.cutPower()
            throw RecoveryCrashEndpoint.Crash()
        }
        var clients = [originalClient, recoveryClient]
        let originalMessage = ACPMessage.agent(id: UUID(), StreamingText("Original reply"))
        let (firstManager, store, _, session) = try await fixture(origin: .alasCreated,
            localMessage: originalMessage, instanceId: "A",
            pid: 999_999_999, ephemeralParentId: action == .cleanup ? "parent" : nil,
            remoteCoordinator: firstCoordinator, connectionFactory: { _, _, _ in
                let client = clients.removeFirst()
                return ACPConnection(client: client)
            })
        defer {
            firstManager.shutdownBackgroundTasks()
            firstCoordinator.shutdown()
        }
        await firstManager.hydrateIfNeeded(id: session.id)
        await firstManager.attach(to: session.id, freshlyCreated: false)
        for runner in firstManager.runners.values { runner.stop() }
        firstManager.shutdownBackgroundTasks()
        firstCoordinator.shutdown()
        await firstManager.flushAllPersistence()
        #expect(await endpoint.runningOriginalProcId == nil)
        let interrupted = try #require(try store.loadSession(id: session.id))
        if boundary == .afterDurableBinding {
            #expect(interrupted.remoteSessionId == "recovered-id")
            #expect(interrupted.recoveryProcId == nil)
        } else {
            #expect(interrupted.remoteSessionId == nil)
            let locator = try #require(interrupted.recoveryProcId)
            let procIds = await endpoint.recoveryProcIds
            #expect(procIds == (boundary == .beforeClaim ? [] : [locator]))
            #expect(interrupted.contextRecoveryPending)
        }
        if action == .cleanup { _ = try store.markEphemeralCleanupPending(id: session.id) }
        await endpoint.restart()
        let restartedStore = try ACPSessionStore(path: store.path)
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "B"), request: request)
        let client = ACPMockClient()
        scriptInitialize(client, canLoad: true, canResume: true)
        scriptSessionResult(client, method: "session/new", sessionId: "recovered-id")
        client.script(method: "session/resume") { _ in Data("{}".utf8) }
        client.script(method: "session/load") { _ in Data("{}".utf8) }
        client.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let manager = ACPSessionManager(worktreeId: "wt", worktreePath: "/tmp/wt", store: restartedStore,
            instanceId: "B", remoteHost: "fixture", remoteSessionCoordinator: coordinator,
            setupEvaluator: { _ in .ready },
            remoteAdapterResolver: { _, _, _ in
                .ready(.init(adapterPath: "/home/dev/.alas/acp/claude/bin/claude-agent-acp", nodeBinDirectory: ""))
            }, connectionFactory: { _, _, _ in ACPConnection(client: client) })
        defer {
            manager.shutdownBackgroundTasks()
            coordinator.shutdown()
        }
        if action == .cleanup {
            await manager.purgeOrphanedEphemeralSessions()
            #expect(try restartedStore.loadSession(id: session.id) == nil)
            #expect(await endpoint.runningRecoveryProcIds == [])
        } else {
            let restored = try #require(manager.placeholderSession(id: session.id))
            await manager.hydrateIfNeeded(id: session.id)
            if action == .takeover { try #require(await manager.takeOver(sessionId: session.id)) }
            await manager.attach(to: session.id, freshlyCreated: false)
            try await waitUntil { restored.agentState == .ready }
            try #require(restored.agentState == .ready)
            #expect(manager.isWriter(for: session.id))
            #expect(coordinator.lease(sessionId: session.id)?.procId == interrupted.recoveryProcId
                || boundary == .afterDurableBinding)
            let durable = try #require(try restartedStore.loadSession(id: session.id))
            #expect(durable.remoteSessionId == "recovered-id")
            if action == .reattach && boundary != .beforeClaim && boundary != .afterClaim {
                #expect(await endpoint.runningRecoveryProcIds == [coordinator.lease(sessionId: session.id)?.procId].compactMap { $0 })
            }
            #expect(durable.recoveryProcId == nil)
            #expect(try restartedStore.loadMessages(sessionId: session.id).first?.payload
                == ACPMessageCodec.encode(originalMessage))
        }
        #expect(await endpoint.recoveryProcIds.count == 1)
        let originalLease = try #require(try await coordinator.observe(sessionId: "original-reader",
            key: .init(worktreePath: "/tmp/wt", agentId: "claude", remoteSessionId: "remote-id")))
        let mirror = ACPSessionPersistence(path: store.path + "-mirror")
        try await mirror.upsertSession(.init(id: "original-reader", agentId: "claude", title: "Original",
            remoteSessionId: "remote-id", currentModel: nil, currentMode: nil, autoRun: false,
            createdAt: 1, updatedAt: 1, lastOpenedAt: 1, archived: false))
        try await coordinator.syncMirror(sessionId: "original-reader", lease: originalLease, persistence: mirror) { true }
        #expect(try await mirror.mirrorSnapshot(sessionId: "original-reader").wireMessages
            == [.agent(messageId: nil, text: "Original reply", phase: nil, metadata: nil)])
        if action != .cleanup { await manager.detach(sessionId: session.id) }
    }

    @Test("SSH sessions attach the built-in visual relay and still drop local stdio servers",
          arguments: SSHLifecycleOperation.allCases)
    func sshSessionAttachesBuiltInVisualRelay(operation: SSHLifecycleOperation) async throws {
        let endpoint = ReplicaEndpoint()
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) {
            method, data in try await endpoint.request(method, data)
        }
        let relay = ACPMCPServer.stdio(
            name: BuiltInAlasMCP.serverName,
            command: "/home/dev/.alas/bin/alas-helper",
            args: ["mcp-proxy", "--state-dir", "/home/dev/.alas", "--record-id", "record"],
            env: []
        )
        let (manager, _, client, session) = try await fixture(
            origin: operation == .load ? .agentImported : .alasCreated,
            remoteSessionId: operation == .new ? nil : "remote-id",
            instanceId: "A",
            remoteCoordinator: coordinator,
            mcpProjectContextProvider: {
                MCPProjectContext(projectDirectory: "/tmp/wt", configuredServers: [
                    ProjectMCPServer(id: "local", name: "local-only-tool",
                                     transport: .stdio(command: "/usr/local/bin/tool", args: [], environment: [])),
                ])
            },
            builtInMCPProvider: { context in
                guard case .ssh(_, let fence) = context.location else { return .omitted }
                return .prepared(PreparedBuiltInMCPAttachment(injection: BuiltInAlasMCP.remoteVisualInjection(
                    descriptor: .init(recordId: fence.recordId, relayId: "relay",
                                      proxyCommand: "/home/dev/.alas/bin/alas-helper",
                                      proxyArgs: ["mcp-proxy", "--state-dir", "/home/dev/.alas", "--record-id", fence.recordId],
                                      relayProtocolVersion: 1),
                    toolScope: .remote
                )))
            }
        )
        defer {
            manager.shutdownBackgroundTasks()
            coordinator.shutdown()
        }
        scriptInitialize(client, canLoad: true, canResume: operation == .resume)
        scriptSessionResult(client, method: "session/new", sessionId: "remote-id")
        scriptSessionResult(client, method: "session/load", sessionId: "remote-id")
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: operation == .new)
        try #require(session.agentState == .ready)

        let request = try #require(client.sent.first { $0.method == operation.method })
        let servers: [ACPMCPServer]
        switch request.params {
        case let params as ACPSessionNewParams: servers = params.mcpServers
        case let params as ACPSessionLoadParams: servers = params.mcpServers
        case let params as ACPSessionResumeParams: servers = params.mcpServers
        default:
            Issue.record("Unexpected \(operation.method) params")
            return
        }
        #expect(servers.contains(relay))
        #expect(!servers.contains { $0.name == "local-only-tool" })
        await manager.detach(sessionId: session.id)
    }

    @Test("an SSH relay that cannot be prepared leaves the session ready and says why")
    func unavailableSSHRelayDoesNotFailAttach() async throws {
        let endpoint = ReplicaEndpoint()
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) {
            method, data in try await endpoint.request(method, data)
        }
        let unavailable = BuiltInAlasMCP.unavailableStatus("Update the Alas helper on this SSH host to use visual aids.")
        let (manager, _, client, session) = try await fixture(
            origin: .alasCreated, instanceId: "A", remoteCoordinator: coordinator,
            builtInMCPProvider: { _ in .skipped(unavailable) }
        )
        defer {
            manager.shutdownBackgroundTasks()
            coordinator.shutdown()
        }
        scriptInitialize(client, canLoad: true, canResume: true)
        client.script(method: "session/resume") { _ in Data("{}".utf8) }

        await manager.hydrateIfNeeded(id: session.id)
        await manager.attach(to: session.id, freshlyCreated: false)

        #expect(session.agentState == .ready)
        let params = try #require(client.sent.first { $0.method == "session/resume" }?.params as? ACPSessionResumeParams)
        #expect(!params.mcpServers.contains { $0.name == BuiltInAlasMCP.serverName })
        #expect(session.mcpAttachmentSummary?.statuses.contains(unavailable) == true)
        await manager.detach(sessionId: session.id)
    }

    @Test("an SSH relay serves only the attach that prepared it and ends with its connection")
    func sshRelayLifetimeFollowsItsConnection() async throws {
        let endpoint = ReplicaEndpoint()
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) {
            method, data in try await endpoint.request(method, data)
        }
        let relays = RelayLog()
        var clients = [ACPMockClient(), ACPMockClient()]
        for client in clients {
            scriptInitialize(client, canLoad: true, canResume: true)
            client.script(method: "session/resume") { _ in Data("{}".utf8) }
        }
        let (manager, _, _, session) = try await fixture(
            origin: .alasCreated, instanceId: "A", remoteCoordinator: coordinator,
            builtInMCPProvider: relays.provider,
            connectionFactory: { _, _, _ in ACPConnection(client: clients.removeFirst()) }
        )
        defer {
            manager.shutdownBackgroundTasks()
            coordinator.shutdown()
        }
        await manager.hydrateIfNeeded(id: session.id)

        await manager.attach(to: session.id, freshlyCreated: false)
        try #require(session.agentState == .ready)
        let first = try #require(relays.contexts.first)
        #expect(first.isCurrent())

        await manager.detach(sessionId: session.id)
        try await waitUntil { relays.invalidatedIndices == [0] }
        #expect(!first.isCurrent())

        let reopened = try #require(manager.placeholderSession(id: session.id))
        await manager.hydrateIfNeeded(id: reopened.id)
        await manager.attach(to: reopened.id, freshlyCreated: false)
        try await waitUntil { reopened.agentState == .ready && relays.contexts.count == 2 }
        let second = try #require(relays.contexts.last)
        #expect(second.isCurrent())
        #expect(!first.isCurrent())
        // A late registration proof from the first attach cannot mark the replacement.
        reopened.builtInMCPRegistration = .unknown
        first.noteRegistered()
        #expect(reopened.builtInMCPRegistration == .unknown)
        second.noteRegistered()
        #expect(reopened.builtInMCPRegistration == .registered)
        #expect(relays.invalidatedIndices == [0])

        await manager.detach(sessionId: session.id)
        try await waitUntil { relays.invalidatedIndices == [0, 1] }
    }

    @Test("a superseded SSH attach finishing late never replaces or revokes its replacement's relay")
    func supersededSSHAttachLeavesReplacementRelay() async throws {
        let endpoint = ReplicaEndpoint()
        let coordinator = ACPRemoteSessionCoordinator(owner: .init(serverId: "mac-a", instanceId: "A")) {
            method, data in try await endpoint.request(method, data)
        }
        let relays = RelayLog()
        relays.holdsFirstPreparation = true
        var clients = [ACPMockClient(), ACPMockClient()]
        for client in clients {
            scriptInitialize(client, canLoad: true, canResume: true)
            client.script(method: "session/resume") { _ in Data("{}".utf8) }
        }
        let (manager, _, _, session) = try await fixture(
            origin: .alasCreated, instanceId: "A", remoteCoordinator: coordinator,
            builtInMCPProvider: relays.provider,
            connectionFactory: { _, _, _ in ACPConnection(client: clients.removeFirst()) }
        )
        defer {
            manager.shutdownBackgroundTasks()
            coordinator.shutdown()
        }
        await manager.hydrateIfNeeded(id: session.id)

        let first = Task { await manager.attach(to: session.id, freshlyCreated: false) }
        try await waitUntil { relays.heldPreparation != nil }
        await manager.restartConnection(to: session.id)
        try await waitUntil { session.agentState == .ready && relays.contexts.count == 2 }
        relays.releaseHeldPreparation()
        await first.value

        try await waitUntil { relays.invalidatedIndices == [0] }
        let replacement = try #require(relays.contexts.last)
        #expect(replacement.isCurrent())
        #expect(!relays.invalidatedIndices.contains(1))
        await manager.detach(sessionId: session.id)
    }

    private func fixture(
        origin: ACPSessionOrigin,
        localMessage: ACPMessage? = nil,
        localId: String = "local-id",
        remoteSessionId: String? = "remote-id",
        instanceId: String = UUID().uuidString,
        pid: Int64 = Int64(getpid()),
        ephemeralParentId: String? = nil,
        remoteCoordinator: ACPRemoteSessionCoordinator? = nil,
        mcpProjectContextProvider: ACPSessionManager.MCPProjectContextProvider? = nil,
        builtInMCPProvider: ACPSessionManager.BuiltInMCPProvider? = nil,
        connectionFactory: ACPSessionManager.ACPConnectionFactory? = nil
    ) async throws -> (ACPSessionManager, ACPSessionStore, ACPMockClient, ACPSession) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-remote-restore-\(UUID().uuidString).sqlite")
        let store = try ACPSessionStore(path: url.path)
        try store.upsertSession(.init(
            id: localId,
            agentId: "claude",
            title: "Session",
            titleSource: .generated,
            remoteSessionId: remoteSessionId,
            origin: origin,
            currentModel: nil,
            currentMode: nil,
            ephemeralParentId: ephemeralParentId,
            autoRun: false,
            createdAt: 1,
            updatedAt: 1,
            lastOpenedAt: 1,
            archived: false
        ))
        if let localMessage {
            // Matches `ACPSessionRunner.persistIndices`'s own id convention
            // (`msg-<sessionId>-<index>`) — a row hydrated under any OTHER
            // id looks, to that same convention, like a DIFFERENT row at
            // this array position, so a live reconciliation that persists
            // the position it resolved to (correctly, since that write is
            // real) creates a duplicate instead of updating this one.
            try store.appendMessage(
                sessionId: localId,
                id: "msg-\(localId)-0",
                kind: localMessage.kind,
                seq: 0,
                payload: ACPMessageCodec.encode(localMessage),
                createdAt: 1
            )
        }
        let client = ACPMockClient()
        let manager = ACPSessionManager(
            worktreeId: "wt",
            worktreePath: "/tmp/wt",
            store: store,
            instanceId: instanceId,
            pid: pid,
            remoteHost: remoteCoordinator == nil ? nil : "fixture",
            remoteSessionCoordinator: remoteCoordinator,
            setupEvaluator: { _ in .ready },
            remoteAdapterResolver: { _, _, _ in
                .ready(.init(adapterPath: "/home/dev/.alas/acp/claude/bin/claude-agent-acp", nodeBinDirectory: ""))
            },
            connectionFactory: connectionFactory ?? { _, _, _ in ACPConnection(client: client) },
            mcpProjectContextProvider: mcpProjectContextProvider,
            builtInMCPProvider: builtInMCPProvider
        )
        _ = await manager.persistedSessionRow(id: localId)
        let session = try #require(manager.placeholderSession(id: localId))
        return (manager, store, client, session)
    }

    private func scriptInitialize(
        _ client: ACPMockClient,
        canLoad: Bool,
        canResume: Bool,
        providers: Bool = false,
        loadReplayEnd: Bool = false
    ) {
        if loadReplayEnd {
            client.script(method: "initialize") { _ in
                Data("""
                {"protocolVersion":1,"agentCapabilities":{"loadSession":\(canLoad),\
                "sessionCapabilities":{\(canResume ? #""resume":{}"# : "")}},\
                "authMethods":[],"_meta":{"loadReplayEnd":{"version":1}}}
                """.utf8)
            }
            return
        }
        client.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: .init(
                    loadSession: canLoad,
                    sessionCapabilities: .init(resume: canResume ? .init() : nil),
                    providerCapabilities: providers ? .init() : nil
                ),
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

    /// Polls the condition, so the deadline only bounds a failure. Recovery
    /// runs several agent round trips and SQLite writes, which a loaded CI
    /// shard can stretch well past half a second.
    private func waitUntil(
        timeoutNanos: UInt64 = 10_000_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition() {
            if DispatchTime.now().uptimeNanoseconds - start >= timeoutNanos {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// Prepares a fake SSH relay per attach and records which ones were revoked.
@MainActor
private final class RelayLog {
    var contexts: [BuiltInMCPAttachmentContext] = []
    var invalidatedIndices: [Int] = []
    /// Suspends the first preparation until released.
    var holdsFirstPreparation = false
    private(set) var heldPreparation: CheckedContinuation<Void, Never>?

    func invalidated(_ index: Int) { invalidatedIndices.append(index) }

    func releaseHeldPreparation() {
        heldPreparation?.resume()
        heldPreparation = nil
    }

    var provider: ACPSessionManager.BuiltInMCPProvider {
        { [self] context in
            guard case .ssh(_, let fence) = context.location else { return .omitted }
            let index = contexts.count
            contexts.append(context)
            if index == 0, holdsFirstPreparation {
                await withCheckedContinuation { heldPreparation = $0 }
            }
            return .prepared(PreparedBuiltInMCPAttachment(
                injection: BuiltInAlasMCP.remoteVisualInjection(descriptor: .init(
                    recordId: fence.recordId, relayId: "relay-\(index)", proxyCommand: "/home/dev/.alas/bin/alas-helper",
                    proxyArgs: ["mcp-proxy", "--record-id", fence.recordId], relayProtocolVersion: 1),
                    toolScope: .remote),
                cleanup: { await self.invalidated(index) }
            ))
        }
    }
}

enum SSHLifecycleOperation: CaseIterable, Sendable {
    case new, load, resume

    var method: String { "session/\(self)" }
}

enum RecoveryCrashBoundary: CaseIterable, Sendable {
    case beforeClaim, afterClaim, afterSpawn, beforeBind, afterBind, afterDurableBinding
}

enum RecoveryRestartAction: CaseIterable, Sendable {
    case reattach, takeover, cleanup
}

private actor RecoveryCrashEndpoint {
    struct Crash: Error {}
    let boundary: RecoveryCrashBoundary
    private let original = ReplicaEndpoint(recordId: "original")
    private var records: [String: ReplicaEndpoint] = [:]
    private var boundRecords: [String: String] = [:]
    private var powered = true
    private var interrupted = false
    private var activeProcId: String?

    init(boundary: RecoveryCrashBoundary) { self.boundary = boundary }
    var recoveryProcIds: [String] { records.keys.sorted() }
    var runningOriginalProcId: String? { get async { await original.runningProcId } }
    var runningRecoveryProcIds: [String] {
        get async {
            var result: [String] = []
            for record in records.values {
                if let procId = await record.runningProcId { result.append(procId) }
            }
            return result.sorted()
        }
    }
    func cutPower() {
        powered = false
        interrupted = true
    }
    func startRecoveryProc() async {
        if let activeProcId { await records[activeProcId]?.startClaimedProc() }
    }
    func restart() async {
        powered = true
        interrupted = true
        await original.expireLease()
        for record in records.values { await record.expireLease() }
    }
    func request(_ method: String, _ data: Data) async throws -> Data {
        guard powered else { throw Crash() }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let key = object["key"] as? [String: Any]
        let fence = object["fence"] as? [String: Any]
        let suppliedFence = object["leaseFence"] as? [String: Any]
        var recordId = object["recordId"] as? String ?? fence?["recordId"] as? String ?? suppliedFence?["recordId"] as? String
        if let key {
            let remoteId = key["remoteSessionId"] as? String
            if remoteId == "remote-id" {
                recordId = "original"
            } else if let remoteId {
                recordId = boundRecords[remoteId]
            } else if method == "lease/claim" || method == "lease/seize" {
                if !interrupted, boundary == .beforeClaim {
                    cutPower()
                    throw Crash()
                }
                recordId = object["proposedProcId"] as? String
            }
        }
        let endpoint: ReplicaEndpoint
        if let recordId, recordId != "original" {
            if records[recordId] == nil { records[recordId] = ReplicaEndpoint(recordId: recordId) }
            endpoint = records[recordId]!
            if method == "lease/claim" || method == "lease/seize" { activeProcId = recordId }
        } else {
            endpoint = original
        }
        if !interrupted, method == "lease/bind", boundary == .beforeBind {
            cutPower()
            throw Crash()
        }
        let result = try await endpoint.request(method, data)
        if recordId == "original", method == "lease/claim" { await original.startClaimedProc() }
        if method == "lease/bind", let remoteId = object["remoteSessionId"] as? String, let recordId {
            boundRecords[remoteId] = recordId
        }
        if !interrupted, recordId != "original",
           (method == "lease/claim" && boundary == .afterClaim || method == "lease/bind" && boundary == .afterBind) {
            cutPower()
            throw Crash()
        }
        return result
    }
}

/// Holds a scripted load response until the test opens it.
private actor LoadResponseGate {
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        opened = true
        waiter?.resume()
        waiter = nil
    }
}
