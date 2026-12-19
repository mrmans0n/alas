import Foundation
import Testing
import AlasCore

struct ACPAgentSetupFailureTests {
    private static func rpc(_ json: String) throws -> JSONRPCError {
        try JSONDecoder().decode(JSONRPCError.self, from: Data(json.utf8))
    }

    @Test("an invalid Claude settings file is a setup failure naming each file once")
    func settingsFailure() throws {
        let error = ACPClientError.jsonrpc(try Self.rpc(#"""
        {"code":-32603,"message":"Internal error: Claude Code skipped 2 settings files. Fix them.",
         "data":{"settingsErrors":[
           {"file":"/u/.claude/settings.json","path":"","message":"Invalid JSON"},
           {"file":"/u/.claude/settings.json","path":"hooks","message":"Expected array"},
           {"path":"","message":"no file"}]}}
        """#))
        let failure = try #require(ACPAgentSettingsFailure(error: error))
        #expect(failure.message == "Claude Code skipped 2 settings files. Fix them.")
        #expect(failure.files == ["/u/.claude/settings.json"])
    }

    @Test("only a -32603 with settings errors is a settings failure", arguments: [
        #"{"code":-32603,"message":"boom"}"#,
        #"{"code":-32603,"message":"boom","data":{"settingsErrors":[]}}"#,
        #"{"code":-32600,"message":"boom","data":{"settingsErrors":[{"file":"/f","path":"","message":"m"}]}}"#,
    ])
    func notASettingsFailure(json: String) throws {
        #expect(ACPAgentSettingsFailure(error: ACPClientError.jsonrpc(try Self.rpc(json))) == nil)
    }

    @Test("a refused restore shows the agent's message when it says what is wrong", arguments: [
        (#"{"code":-32602,"message":"cwd differs"}"#, Optional("cwd differs")),
        (#"{"code":-32600,"message":"Continue it on \"openai\".","data":{"reason":"model_provider_mismatch"}}"#,
         "Continue it on \"openai\"."),
        (#"{"code":-32600,"message":"bad request"}"#, nil),
        (#"{"code":-32603,"message":"boom","data":{"reason":"x"}}"#, nil),
    ] as [(String, String?)])
    func restoreFailureMessage(json: String, expected: String?) throws {
        #expect(ACPRestoreFailureMessage.message(from: ACPClientError.jsonrpc(try Self.rpc(json))) == expected)
    }

    @Test("a thread_active_writer refusal is a held session, with the prefix dropped", arguments: [
        (#"{"code":-32600,"message":"Invalid request: In use by Claude Code. Close it there.","data":{"reason":"thread_active_writer"}}"#,
         Optional("In use by Claude Code. Close it there.")),
        (#"{"code":-32600,"message":"In use","data":{"reason":"model_provider_mismatch"}}"#, nil),
        (#"{"code":-32603,"message":"In use","data":{"reason":"thread_active_writer"}}"#, nil),
    ] as [(String, String?)])
    func heldSession(json: String, expected: String?) throws {
        #expect(ACPSessionHeld(error: ACPClientError.jsonrpc(try Self.rpc(json)))?.message == expected)
    }

    @Test("a held refusal is recognized inside an ACP v2 raw error and a broker's durable replay error")
    func heldSessionFromRawFrame() throws {
        let frame = Data(#"""
        {"jsonrpc":"2.0","id":3,"error":{"code":-32600,"message":"In use by the Codex app.","data":{"reason":"thread_active_writer"}}}
        """#.utf8)
        let projected = JSONRPCError(code: -32600, message: "In use by the Codex app.", data: nil)
        let stdio = ACPRawRPCError(delivery: ACPRawRPCDelivery(
            frame: frame, connectionID: UUID(), source: .stdio(requestID: .number(3), method: "session/load")),
            rpcError: projected)
        let broker = ACPBrokerRawRPCError(frame: .init(bytes: frame), rpcError: projected)
        #expect(ACPSessionHeld(error: stdio)?.message == "In use by the Codex app.")
        #expect(ACPSessionHeld(error: broker)?.message == "In use by the Codex app.")
        let replayed = ACPBrokerDurableCompletionReplayError(
            outcome: .init(result: nil, error: JSONRPCError(
                code: -32600, message: "In use by the Codex app.", data: AnyCodable(["reason": "thread_active_writer"]))),
            underlying: JSONRPCError(code: -32603, message: "Replay failed", data: nil))
        #expect(ACPSessionHeld(error: replayed)?.message == "In use by the Codex app.")
    }

    @Test("deleting a session whose forks still read its history says to delete the forks first")
    func deleteWithForks() async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/delete") { _ in
            throw ACPClientError.jsonrpc(try Self.rpc(
                #"{"code":-32600,"message":"forked history still references it","data":{"reason":"forked_history_in_use"}}"#))
        }
        await #expect(throws: ACPSessionDiscoveryError.forkedHistoryInUse) {
            try await ACPConnection(client: mock).deleteSession(sessionId: "s")
        }
    }
}
