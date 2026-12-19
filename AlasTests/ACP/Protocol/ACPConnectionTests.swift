import Foundation
import Synchronization
import Testing
@testable import Alas

@Suite("ACPConnection")
struct ACPConnectionTests {
    @Test func initializeRejectsAnIncompatibleUpdateModeBeforeHandoff() async throws {
        let handoffs = Mutex(0)
        let transport = FakeJSONRPCTransport(responseForRequest: { _ in
            handoffs.withLock { $0 += 1 }
            return .frame(Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#.utf8))
        })
        let client = ACPStdioClient(transport: transport, sessionUpdateProtocolVersion: .v2)
        try client.start()
        let connection = ACPConnection(client: client)
        await #expect(throws: ACPProtocolNegotiationError.self) {
            try await connection.initialize()
        }
        #expect(handoffs.withLock { $0 } == 0)
        #expect(connection.negotiatedProtocolVersion == nil)
        await client.shutdown()
    }

    @Test("initialize advertises neutral goal and task metadata")
    func neutralInitializationMetadata() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { request in
            let params = try #require(request.params as? ACPInitializeParams)
            let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any])
            let capabilities = try #require(json["clientCapabilities"] as? [String: Any])
            let meta = try #require(capabilities["_meta"] as? [String: Any])
            #expect((meta["goal"] as? [String: Any])?.isEmpty == true)
            #expect(meta["async-tasks"] as? Bool == true)
            #expect(Set(meta.keys) == ["goal", "async-tasks", "terminal-auth", "parameterizedModelPicker", "opencode/child-session-updates", "contextUsage", "terminal_output_delta", "sessionIndex", "forkPoint", "diffPatch", "planFile", "sessionFailure", "agentFileChangeReport", "permissionPresentation", "questionCustomAnswer", "recommendedConfigValue", "reasoningEfforts", "commandPresentation", "loadReplayEnd", "promptSuggestions", "sessionRewind", "sessionWriterGuard"])
            // The client-neutral session index opt-in, never the AIR declaration.
            #expect(meta["sessionIndex"] as? [String: Int] == ["version": 1])
            #expect(meta["forkPoint"] as? [String: Int] == ["version": 1])
            #expect(meta["diffPatch"] as? [String: Int] == ["version": 1])
            #expect(meta["planFile"] as? [String: Int] == ["version": 1])
            #expect(meta["sessionFailure"] as? [String: Int] == ["version": 1])
            #expect(meta["agentFileChangeReport"] as? [String: Int] == ["version": 1])
            #expect(meta["permissionPresentation"] as? [String: Int] == ["version": 1])
            #expect(meta["questionCustomAnswer"] as? [String: Int] == ["version": 1])
            #expect(meta["recommendedConfigValue"] as? [String: Int] == ["version": 1])
            #expect(meta["reasoningEfforts"] as? [String: Int] == ["version": 1])
            #expect(meta["commandPresentation"] as? [String: Int] == ["version": 1])
            #expect(meta["loadReplayEnd"] as? [String: Int] == ["version": 1])
            #expect(meta["promptSuggestions"] as? [String: Int] == ["version": 1])
            #expect(meta["sessionWriterGuard"] as? [String: Int] == ["version": 1])
            #expect(meta["jetbrains"] == nil)
            // Claude streams a foreground command's output only when asked.
            #expect(meta["terminal_output_delta"] as? Bool == true)
            #expect(meta["terminal-auth"] as? Bool == true)
            #expect(meta["parameterizedModelPicker"] as? Bool == true)
            #expect(meta["opencode/child-session-updates"] as? Bool == true)
            #expect(capabilities["terminal"] as? Bool == true)
            // Standard Markdown and file plans (`plan_update`), a top-level key.
            #expect((capabilities["plan"] as? [String: Any])?.isEmpty == true)
            #expect((capabilities["auth"] as? [String: Bool]) == ["terminal": true])
            #expect((capabilities["fs"] as? [String: Bool]) == ["readTextFile": true, "writeTextFile": true])
            return Data(#"{"protocolVersion":1}"#.utf8)
        }
        _ = try await ACPConnection(client: mock).initialize()
    }

    /// Claude 0.108.1 ends a turn at its result for a client that declares
    /// subagents, and says nothing back, so only its identity tells.
    @Test("turns end at their result only for a Claude adapter from 0.108.1", arguments: [
        ("@alas-ide/claude-agent-acp", "0.113.0-alas.1", true),
        ("@alas-ide/claude-agent-acp", "0.108.1-alas.1", true),
        ("@agentclientprotocol/claude-agent-acp", "0.108.1", true),
        ("@agentclientprotocol/claude-agent-acp", "0.108.0", false),
        ("@agentclientprotocol/claude-agent-acp", "0.109.0-beta.1", true),
        ("@alas-ide/codex-acp", "2.12.1-alas.2", false),
    ])
    func turnsEndAtResultByAdapter(name: String, version: String, settles: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            // The retired fork advertisement no longer counts.
            Data(#"{"protocolVersion":1,"agentInfo":{"name":"\#(name)","version":"\#(version)"},"_meta":{"settleAtResult":{"supported":true}}}"#.utf8)
        }
        let outcome = try await ACPConnection(client: mock).initialize()
        #expect(outcome.settlesAtResult == settles)
    }

    @Test("a neutral version contract is expected only when advertised", arguments: ["loadReplayEnd", "promptSuggestions"], [
        (#"{"version":1}"#, true),
        (#"{"version":2}"#, true),
        (#"{"version":0}"#, false),
        ("true", false),
    ])
    func neutralVersionNegotiation(key: String, contract: (advertisement: String, supported: Bool)) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data(#"{"protocolVersion":1,"_meta":{"\#(key)":\#(contract.advertisement)}}"#.utf8)
        }
        let outcome = try await ACPConnection(client: mock).initialize()
        let supported = key == "loadReplayEnd" ? outcome.supportsLoadReplayEnd : outcome.supportsPredictedPrompt
        #expect(supported == contract.supported)
    }

    @Test("the agent's answer names the prompt that asked; other forms answer nothing", arguments: [
        (#"{"promptSuggestions":{"suggestions":[{"text":"  "},{"text":" Run the tests "}],"id":"p1"}}"#, ACPPredictedPrompt.Answer(id: "p1", text: "Run the tests")),
        (#"{"promptSuggestions":{"suggestions":[],"id":"p1"}}"#, ACPPredictedPrompt.Answer(id: "p1", text: nil)),
        (#"{"promptSuggestions":{"suggestions":[{"text":"Run the tests"}]}}"#, nil),
        (#"{"promptSuggestions":{"suggestions":[]}}"#, nil),
        (#"{"promptSuggestions":{"id":"p1"}}"#, nil),
        (#"{"loadReplayEnd":{"version":1,"id":"p1"}}"#, nil),
    ] as [(String, ACPPredictedPrompt.Answer?)])
    func predictedPromptAnswer(meta: String, expected: ACPPredictedPrompt.Answer?) throws {
        let info = try JSONDecoder().decode(ACPSessionInfoUpdate.self, from: Data(#"{"_meta":\#(meta)}"#.utf8))
        #expect(ACPPredictedPrompt.answer(in: .sessionInfoUpdate(info)) == expected)
    }

    @Test("hook review requires managed launch, verified release and neutral capability", arguments: [
        (true, "@alas-ide/codex-acp", "2.2.2-alas.4", #"{"version":1,"reviewToken":true}"#, true),
        (false, "@alas-ide/codex-acp", "2.2.2-alas.4", #"{"version":1,"reviewToken":true}"#, false),
        (true, "@alas-ide/codex-acp", "2.2.2-alas.3", #"{"version":1,"reviewToken":true}"#, false),
        (true, "codex-acp", "2.2.2-alas.4", #"{"version":1,"reviewToken":true}"#, false),
        (true, "@alas-ide/codex-acp", "2.2.2-alas.4", #"{"version":true,"reviewToken":true}"#, false),
        (true, "@alas-ide/codex-acp", "2.2.2-alas.4", #"{"version":2,"reviewToken":true}"#, false),
        (true, "@alas-ide/codex-acp", "2.2.2-alas.4", #"{"version":1,"reviewToken":false}"#, false),
        (true, "@alas-ide/codex-acp", "2.2.2-alas.4", "null", false),
    ])
    func hookReviewNegotiation(enabled: Bool, name: String, version: String, advertisement: String, supported: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { request in
            let params = try #require(request.params as? ACPInitializeParams)
            #expect((params.clientCapabilities.meta.codexHooks != nil) == enabled)
            return Data("""
            {"protocolVersion":1,"agentInfo":{"name":"\(name)","version":"\(version)"},"_meta":{"codexHooks":\(advertisement),"steering":{"supported":true}}}
            """.utf8)
        }
        let connection = ACPConnection(client: mock)
        connection.codexHooksReviewEnabled = enabled
        let outcome = try await connection.initialize()
        #expect(connection.negotiatedCodexHooks == supported)
        #expect(outcome.supportsSteering)
    }

    @Test("review token covers execution requests and is invalidated before authentication")
    func hookReviewExecutionMetadata() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in Data(#"{"protocolVersion":1,"agentInfo":{"name":"@alas-ide/codex-acp","version":"2.2.2-alas.4"},"_meta":{"codexHooks":{"version":1,"reviewToken":true}}}"#.utf8) }
        let connection = ACPConnection(client: mock)
        connection.codexHooksReviewEnabled = true
        try await connection.initialize()
        connection.codexHooksReviewToken = "reviewed"
        for method in ["session/new", "session/load", "session/resume", "session/fork", "session/prompt", "_session/goal", "_session/steering"] {
            mock.script(method: method) { request in
                let params = try #require(request.params)
                let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any])
                let meta = try #require(json["_meta"] as? [String: Any])
                #expect((meta["codexHooks"] as? [String: String]) == ["reviewToken": "reviewed"])
                return Data(#"{"sessionId":"s","outcome":"injected"}"#.utf8)
            }
        }
        _ = try await connection.newSession(cwd: "/p", mcpServers: [])
        _ = try await connection.loadSession(cwd: "/p", sessionId: "s", mcpServers: [])
        _ = try await connection.resumeSession(cwd: "/p", sessionId: "s", mcpServers: [])
        _ = try await connection.forkSession(cwd: "/p", sessionId: "s", mcpServers: [])
        _ = try await connection.prompt(sessionId: "s", blocks: [])
        _ = try await connection.steer(sessionId: "s", blocks: [])
        for action in [ACPGoalAction.set, .resume] {
            try await connection.controlGoal(sessionId: "s", capability: .init(version: 1, controlMethod: "_session/goal", actions: [.set, .resume]), action: action, objective: "goal")
        }
        mock.script(method: "authenticate") { _ in
            #expect(connection.codexHooksReviewToken == nil)
            connection.codexHooksReviewToken = "during-auth"
            throw ACPClientError.notRunning
        }
        await #expect(throws: ACPClientError.self) { try await connection.authenticate(methodId: "login") }
        #expect(connection.codexHooksReviewToken == nil)
    }

    @Test("hook list preserves diagnostics and trust sends only selected pairs")
    func hookReviewRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in Data(#"{"protocolVersion":1,"agentInfo":{"name":"@alas-ide/codex-acp","version":"2.2.2-alas.4"},"_meta":{"codexHooks":{"version":1,"reviewToken":true}}}"#.utf8) }
        mock.script(method: "_codex/hooks/list") { request in
            let params = try #require(request.params)
            let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any])
            #expect(json["cwd"] as? String == "/remote/project")
            return Data(#"{"cwd":"/remote/project","hooks":[],"warnings":["warning"],"errors":[{"path":"/remote/bad","message":"bad config"}],"reviewToken":"token","codexHome":"/remote/codex"}"#.utf8)
        }
        mock.script(method: "_codex/hooks/trust") { request in
            let params = try #require(request.params)
            let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any])
            #expect(json["reviewToken"] as? String == "token")
            #expect(json["hooks"] as? [[String: String]] == [["key": "selected", "currentHash": "reviewed"]])
            return Data(#"{"trusted":false}"#.utf8)
        }
        let connection = ACPConnection(client: mock)
        connection.codexHooksReviewEnabled = true
        try await connection.initialize()
        let snapshot = try await connection.listCodexHooks(cwd: "/remote/project")
        #expect(snapshot.warnings == ["warning"])
        #expect(snapshot.errors.first?.message == "bad config")
        #expect(snapshot.codexHome == "/remote/codex")
        let trusted = try await connection.trustCodexHooks(cwd: snapshot.cwd, reviewToken: snapshot.reviewToken, hooks: [.init(key: "selected", currentHash: "reviewed")])
        #expect(trusted == false)
    }

    @Test("task controls require the exact advertised contract", arguments: [
        (#"{"async-tasks":{"version":1,"controlMethod":"_session/async_task/stop","actions":["stop"]}}"#, true),
        (#"{"async-tasks":{"version":1,"controlMethod":"_session/async_task/stop","actions":["future","stop"]}}"#, true),
        (#"{"goal":true,"steering":{"supported":"true"},"async-tasks":{"version":1,"controlMethod":"_session/async_task/stop","actions":["stop"]}}"#, true),
        (#"{}"#, false),
        (#"true"#, false),
        (#"{"async-tasks":{"controlMethod":"_session/async_task/stop","actions":["stop"]}}"#, false),
        (#"{"async-tasks":{"version":"1","controlMethod":"_session/async_task/stop","actions":["stop"]}}"#, false),
        (#"{"async-tasks":{"version":1,"controlMethod":"_session/async_task/stop"}}"#, false),
        (#"{"async-tasks":{"version":2,"controlMethod":"_session/async_task/stop","actions":["stop"]}}"#, false),
        (#"{"async-tasks":{"version":0,"controlMethod":"_session/async_task/stop","actions":["stop"]}}"#, false),
        (#"{"async-tasks":{"version":1,"controlMethod":"_session/async_task/cancel","actions":["stop"]}}"#, false),
        (#"{"async-tasks":{"version":1,"controlMethod":"_session/async_task/stop","actions":[]}}"#, false),
        (#"{"async-tasks":{"version":1,"controlMethod":"_session/async_task/stop","actions":["cancel"]}}"#, false),
        (#"{"async-tasks":true}"#, false),
        (#"{"async-tasks":{"version":1,"controlMethod":"_session/async_task/stop","actions":"stop"}}"#, false),
        (#"{"async-tasks":{"version":1,"actions":["stop"]}}"#, false),
        (#"{"async-tasks":null}"#, false),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["asyncTasks"]}}}"#, false),
    ])
    func backgroundTaskNegotiation(metadata: String, supported: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        let connection = ACPConnection(client: mock)
        let initialized = try await connection.initialize()
        #expect(initialized.supportsAsyncTasks == supported)
    }

    @Test("session instructions go only to adapters with a verified append contract", arguments: [
        // codex-acp 2.2.2-alas.2's advertisement.
        ("codex", #"{"systemPrompt":{"version":1,"append":true,"clear":true,"maxBytes":262144}}"#, "Review migrations.", "Review migrations."),
        ("codex", #"{}"#, "Review migrations.", nil),
        // Over the advertised limit the adapter would reject every session request.
        ("codex", #"{"systemPrompt":{"version":1,"append":true,"maxBytes":18}}"#, "Review migrations.", "Review migrations."),
        ("codex", #"{"systemPrompt":{"version":1,"append":true,"maxBytes":17}}"#, "Review migrations.", nil),
        ("codex", #"{"systemPrompt":{"version":1,"append":"true"}}"#, "Review migrations.", nil),
        ("codex", #"{"systemPrompt":{"append":true}}"#, "Review migrations.", nil),
        ("codex", #"{"jetbrains":{"air":{"version":1,"capabilities":["customInstructions"]}}}"#, "Review migrations.", nil),
        // claude-agent-acp reads `_meta.systemPrompt` without advertising it.
        ("claude", #"{}"#, "Review migrations.", "Review migrations."),
        ("claude", #"{}"#, " \n ", nil),
        ("claude", #"{}"#, nil, nil),
        ("pi", #"{"systemPrompt":{"version":1,"append":true}}"#, "Review migrations.", nil),
    ] as [(String, String, String?, String?)])
    func sessionInstructionsNegotiation(agentID: String, metadata: String, captured: String?, sent: String?) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        let initialized = try await ACPConnection(client: mock).initialize()
        #expect(ACPSessionInstructionsPolicy.append(
            agentID: agentID,
            captured: captured,
            advertisesAppend: initialized.supportsSystemPromptAppend,
            maxBytes: initialized.systemPromptAppendMaxBytes
        ) == sent)
    }

    @Test("the session index needs a known version and reports only the advertised operations", arguments: [
        (#"{"sessionIndex":{"version":1,"capabilities":["sessionArchive","sessionRename","sessionListSubscribe"]}}"#,
         ACPSessionIndexSupport(archive: true, rename: true, listSubscribe: true)),
        (#"{"sessionIndex":{"version":1,"capabilities":["sessionIndex","sessionBatchGet","sessionArchive","sessionRename","sessionListSubscribe","sessionWorktrees"]}}"#,
         ACPSessionIndexSupport(archive: true, rename: true, listSubscribe: true, worktrees: true, batchGet: true)),
        // Codex's list leaves out "sessionIndex".
        (#"{"sessionIndex":{"version":1,"capabilities":["sessionBatchGet","sessionArchive","sessionRename","sessionListSubscribe","sessionWorktrees"]}}"#,
         ACPSessionIndexSupport(archive: true, rename: true, listSubscribe: true, worktrees: true, batchGet: true)),
        (#"{"sessionIndex":{"version":1}}"#, ACPSessionIndexSupport()),
        (#"{"sessionIndex":{"capabilities":["sessionArchive"]}}"#, nil),
        (#"{"sessionIndex":{"version":0,"capabilities":["sessionArchive"]}}"#, nil),
        // A newer version may change the request shapes: fall back.
        (#"{"sessionIndex":{"version":2,"capabilities":["sessionArchive"]}}"#, nil),
        (#"{"sessionIndex":true}"#, nil),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["sessionIndex","sessionArchive"]}}}"#, nil),
    ] as [(String, ACPSessionIndexSupport?)])
    func sessionIndexNegotiation(metadata: String, expected: ACPSessionIndexSupport?) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        #expect(try await ACPConnection(client: mock).initialize().sessionIndex == expected)
    }

    @Test("exact diff patches need version 1 and the git_patch format", arguments: [
        (#"{"diffPatch":{"version":1,"format":"git_patch"}}"#, true),
        (#"{"diffPatch":{"version":2,"format":"git_patch"}}"#, false),
        (#"{"diffPatch":{"version":1,"format":"unified"}}"#, false),
        (#"{"diffPatch":{"version":1}}"#, false),
        (#"{"diffPatch":true}"#, false),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["diffPatch"]}}}"#, false),
        ("{}", false),
    ] as [(String, Bool)])
    func diffPatchNegotiation(metadata: String, expected: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        let outcome = try await ACPConnection(client: mock).initialize()
        #expect((outcome.diffPatch != nil) == expected)
    }

    @Test("the approved plan's file needs version 1", arguments: [
        (#"{"planFile":{"version":1}}"#, true),
        (#"{"planFile":{"version":2}}"#, false),
        (#"{"planFile":true}"#, false),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["planFile"]}}}"#, false),
        ("{}", false),
    ] as [(String, Bool)])
    func planFileNegotiation(metadata: String, expected: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        let outcome = try await ACPConnection(client: mock).initialize()
        #expect((outcome.planFile != nil) == expected)
    }

    @Test("session failures need version 1", arguments: [
        (#"{"sessionFailure":{"version":1}}"#, true),
        (#"{"sessionFailure":{"version":2}}"#, false),
        (#"{"sessionFailure":true}"#, false),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["sessionFailure"]}}}"#, false),
        ("{}", false),
    ] as [(String, Bool)])
    func sessionFailureNegotiation(metadata: String, expected: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        let connection = ACPConnection(client: mock)
        let outcome = try await connection.initialize()
        #expect((outcome.sessionFailure != nil) == expected)
        #expect(connection.negotiatedSessionFailure == expected)
    }

    @Test("agent file change reports need version 1", arguments: [
        (#"{"agentFileChangeReport":{"version":1}}"#, true),
        (#"{"agentFileChangeReport":{"version":2}}"#, false),
        (#"{"agentFileChangeReport":true}"#, false),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["agentFileChangeReport"]}}}"#, false),
        ("{}", false),
    ] as [(String, Bool)])
    func agentFileChangeReportNegotiation(metadata: String, expected: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        let outcome = try await ACPConnection(client: mock).initialize()
        #expect((outcome.agentFileChangeReport != nil) == expected)
    }

    @Test("a prompt carries the file change report request beside the hook token", arguments: [
        (nil, false),
        ("alas-turn:abc", false),
        ("alas-turn:abc", true),
        (nil, true),
    ] as [(String?, Bool)])
    func promptRequestMeta(requestId: String?, withToken: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data(#"{"protocolVersion":1,"agentInfo":{"name":"@alas-ide/codex-acp","version":"2.2.2-alas.4"},"_meta":{"codexHooks":{"version":1,"reviewToken":true}}}"#.utf8)
        }
        mock.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
        let connection = ACPConnection(client: mock)
        connection.codexHooksReviewEnabled = true
        try await connection.initialize()
        if withToken { connection.codexHooksReviewToken = "reviewed" }
        _ = try await connection.prompt(sessionId: "s", blocks: [], fileChangeReportRequestId: requestId,
                                        predictedPromptRequestID: requestId.map { "prediction-\($0)" })
        let params = try #require(mock.sent.last(where: { $0.method == "session/prompt" })?.params)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any])
        let meta = json["_meta"] as? [String: Any]
        if let requestId {
            let request = try #require(meta?["agentFileChangeReportRequest"] as? [String: Any])
            #expect(request["version"] as? Int == 1)
            #expect(request["requestId"] as? String == requestId)
            #expect(meta?["promptSuggestions"] as? [String: String] == ["id": "prediction-\(requestId)"])
        } else {
            #expect(meta?["agentFileChangeReportRequest"] == nil)
            #expect(meta?["promptSuggestions"] == nil)
        }
        #expect((meta?["codexHooks"] as? [String: String]) == (withToken ? ["reviewToken": "reviewed"] : nil))
        #expect((meta == nil) == (requestId == nil && !withToken))
        #expect(meta?["jetbrains"] == nil)
    }

    @Test("a prompt's session failure is honored only when negotiated", arguments: [
        (#"{"sessionFailure":{"version":1}}"#, true),
        (#"{"sessionFailure":{"version":2}}"#, false),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["sessionFailure"]}}}"#, false),
        ("{}", false),
    ] as [(String, Bool)])
    func promptFailureHonoredOnlyWhenNegotiated(metadata: String, honored: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        mock.script(method: "session/prompt") { _ in
            Data(#"{"stopReason":"end_turn","_meta":{"sessionFailure":{"version":1,"id":"t:error","revision":1,"severity":"error","title":"boom"}}}"#.utf8)
        }
        let connection = ACPConnection(client: mock)
        try await connection.initialize()
        let outcome = try await connection.prompt(sessionId: "s", blocks: [])
        #expect(outcome.stopReason.rawValue == .string("end_turn"))
        if honored {
            guard case .record(let record) = outcome.failure else {
                Issue.record("expected a record, got \(outcome.failure)")
                return
            }
            #expect(record.title == "boom")
        } else {
            #expect(outcome.failure == .absent)
        }

        mock.script(method: "session/prompt") { _ in
            Data(#"{"stopReason":"end_turn","_meta":{"sessionFailure":"boom"}}"#.utf8)
        }
        let unreadable = try await connection.prompt(sessionId: "s", blocks: [])
        #expect(unreadable.failure == (honored ? .unreadable : .absent))
    }

    @Test("a prompt defers its acknowledgement only for a failure record", arguments: [
        (#"{"stopReason":"end_turn"}"#, true, false),
        (#"{"stopReason":"end_turn","_meta":{"sessionFailure":{"version":1,"id":"t:e","revision":1,"title":"boom"}}}"#, true, true),
        (#"{"stopReason":"end_turn","_meta":{"sessionFailure":"boom"}}"#, true, true),
        (#"{"stopReason":"end_turn","_meta":{"sessionFailure":{"version":1,"id":"t:e","revision":1,"title":"boom"}}}"#, false, false),
    ] as [(String, Bool, Bool)])
    func promptDefersAcknowledgementOnlyForARecord(body: String, negotiated: Bool, defers: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(negotiated ? #"{"sessionFailure":{"version":1}}"# : "{}")}".utf8)
        }
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/prompt") { _ in
            ACPResponse(body: Data(body.utf8), durableConsumptionAcknowledgement: { acknowledgement.record() })
        }
        let connection = ACPConnection(client: mock)
        try await connection.initialize()
        let outcome = try await connection.prompt(sessionId: "s", blocks: [])
        #expect(acknowledgement.count == (defers ? 0 : 1))
        #expect((outcome.acknowledgement != nil) == defers)
    }

    @Test("fork points need version 1 and a known boundary", arguments: [
        (#"{"forkPoint":{"version":1,"boundary":"message"}}"#, ACPForkPointBoundary.message),
        (#"{"forkPoint":{"version":1,"boundary":"turn"}}"#, .turn),
        (#"{"forkPoint":{"version":2,"boundary":"message"}}"#, nil),
        (#"{"forkPoint":{"version":1,"boundary":"thread"}}"#, nil),
        (#"{"forkPoint":true}"#, nil),
        (#"{"jetbrains":{"air":{"version":1,"capabilities":["forkPoint"]}}}"#, nil),
        ("{}", nil),
    ] as [(String, ACPForkPointBoundary?)])
    func forkPointNegotiation(metadata: String, expected: ACPForkPointBoundary?) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("{\"protocolVersion\":1,\"_meta\":\(metadata)}".utf8)
        }
        #expect(try await ACPConnection(client: mock).initialize().forkPoint?.boundary == expected)
    }

    @Test("session/fork carries the fork target and decodes the adapter's echo", arguments: [true, false])
    func forkSessionForkPoint(withTarget: Bool) async throws {
        let fingerprint = ACPForkPointTarget.fingerprint("hello")
        let mock = ACPMockClient()
        mock.script(method: "session/fork") { request in
            let params = try #require(request.params)
            let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? [String: Any])
            let meta = json["_meta"] as? [String: Any]
            if withTarget {
                let target = try #require(meta?["forkPoint"] as? [String: Any])
                #expect(target["messageId"] as? String == "msg_1")
                #expect(target["messageFingerprint"] as? String == fingerprint)
                #expect(target["messageOccurrence"] as? Int == 2)
                #expect(target.count == 3)
            } else {
                #expect(json["_meta"] == nil)
            }
            return Data(#"{"sessionId":"f","_meta":{"forkPoint":{"boundary":"turn","messageId":"i1","turnId":"t1","lastItemId":"i2","matchedBy":"fingerprint"}}}"#.utf8)
        }
        let target = withTarget
            ? ACPForkPointTarget(messageId: "msg_1", messageFingerprint: fingerprint, messageOccurrence: 2)
            : nil
        let result = try await ACPConnection(client: mock).forkSession(
            cwd: "/p", sessionId: "s", mcpServers: [], forkPoint: target)
        let echo = ACPForkPointEcho(
            boundary: .turn, messageId: "i1", turnId: "t1", lastItemId: "i2", matchedBy: .fingerprint)
        #expect(result.forkPoint == echo)
        #expect(result.withSessionId("x").forkPoint == echo)
        #expect(result.withForkPoint(nil).forkPoint == nil)
        let reencoded = try JSONDecoder().decode(ACPSessionNewResult.self, from: JSONEncoder().encode(result))
        #expect(reencoded.forkPoint == echo)
    }

    @Test("only the adapter's own -32602 refusal maps to a fork point failure", arguments: [
        (ACPClientError.jsonrpc(.init(code: -32602, message: "m", data: AnyCodable(["forkPoint": ["reason": "notFound"]]))) as any Error, ACPForkPointFailure.notFound),
        (ACPClientError.jsonrpc(.init(code: -32602, message: "m", data: AnyCodable(["forkPoint": ["field": "messageId"]]))), .malformed),
        (RemoteHelperClientError.jsonrpc(.init(code: -32602, message: "m", data: AnyCodable(["forkPoint": ["reason": "notFound"]]))), .notFound),
        // Codex refuses a target from a client that didn't declare the extension.
        (ACPClientError.jsonrpc(.init(code: -32602, message: "m", data: AnyCodable(["forkPoint": ["reason": "notNegotiated"]]))), .unsupported),
        // A raw stdio error projects `data` to its `kind`; the refusal is in the frame.
        (ACPRawRPCError(delivery: ACPRawRPCDelivery(
            frame: Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"m","data":{"forkPoint":{"reason":"notFound"}}}}"#.utf8),
            connectionID: UUID(), source: .stdio(requestID: .number(1), method: "session/fork")),
            rpcError: .init(code: -32602, message: "m", data: nil)), .notFound),
        // Both adapters refuse a cursor they don't hold this way.
        (ACPClientError.jsonrpc(.init(code: -32602, message: "m", data: AnyCodable(["cursorId": "before:gone"]))), .notFound),
        (ACPClientError.jsonrpc(.init(code: -32602, message: "m", data: AnyCodable(["other": "x"]))), nil),
        (ACPClientError.jsonrpc(.init(code: -32603, message: "m", data: AnyCodable(["forkPoint": ["reason": "notFound"]]))), nil),
        (CancellationError(), nil),
    ] as [(any Error, ACPForkPointFailure?)])
    func forkPointRejection(error: any Error, expected: ACPForkPointFailure?) {
        #expect(ACPForkPointFailure.rejection(from: error) == expected)
    }

    @Test("a fork fingerprint is the SHA-256 of the exact UTF-8 text")
    func forkPointFingerprint() {
        #expect(ACPForkPointTarget.fingerprint("abc") == "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(ACPForkPointTarget.fingerprint("\u{e9}") != ACPForkPointTarget.fingerprint("e\u{301}"))
    }

    @Test("only a session index adapter's unknown-session error counts as deleted", arguments: [
        (-32002, true, true),
        (-32603, true, false),
        (-32002, false, false),
    ])
    func deleteUnknownSession(code: Int, sessionIndex: Bool, deleted: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data((sessionIndex
                ? #"{"protocolVersion":1,"_meta":{"sessionIndex":{"version":1,"capabilities":[]}}}"#
                : #"{"protocolVersion":1}"#).utf8)
        }
        mock.script(method: "session/delete") { _ in
            throw ACPClientError.jsonrpc(.init(code: code, message: "error", data: nil))
        }
        let connection = ACPConnection(client: mock)
        _ = try await connection.initialize()
        if deleted {
            try await connection.deleteSession(sessionId: "gone")
        } else {
            await #expect(throws: (any Error).self) { try await connection.deleteSession(sessionId: "gone") }
        }
    }

    @Test("top-level goal negotiation preserves valid sibling capabilities", arguments: [false, true])
    func topLevelGoalCapability(malformedTasks: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            Data("""
            {"protocolVersion":1,
             "_meta":{"goal":{"version":1,"controlMethod":"_session/goal","actions":["set","clear"]},
                      "async-tasks":\(malformedTasks ? "true" : "null"),"steering":{"supported":true},
                      "contextUsage":{"supported":true}},
             "agentCapabilities":{"_meta":{"goal":{"version":1,"controlMethod":"_legacy/goal","actions":["set"]}}}}
            """.utf8)
        }
        let initialized = try await ACPConnection(client: mock).initialize()
        #expect(initialized.goalCapability?.controlMethod == "_session/goal")
        #expect(initialized.goalCapability?.actions == [.set, .clear])
        #expect(initialized.supportsSteering)
        #expect(initialized.supportsContextBreakdown)
    }

    @Test("context breakdown tolerates missing and malformed fields")
    func contextBreakdownDecodesLeniently() async throws {
        let mock = ACPMockClient()
        mock.script(method: "_alas/context_usage") { _ in
            Data("""
            {"categories":[{"name":"Messages","tokens":40,"color":"x","kind":"used"},
                           {"name":"Later","tokens":5,"color":"x","kind":"someday"}],
             "maxTokens":200,"memoryFiles":"oops",
             "skills":{"totalSkills":3,"includedSkills":2,"tokens":9}}
            """.utf8)
        }
        let breakdown = try await ACPConnection(client: mock).contextBreakdown(sessionId: "s1", detail: "full")
        #expect(breakdown.categories.map(\.kind) == [.used, .unknown])
        #expect(breakdown.maxTokens == 200)
        #expect(breakdown.memoryFiles.isEmpty)
        #expect(breakdown.skills?.includedSkills == 2)
        #expect(breakdown.skills?.skillFrontmatter == nil)
    }

    @Test("deleteSession sends session/delete with the wire id and accepts an empty result")
    func deleteSessionRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/delete") { _ in Data("{}".utf8) }
        let connection = ACPConnection(client: mock)

        try await connection.deleteSession(sessionId: "remote-42")

        let request = try #require(mock.sent.last)
        #expect(request.method == "session/delete")
        #expect(request.params as? ACPSessionDeleteParams == .init(sessionId: "remote-42"))
    }

    @Test("deleteSession accepts an unknown session")
    func deleteUnknownSession() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/delete") { _ in Data("{}".utf8) }

        try await ACPConnection(client: mock).deleteSession(sessionId: "already-missing")

        #expect(mock.sent.map(\.method) == ["session/delete"])
    }

    @Test(
        "goal controls use the advertised method and exact payload",
        arguments: [
            (ACPGoalAction.set, Optional("  Ship goal controls  "), Optional("Ship goal controls")),
            (ACPGoalAction.clear, nil, nil),
        ]
    )
    func goalControlRPC(
        action: ACPGoalAction,
        objective: String?,
        expectedObjective: String?
    ) async throws {
        let mock = ACPMockClient()
        mock.script(method: "_session/goal") { _ in Data("{}".utf8) }
        let capability = ACPGoalCapability(
            version: 1,
            controlMethod: "_session/goal",
            actions: [.set, .clear]
        )

        try await ACPConnection(client: mock).controlGoal(
            sessionId: "remote-42",
            capability: capability,
            action: action,
            objective: objective
        )

        #expect(mock.sent.count == 1)
        let request = try #require(mock.sent.first)
        #expect(request.method == "_session/goal")
        let params = try #require(request.params as? ACPGoalControlParams)
        #expect(params.sessionId == "remote-42")
        #expect(params.action == action)
        #expect(params.objective == expectedObjective)
    }

    @Test(
        "invalid goal controls fail before dispatch",
        arguments: [
            (ACPGoalAction.pause, Optional<String>.none),
            (ACPGoalAction.set, Optional(" \n ")),
        ]
    )
    func invalidGoalControl(action: ACPGoalAction, objective: String?) async {
        let mock = ACPMockClient()
        let capability = ACPGoalCapability(
            version: 1,
            controlMethod: "_session/goal",
            actions: [.set]
        )

        do {
            try await ACPConnection(client: mock).controlGoal(
                sessionId: "remote-42",
                capability: capability,
                action: action,
                objective: objective
            )
            Issue.record("Expected invalid goal control to fail")
        } catch is ACPGoalControlError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(mock.sent.isEmpty)
    }

    @Test("initialize + new session populates sessionId, models, modes")
    func newSession() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1, agentCapabilities: nil, authMethods: []))
        }
        mock.script(method: "session/new") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "s1",
                availableModels: [.init(id: "sonnet", name: "Sonnet")],
                availableModes: [.init(id: "agent", name: "Agent")],
                currentModel: "sonnet", currentMode: "agent",
                promptSuggestions: []))
        }

        let conn = ACPConnection(client: mock)
        try await conn.initialize()
        let mcpServers: [ACPMCPServer] = [.stdio(name: "files", command: "mcp-files", args: ["--root", "/tmp"], env: [])]
        let new = try await conn.newSession(cwd: "/tmp", mcpServers: mcpServers)
        #expect(new.sessionId == "s1")
        #expect(new.availableModels.count == 1)
        #expect(new.availableModes.first?.id == "agent")
        let params = try #require(mock.sent.last?.params as? ACPSessionNewParams)
        #expect(params.mcpServers == mcpServers)
    }

    @Test("initialize requires explicit top-level steering support", arguments: [
        (#""_meta":{"steering":{"supported":true}}"#, true),
        (#""_meta":{"steering":{"supported":false}}"#, false),
        (#""_meta":{"steering":{"supported":"true"}}"#, false),
        (#""_meta":{"steering":null}"#, false),
        (#""agentCapabilities":{"_meta":{"steering":{"supported":true}}}"#, false),
        (#""authMethods":[]"#, false)
    ])
    func initializeRequiresExplicitSteeringSupport(metadata: String, supported: Bool) async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in Data("{\"protocolVersion\":1,\(metadata)}".utf8) }
        #expect(try await ACPConnection(client: mock).initialize().supportsSteering == supported)
    }

    @Test("steering requests leave idle fallback delivery owned by the host")
    func steeringRequestsHostOwnedIdleFallback() async throws {
        let mock = ACPMockClient()
        mock.script(method: "_session/steering") { request in
            let data = try JSONEncoder().encode(try #require(request.params as? ACPSteeringParams))
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["sessionId"] as? String == "s")
            let meta = try #require(json["_meta"] as? [String: [String: String]])
            #expect(meta["steering"]?["idleBehavior"] == "promptRequired")
            return Data(#"{"outcome":"promptRequired","reason":"noRunningTurn"}"#.utf8)
        }
        #expect(try await ACPConnection(client: mock).steer(sessionId: "s", blocks: [.text("redirect")]).outcome.get() == .promptRequired)
    }

    @Test("initialize returns prompt capabilities")
    func initializeReturnsPromptCapabilities() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            """
            {
              "protocolVersion": 1,
              "agentCapabilities": {
                "promptCapabilities": {
                  "image": true,
                  "audio": false,
                  "embeddedContext": true
                },
                "mcpCapabilities": {
                  "http": true,
                  "sse": true
                },
                "_meta": {
                  "goal": {
                    "version": 1,
                    "controlMethod": "_session/goal",
                    "actions": ["set", "clear"]
                  }
                }
              },
              "authMethods": [
                { "id": "claude-ai-login", "name": "Claude Subscription", "type": "terminal" }
              ]
            }
            """.data(using: .utf8)!
        }

        let conn = ACPConnection(client: mock)
        let initialized = try await conn.initialize()

        #expect(initialized.promptCapabilities.image == true)
        #expect(initialized.promptCapabilities.audio == false)
        #expect(initialized.promptCapabilities.embeddedContext == true)
        #expect(initialized.authMethods.map(\.id) == ["claude-ai-login"])
        #expect(initialized.mcpCapabilities == .init(http: true, sse: true))
        #expect(initialized.goalCapability?.controlMethod == "_session/goal")
        #expect(initialized.goalCapability?.actions == [.set, .clear])
    }

    @Test("initialize reports whether the agent advertises the auth status marker")
    func initializeReportsAuthStatusMarker() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            """
            {
              "protocolVersion": 1,
              "agentCapabilities": { "_meta": { "authStatus": {} } }
            }
            """.data(using: .utf8)!
        }

        let conn = ACPConnection(client: mock)
        let initialized = try await conn.initialize()

        #expect(initialized.advertisesAuthStatus == true)
    }

    @Test("initialize defaults advertisesAuthStatus to false when the marker is absent")
    func initializeDefaultsAuthStatusMarkerToFalse() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }

        let conn = ACPConnection(client: mock)
        let initialized = try await conn.initialize()

        #expect(initialized.advertisesAuthStatus == false)
    }

    @Test("initialize can suppress terminal capability")
    func initializeSuppressesTerminalCapability() async throws {
        let mock = ACPMockClient()
        mock.advertisesTerminalCapability = false
        mock.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }

        let conn = ACPConnection(client: mock)
        try await conn.initialize()

        let params = try #require(mock.sent.first?.params as? ACPInitializeParams)
        #expect(params.clientCapabilities.terminal == false)
    }

    @Test("startup methods carry broker operation keys")
    func startupMethodsCarryBrokerOperationKeys() async throws {
        let mock = ACPMockClient()
        mock.script(method: "initialize") { _ in
            try JSONEncoder().encode(ACPInitializeResult(
                protocolVersion: 1,
                agentCapabilities: nil,
                authMethods: []
            ))
        }
        mock.script(method: "session/new") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote-new",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        mock.script(method: "session/load") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote-loaded",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }
        mock.script(method: "session/resume") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote-resumed",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }

        let conn = ACPConnection(client: mock)
        try await conn.initialize(brokerOperationKey: "startup:init")
        _ = try await conn.newSession(cwd: "/tmp", mcpServers: [], brokerOperationKey: "startup:new")
        _ = try await conn.loadSession(
            cwd: "/tmp",
            sessionId: "remote-1",
            mcpServers: [],
            brokerOperationKey: "startup:load"
        )
        _ = try await conn.resumeSession(
            cwd: "/tmp",
            sessionId: "remote-1",
            mcpServers: [],
            brokerOperationKey: "startup:resume"
        )

        #expect(mock.sent.map(\.brokerOperationKey) == [
            "startup:init",
            "startup:new",
            "startup:load",
            "startup:resume"
        ])
    }

    @Test("session meta, instructions, and hooks ride on session/new, load, resume, and fork")
    func sessionMetaOnEveryStartupRequest() async throws {
        let mock = ACPMockClient()
        for method in ["session/new", "session/load", "session/resume", "session/fork"] {
            mock.script(method: method) { _ in
                try JSONEncoder().encode(ACPSessionNewResult(
                    sessionId: "remote",
                    availableModels: [],
                    availableModes: [],
                    currentModel: nil,
                    currentMode: nil,
                    promptSuggestions: []
                ))
            }
        }
        let meta = try #require(ACPNativeDelegationControls.sessionMeta(
            agentID: "claude",
            nativeSubagentsDisabled: true,
            isDelegatedChild: false
        ))
        let conn = ACPConnection(client: mock, sessionMeta: meta)
        conn.sessionInstructions = "Review migrations."
        let hooks = try LSPJSONValue.decode(from: Data(#"{"Stop":[{"hooks":[{"command":"true","type":"command"}]}]}"#.utf8))
        conn.sessionHooks = hooks
        var expected = meta
        expected.systemPrompt = .init(append: "Review migrations.")
        expected.claudeCode?.options.settings = .init(hooks: hooks)

        _ = try await conn.newSession(cwd: "/tmp", mcpServers: [])
        _ = try await conn.loadSession(cwd: "/tmp", sessionId: "remote", mcpServers: [])
        _ = try await conn.resumeSession(cwd: "/tmp", sessionId: "remote", mcpServers: [])
        _ = try await conn.forkSession(cwd: "/tmp", sessionId: "remote", mcpServers: [])

        #expect(mock.sent.map(\.method) == ["session/new", "session/load", "session/resume", "session/fork"])
        let newParams = try #require(mock.sent.first?.params as? ACPSessionNewParams)
        #expect(newParams.meta == expected)
        for request in mock.sent.dropFirst() {
            #expect((request.params as? ACPSessionLoadParams)?.meta == expected, "\(request.method)")
        }
        // The wire key is `_meta`, and it is omitted when no policy applies.
        let wire = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(newParams)) as? [String: Any]
        )
        let wireMeta = try #require(wire["_meta"] as? [String: Any])
        let options = (wireMeta["claudeCode"] as? [String: Any])
            .flatMap { $0["options"] as? [String: Any] }
        #expect(options?["disallowedTools"] as? [String] == meta.claudeCode?.options.disallowedTools)
        // Always an object: the adapter reads a string as a settings file path.
        let settings = try #require(options?["settings"] as? [String: Any])
        #expect(Array(settings.keys) == ["hooks"])
        #expect((settings["hooks"] as? [String: Any])?["Stop"] != nil)
        // Without a native-subagent policy the hooks go alone; an empty
        // `disallowedTools` would change the adapter's session fingerprint.
        let hooksOnly = ACPConnection(client: mock)
        hooksOnly.sessionHooks = hooks
        _ = try await hooksOnly.newSession(cwd: "/tmp", mcpServers: [])
        let hooksOnlyParams = try #require(mock.sent.last?.params as? ACPSessionNewParams)
        let hooksOnlyWire = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(hooksOnlyParams)) as? [String: Any]
        )
        let hooksOnlyOptions = try #require(((hooksOnlyWire["_meta"] as? [String: Any])?["claudeCode"] as? [String: Any])?["options"] as? [String: Any])
        #expect(Array(hooksOnlyOptions.keys) == ["settings"])
        // Only the append form: a bare string would replace Claude's whole system prompt.
        #expect(wireMeta["systemPrompt"] as? [String: String] == ["append": "Review migrations."])
        let plain = try #require(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(ACPSessionNewParams(cwd: "/tmp", mcpServers: []))
            ) as? [String: Any]
        )
        #expect(plain["_meta"] == nil)
        // antigravity-acp reads only the camelCase `_meta.agy.disabledTools`.
        let agyWire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            ACPSessionNewParams(cwd: "/tmp", mcpServers: [], meta: .init(agy: .init(disabledTools: ["start_subagent"])))
        )) as? [String: Any])
        let agyMeta = try #require(agyWire["_meta"] as? [String: Any])
        #expect(agyMeta["claudeCode"] == nil)
        #expect((agyMeta["agy"] as? [String: Any])?["disabledTools"] as? [String] == ["start_subagent"])
    }

    @Test("MCP startup wait applies only to codex-acp releases that honor it", arguments: [
        ("@alas-ide/codex-acp", "2.2.2-alas.1", true),
        ("@agentclientprotocol/codex-acp", "2.0.0", true),
        ("@agentclientprotocol/codex-acp", "1.13.1", false),
        ("@alas-ide/codex-acp", "unknown", false),
        ("codex-acp", "2.2.2", false),
        ("@alas-ide/claude-agent-acp", "2.2.2", false),
    ])
    func mcpStartupWaitPolicy(name: String, version: String, waits: Bool) {
        #expect(ACPMCPStartupWaitPolicy.timeoutMilliseconds(for: .init(name: name, version: version))
            == (waits ? 3000 : nil))
    }

    @Test("MCP startup wait rides on session/new, resume, and fork with requested servers, never on load")
    func mcpStartupWaitOnSessionStartRequests() async throws {
        let mock = ACPMockClient()
        for method in ["session/new", "session/load", "session/resume", "session/fork"] {
            mock.script(method: method) { _ in
                try JSONEncoder().encode(ACPSessionNewResult(
                    sessionId: "remote",
                    availableModels: [],
                    availableModes: [],
                    currentModel: nil,
                    currentMode: nil,
                    promptSuggestions: []
                ))
            }
        }
        let delegation = ACPSessionMeta(claudeCode: .init(options: .init(disallowedTools: ["Agent"])))
        let conn = ACPConnection(client: mock, sessionMeta: delegation)
        conn.mcpStartupAwaitTimeoutMs = ACPMCPStartupWaitPolicy.timeoutMilliseconds
        let servers: [ACPMCPServer] = [.stdio(name: "docs", command: "docs-mcp", args: [], env: [])]

        _ = try await conn.newSession(cwd: "/tmp", mcpServers: servers)
        _ = try await conn.loadSession(cwd: "/tmp", sessionId: "remote", mcpServers: servers)
        _ = try await conn.resumeSession(cwd: "/tmp", sessionId: "remote", mcpServers: servers)
        _ = try await conn.forkSession(cwd: "/tmp", sessionId: "remote", mcpServers: servers)
        _ = try await conn.newSession(cwd: "/tmp", mcpServers: [])

        var waiting = delegation
        waiting.mcpStartupAwaitTimeoutMs = 3000
        let metas = mock.sent.map { request in
            (request.params as? ACPSessionNewParams)?.meta ?? (request.params as? ACPSessionLoadParams)?.meta
        }
        #expect(metas == [waiting, delegation, waiting, waiting, delegation])

        let wire = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(ACPSessionNewParams(cwd: "/tmp", mcpServers: servers, meta: waiting))
        ) as? [String: Any])
        #expect((wire["_meta"] as? [String: Any])?["mcpStartupAwaitTimeoutMs"] as? Int == 3000)
    }

    @Test("loadSession sends session/load with cwd and remote session id")
    func loadSessionRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/load") { _ in
            try JSONEncoder().encode(ACPSessionNewResult(
                sessionId: "remote-restored",
                availableModels: [],
                availableModes: [],
                currentModel: nil,
                currentMode: nil,
                promptSuggestions: []
            ))
        }

        let conn = ACPConnection(client: mock)
        let mcpServers: [ACPMCPServer] = [.http(name: "remote", url: "https://mcp.example.com", headers: [])]
        let result = try await conn.loadSession(cwd: "/tmp/wt", sessionId: "remote-old", mcpServers: mcpServers)

        #expect(result.sessionId == "remote-restored")
        let req = try #require(mock.sent.last)
        #expect(req.method == "session/load")
        let params = try #require(req.params as? ACPSessionLoadParams)
        #expect(params.cwd == "/tmp/wt")
        #expect(params.sessionId == "remote-old")
        #expect(params.mcpServers == mcpServers)
    }

    @Test("resumeSession sends session/resume and preserves the requested id for an empty result")
    func resumeSessionRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/resume") { _ in Data("{}".utf8) }

        let conn = ACPConnection(client: mock)
        let mcpServers: [ACPMCPServer] = [.sse(name: "events", url: "https://mcp.example.com/events", headers: [])]
        let result = try await conn.resumeSession(cwd: "/tmp/wt", sessionId: "remote-old", mcpServers: mcpServers)

        #expect(result.sessionId == "remote-old")
        let req = try #require(mock.sent.last)
        #expect(req.method == "session/resume")
        let params = try #require(req.params as? ACPSessionResumeParams)
        #expect(params.cwd == "/tmp/wt")
        #expect(params.sessionId == "remote-old")
        #expect(params.mcpServers == mcpServers)
    }

    @Test("forkSession carries broker key and defers durable acknowledgement")
    func forkSessionDurableRPC() async throws {
        let mock = ACPMockClient()
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/fork") { _ in
            ACPResponse(
                body: try JSONEncoder().encode(ACPSessionNewResult(
                    sessionId: "forked",
                    availableModels: [],
                    availableModes: [],
                    currentModel: nil,
                    currentMode: nil,
                    promptSuggestions: []
                )),
                durableConsumptionAcknowledgement: { acknowledgement.record() }
            )
        }
        let connection = ACPConnection(client: mock)

        let result = try await connection.forkSession(
            cwd: "/tmp/wt",
            sessionId: "source-remote",
            mcpServers: [],
            brokerOperationKey: "startup:target:session/fork:source-remote"
        )

        #expect(result.sessionId == "forked")
        #expect(mock.sent.last?.brokerOperationKey == "startup:target:session/fork:source-remote")
        #expect(acknowledgement.count == 0)
        connection.acknowledgeDurableSessionResponses()
        #expect(acknowledgement.count == 1)
    }

    @Test("forkSession rejects an empty session id without consuming its durable response")
    func forkSessionRejectsEmptySessionID() async throws {
        let mock = ACPMockClient()
        let acknowledgement = DurableAcknowledgementRecorder()
        mock.scriptResponse(method: "session/fork") { _ in
            ACPResponse(
                body: try JSONEncoder().encode(ACPSessionNewResult(
                    sessionId: "",
                    availableModels: [],
                    availableModes: [],
                    currentModel: nil,
                    currentMode: nil,
                    promptSuggestions: []
                )),
                durableConsumptionAcknowledgement: { acknowledgement.record() }
            )
        }
        let connection = ACPConnection(client: mock)

        do {
            _ = try await connection.forkSession(
                cwd: "/tmp/wt",
                sessionId: "source-remote",
                mcpServers: []
            )
            Issue.record("Expected an empty fork session id to be rejected")
        } catch is DecodingError {
            // Expected.
        }

        #expect(acknowledgement.count == 0)
        connection.acknowledgeDurableSessionResponses()
        #expect(acknowledgement.count == 1)
    }

    @Test("listSessions sends cwd and opaque cursor and decodes a page")
    func listSessionsRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/list") { _ in
            try JSONEncoder().encode(ACPSessionListResult(
                sessions: [.init(
                    sessionId: "remote-1",
                    cwd: "/tmp/wt",
                    title: "Fix tests",
                    updatedAt: "2026-07-10T10:00:00Z"
                )],
                nextCursor: "page-2"
            ))
        }

        let conn = ACPConnection(client: mock)
        let result = try await conn.listSessions(cwd: "/tmp/wt", cursor: "page-1")

        #expect(result.sessions.map(\.sessionId) == ["remote-1"])
        #expect(result.nextCursor == "page-2")
        let req = try #require(mock.sent.last)
        let params = try #require(req.params as? ACPSessionListParams)
        #expect(params.cwd == "/tmp/wt")
        #expect(params.cursor == "page-1")
    }

    @Test("authenticate sends method id")
    func authenticateRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "authenticate") { _ in Data() }

        let conn = ACPConnection(client: mock)
        try await conn.authenticate(methodId: "claude-login")

        let req = try #require(mock.sent.last)
        #expect(req.method == "authenticate")
        let params = try #require(req.params as? ACPAuthenticateParams)
        #expect(params.methodId == "claude-login")
    }

    @Test("session/options previews a workspace and its extra directories without a session")
    func sessionOptionsRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/options") { _ in
            Data(#"{"configOptions":[{"id":"model","name":"Model","type":"select","category":"model","currentValue":"opus","options":[{"value":"opus","name":"Opus"}]}]}"#.utf8)
        }

        let preview = try await ACPConnection(client: mock)
            .sessionOptions(cwd: "/work/project", additionalDirectories: ["/work/shared"])

        let params = try #require(mock.sent.last?.params as? ACPSessionOptionsParams)
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(params)) as? NSDictionary
        #expect(wire == ["cwd": "/work/project", "additionalDirectories": ["/work/shared"]])
        #expect(preview.configOptions.map(\.id) == ["model"])
    }

    @Test("setConfigOption sends session/set_config_option with sessionId, configId, value")
    func setConfigOptionRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/set_config_option") { _ in
            Data()
        }

        let conn = ACPConnection(client: mock)
        _ = try await conn.setConfigOption(sessionId: "sess-1", configId: "effort", value: .string("high"))

        let req = try #require(mock.sent.last)
        #expect(req.method == "session/set_config_option")

        let params = try #require(req.params as? ACPSessionSetConfigOptionParams)
        #expect(params.sessionId == "sess-1")
        #expect(params.configId == "effort")
        #expect(params.value == .string("high"))
    }

    @Test("setConfigOption returns refreshed configOptions from response")
    func setConfigOptionAppliesResponse() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/set_config_option") { _ in
            """
            {"configOptions":[
                {"id":"effort","name":"Effort","type":"select","currentValue":"high",
                 "options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}
            ]}
            """.data(using: .utf8)!
        }

        let conn = ACPConnection(client: mock)
        let result = try await conn.setConfigOption(sessionId: "s", configId: "effort", value: .string("high"))
        #expect(result.count == 1)
        #expect(result[0].currentValue == .string("high"))
        #expect(result[0].options.count == 2)
    }

    @Test("setConfigOption returns empty when agent omits the echo")
    func setConfigOptionEmptyResponse() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/set_config_option") { _ in Data() }
        let conn = ACPConnection(client: mock)
        let result = try await conn.setConfigOption(sessionId: "s", configId: "effort", value: .string("high"))
        #expect(result.isEmpty)
    }

    @Test("listProviders sends an empty providers/list request and decodes non-secret state")
    func listProvidersRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "providers/list") { _ in
            Data("""
            {
              "providers": [{
                "providerId": "main",
                "name": "Company gateway",
                "supported": ["anthropic", "future-protocol"],
                "required": false,
                "current": {
                  "apiType": "anthropic",
                  "baseUrl": "https://gateway.example/v1",
                  "headers": { "Authorization": "Bearer secret" },
                  "future": true
                },
                "future": { "field": true }
              }],
              "future": true
            }
            """.utf8)
        }

        let providers = try await ACPConnection(client: mock).listProviders()

        #expect(mock.sent.last?.method == "providers/list")
        #expect(mock.sent.last?.params is ACPProvidersListParams)
        #expect(providers == [ACPProviderInfo(
            providerId: "main",
            name: "Company gateway",
            supported: ["anthropic", "future-protocol"],
            required: false,
            current: .init(apiType: "anthropic", baseUrl: "https://gateway.example/v1")
        )])
        #expect(String(describing: providers).contains("secret") == false)
    }

    @Test("setProvider sends the complete providers/set shape then refreshes adapter state")
    func setProviderRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "providers/set") { _ in Data("{}".utf8) }
        mock.script(method: "providers/list") { _ in
            Data("""
            {"providers":[{"providerId":"main","supported":["anthropic"],"required":false,
              "current":{"apiType":"anthropic","baseUrl":"https://gateway.example/v1"}}]}
            """.utf8)
        }
        let connection = ACPConnection(client: mock)

        let providers = try await connection.setProvider(.init(
            providerId: "main",
            apiType: "anthropic",
            baseUrl: "https://gateway.example/v1",
            headers: ["Authorization": "Bearer secret"]
        ))

        #expect(mock.sent.map(\.method).suffix(2) == ["providers/set", "providers/list"])
        let params = try #require(mock.sent.dropLast().last?.params as? ACPProviderSetParams)
        #expect(params.providerId == "main")
        #expect(params.apiType == "anthropic")
        #expect(params.baseUrl == "https://gateway.example/v1")
        #expect(params.headers == ["Authorization": "Bearer secret"])
        #expect(providers.first?.current?.baseUrl == "https://gateway.example/v1")
    }

    @Test("provider mutation errors propagate without listing stale state")
    func setProviderErrorPropagation() async throws {
        let mock = ACPMockClient()
        let expected = JSONRPCError(code: -32602, message: "unsupported provider", data: nil)
        mock.script(method: "providers/set") { _ in throw expected }
        let connection = ACPConnection(client: mock)

        do {
            _ = try await connection.setProvider(.init(
                providerId: "main",
                apiType: "anthropic",
                baseUrl: "https://gateway.example/v1"
            ))
            Issue.record("Expected providers/set to fail")
        } catch let error as JSONRPCError {
            #expect(error == expected)
        }

        #expect(mock.sent.map(\.method) == ["providers/set"])
    }

    @Test("disableProvider sends providers/disable then refreshes adapter state")
    func disableProviderRPC() async throws {
        let mock = ACPMockClient()
        mock.script(method: "providers/disable") { _ in Data("{}".utf8) }
        mock.script(method: "providers/list") { _ in
            Data("{\"providers\":[{\"providerId\":\"main\",\"supported\":[\"anthropic\"],\"required\":false,\"current\":null}]}".utf8)
        }

        let providers = try await ACPConnection(client: mock).disableProvider(providerId: "main")

        #expect(mock.sent.map(\.method).suffix(2) == ["providers/disable", "providers/list"])
        let params = try #require(mock.sent.dropLast().last?.params as? ACPProviderDisableParams)
        #expect(params.providerId == "main")
        #expect(providers.first?.current == nil)
    }
}

private final class DurableAcknowledgementRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func record() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}
