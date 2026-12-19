import Foundation
import Testing
import AlasCore

struct ACPSessionCursorTests {
    private static func update(_ json: String) throws -> ACPSessionUpdate {
        try JSONDecoder().decode(ACPSessionUpdate.self, from: Data(json.utf8))
    }

    @Test(arguments: [
        (#"{"type":"user_message","messageId":"u2","position":"before"}"#, #"{"fork":{},"rewind":{}}"#,
         ACPSessionCursor(cursorId: "c", anchor: .init(entity: .userMessage("u2"), position: .before), canRewind: true)),
        (#"{"type":"agent_message","messageId":"a1","position":"after"}"#, #"{"fork":{}}"#,
         ACPSessionCursor(cursorId: "c", anchor: .init(entity: .agentMessage("a1"), position: .after))),
        (#"{"type":"agent_thought","messageId":"t1","position":"after"}"#, #"{"fork":{}}"#,
         ACPSessionCursor(cursorId: "c", anchor: .init(entity: .agentThought("t1"), position: .after))),
        (#"{"type":"tool_call","toolCallId":"tc1","position":"after"}"#, #"{}"#,
         ACPSessionCursor(cursorId: "c", anchor: .init(entity: .toolCall("tc1"), position: .after), canFork: false)),
        (#"{"type":"compaction","compactionId":"k1","position":"after"}"#, #"{"fork":{}}"#,
         ACPSessionCursor(cursorId: "c", anchor: .init(entity: .compaction("k1"), position: .after))),
    ])
    func decodesCursorUpdate(anchor: String, capabilities: String, expected: ACPSessionCursor) throws {
        let decoded = try Self.update(
            #"{"sessionUpdate":"cursor_update","cursorId":"c","capabilities":\#(capabilities),"anchor":\#(anchor)}"#)
        #expect(decoded == .cursorUpdate(expected))
    }

    @Test(arguments: [
        #"{"sessionUpdate":"cursor_update","capabilities":{"fork":{}},"anchor":{"type":"user_message","messageId":"u","position":"before"}}"#,
        #"{"sessionUpdate":"cursor_update","cursorId":"c","anchor":{"type":"turn","turnId":"t","position":"before"}}"#,
        #"{"sessionUpdate":"cursor_update","cursorId":"c","anchor":{"type":"user_message","messageId":"u","position":"inside"}}"#,
        #"{"sessionUpdate":"cursor_update","cursorId":"c","anchor":{"type":"tool_call","messageId":"u","position":"after"}}"#,
        #"{"sessionUpdate":"cursor_update","cursorId":"c"}"#,
    ])
    func cursorItCannotPlaceIsIgnored(json: String) throws {
        #expect(try Self.update(json) == .unknown("cursor_update"))
    }

    @Test("a cursor update with null capabilities clears the cursor")
    func decodesClearedCursor() throws {
        #expect(try Self.update(#"{"sessionUpdate":"cursor_update","cursorId":"c","capabilities":null}"#)
            == .cursorCleared(cursorId: "c"))
    }

    @Test("a rewind asks with session/rewind and falls back to _session/rewind for an older adapter",
          arguments: [(-32601, ACPSessionRewindOutcome.refused(.busy)), (-32602, .refused(.beforeCompaction)), (nil, .rewound)]
              as [(Int?, ACPSessionRewindOutcome)])
    func rewindMethod(standardError: Int?, expected: ACPSessionRewindOutcome) async throws {
        let mock = ACPMockClient()
        mock.script(method: "session/rewind") { _ in
            if let standardError { throw ACPClientError.jsonrpc(.init(code: standardError, message: "no", data: nil)) }
            return Data("{}".utf8)
        }
        mock.script(method: "_session/rewind") { _ in Data(#"{"rewound":false,"reason":"busy"}"#.utf8) }
        let connection = ACPConnection(client: mock)
        #expect(try await connection.rewindSession(sessionId: "s", cursorId: "c") == expected)
        // An adapter without the standard method is not asked again.
        _ = try await connection.rewindSession(sessionId: "s", cursorId: "c")
        let standardAsks = mock.sent.filter { $0.method == "session/rewind" }.count
        #expect(standardAsks == (standardError == -32601 ? 1 : 2))
    }

    @Test(arguments: [
        (#"{"rewound":true}"#, ACPSessionRewindOutcome.rewound),
        (#"{"rewound":false,"reason":"busy"}"#, .refused(.busy)),
        (#"{"rewound":false,"reason":"backgroundWork"}"#, .refused(.backgroundWork)),
        (#"{"rewound":false,"reason":"beforeCompaction"}"#, .refused(.beforeCompaction)),
        (#"{"rewound":false,"reason":"providerRefused"}"#, .refused(.providerRefused)),
        (#"{"rewound":false,"reason":"persistFailed"}"#, .refused(.persistFailed)),
        (#"{"rewound":false,"reason":"later"}"#, .refused(.other("later"))),
        (#"{"rewound":false}"#, .refused(.other(""))),
    ])
    func decodesRewindOutcome(json: String, expected: ACPSessionRewindOutcome) throws {
        #expect(try JSONDecoder().decode(ACPSessionRewindOutcome.self, from: Data(json.utf8)) == expected)
    }

    // MARK: Which user message a cursor lies before

    private let u1 = UUID(), u2 = UUID(), u3 = UUID()

    private func cursor(_ id: String, _ position: ACPSessionCursor.Position, _ entity: ACPSessionCursor.Entity) -> ACPSessionCursor {
        .init(cursorId: id, anchor: .init(entity: entity, position: position))
    }

    @Test func replayedCursorLiesBeforeItsUserMessage() {
        let rows: [ACPSessionCursorRow] = [
            .user(id: u1, messageId: "m1"), .entity(.agentMessage("a1")),
            .user(id: u2, messageId: "m2"), .entity(.agentMessage("a2")),
        ]
        var cursors = ACPSessionCursors()
        cursors.record(cursor("before:m2", .before, .userMessage("m2")))
        #expect(cursors.cursor(beforeUserRow: u2, in: rows)?.cursorId == "before:m2")
        #expect(cursors.cursor(beforeUserRow: u1, in: rows) == nil)
    }

    @Test func liveCursorLiesBeforeThePromptSentAfterItsAnchor() {
        // A steer inside the next turn is not the prompt the cursor is for.
        let steer = UUID()
        let rows: [ACPSessionCursorRow] = [
            .user(id: u1, messageId: nil), .entity(.toolCall("tc1")), .other,
            .user(id: u2, messageId: nil), .entity(.agentMessage("a2")),
            .user(id: steer, messageId: nil), .entity(.agentMessage("a3")),
        ]
        var cursors = ACPSessionCursors()
        cursors.record(cursor("c2", .after, .toolCall("tc1")))
        #expect(cursors.cursor(beforeUserRow: u2, in: rows)?.cursorId == "c2")
        #expect(cursors.cursor(beforeUserRow: steer, in: rows) == nil)
        #expect(cursors.cursor(beforeUserRow: u1, in: rows) == nil)
    }

    @Test func cursorBoundOnArrivalStaysOnItsPromptWhenASteerPrecedesTheFirstOutput() {
        let steer = UUID()
        var rows: [ACPSessionCursorRow] = [
            .user(id: u1, messageId: nil), .entity(.agentMessage("a1")), .user(id: u2, messageId: nil),
        ]
        var cursors = ACPSessionCursors()
        let live = cursor("c2", .after, .agentMessage("a1"))
        cursors.record(live, userRow: cursors.userRow(anchoredBy: live, in: rows))
        rows += [.user(id: steer, messageId: nil), .entity(.agentMessage("a2"))]
        #expect(cursors.cursor(beforeUserRow: u2, in: rows)?.cursorId == "c2")
        #expect(cursors.cursor(beforeUserRow: steer, in: rows) == nil)
    }

    @Test func newerCursorWithTheSameAnchorReplacesTheOneOfATurnThatReportedNothing() {
        let rows: [ACPSessionCursorRow] = [
            .user(id: u1, messageId: nil), .entity(.agentMessage("a1")),
            .user(id: u2, messageId: nil), .other,
            .user(id: u3, messageId: nil), .entity(.agentMessage("a3")),
        ]
        var cursors = ACPSessionCursors()
        cursors.record(cursor("c2", .after, .agentMessage("a1")))
        cursors.record(cursor("c3", .after, .agentMessage("a1")))
        #expect(cursors.cursor(beforeUserRow: u3, in: rows)?.cursorId == "c3")
        #expect(cursors.cursor(beforeUserRow: u2, in: rows) == nil)
    }

    @Test func replayOfALiveCursorReplacesItByID() {
        var cursors = ACPSessionCursors()
        cursors.record(cursor("before:m2", .after, .agentMessage("a1")))
        cursors.record(cursor("before:m2", .before, .userMessage("m2")))
        #expect(cursors.entries.map(\.cursor.anchor.position) == [.before])
    }

    @Test func cursorBoundToARowIgnoresItsAnchor() {
        // A replay over stored rows that never learned the agent's ids.
        let rows: [ACPSessionCursorRow] = [
            .user(id: u1, messageId: nil), .other, .user(id: u2, messageId: nil),
        ]
        var cursors = ACPSessionCursors()
        cursors.record(cursor("before:m2", .before, .userMessage("m2")), userRow: u2)
        #expect(cursors.cursor(beforeUserRow: u2, in: rows)?.cursorId == "before:m2")
    }

    @Test func rewindRemovesTheCursorsAtAndAfterTheCut() {
        let rows: [ACPSessionCursorRow] = [
            .user(id: u1, messageId: "m1"), .entity(.agentMessage("a1")),
            .user(id: u2, messageId: "m2"), .entity(.agentMessage("a2")),
            .user(id: u3, messageId: "m3"),
        ]
        var cursors = ACPSessionCursors()
        cursors.record(cursor("before:m2", .before, .userMessage("m2")))
        cursors.record(cursor("before:m3", .before, .userMessage("m3")))
        cursors.record(cursor("elsewhere", .after, .toolCall("unknown")))
        cursors.removeCursors(atOrAfterRow: 4, in: rows)
        #expect(cursors.entries.map(\.cursor.cursorId) == ["before:m2", "elsewhere"])
    }

    @MainActor
    @Test func cursorAfterAMessageThatASteerSplitLiesBeforeTheNextPrompt() {
        let session = ACPSession(id: "s", agentId: "fixture", worktreeId: "w", title: "t")
        let continuation = "alas-steering:\(UUID().uuidString)"
        let steer = UUID(), next = UUID()
        let rows: [ACPMessage] = [
            .user(id: UUID(), text: "First", attachments: []),
            .agent(id: UUID(), messageId: "a1", StreamingText("Part one", metadata: AnyCodable([
                "_alas/steeringContinuationMessageId": AnyCodable(continuation),
            ]))),
            .user(id: steer, text: "Steer", attachments: []),
            .agent(id: UUID(), messageId: continuation, StreamingText("Part two")),
            .user(id: next, text: "Second", attachments: []),
        ]
        for row in rows { session.transcript.appendMessage(row) }

        session.apply(.cursorUpdate(.init(
            cursorId: "c", anchor: .init(entity: .agentMessage("a1"), position: .after))))

        #expect(session.cursor(beforeUserMessage: next)?.cursorId == "c")
        #expect(session.cursor(beforeUserMessage: steer) == nil)
    }
}
