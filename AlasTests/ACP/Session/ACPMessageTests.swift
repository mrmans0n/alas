import Foundation
import Testing
@testable import Alas

@MainActor
@Suite("ACPMessage")
struct ACPMessageTests {
    @Test("checkpoint references persist as internal user attachments")
    func checkpointReferenceRoundtrip() throws {
        let checkpointID = UUID()
        let attachment = ACPMessage.Attachment.checkpointReference(id: checkpointID)
        let message = ACPMessage.user(id: UUID(), text: "hello", attachments: [attachment])

        let payload = try ACPMessageCodec.encode(message)
        guard case .user(_, _, _, let attachments, _, _) = try ACPMessageCodec.decode(kind: "user", payload: payload) else {
            Issue.record("expected user message")
            return
        }

        #expect(attachments.first?.checkpointID == checkpointID)
        #expect(attachments.first?.isCheckpointReference == true)
    }

    @Test("a file change report reference round-trips through both decoders, whichever writer landed first",
          arguments: FileChangeReportRowCase.all)
    func fileChangeReportRowRoundTrips(row: FileChangeReportRowCase) throws {
        let reference = try FileChangeReportRowCase.reference(row.reportFields)
        let attachments = row.referenceFirst ? [reference] + row.companions : row.companions + [reference]
        let message = ACPMessage.user(id: UUID(), text: "hi", attachments: attachments)

        let payload = try ACPMessageCodec.encode(message)

        #expect(message.kind == "user")
        guard case .user(_, _, _, let codec, _, _) = try ACPMessageCodec.decode(kind: "user", payload: payload),
              case .user(_, _, let wire, _, _) = try ACPMessageWire.decode(kind: "user", payload: payload) else {
            Issue.record("expected user rows")
            return
        }
        #expect(Set(codec) == Set(attachments))
        #expect(Set(wire) == Set(attachments))
    }

    @Test("what an older build reads as attachments holds no report reference")
    func fileChangeReportStaysOutOfTheAttachmentsKey() throws {
        struct OlderBuildPayload: Decodable { let attachments: [ACPMessage.Attachment] }
        let image = FileChangeReportRowCase.image
        let reference = try FileChangeReportRowCase.reference(FileChangeReportRowCase.reported)
        func encoded(_ attachments: [ACPMessage.Attachment]) throws -> Data {
            try ACPMessageCodec.encode(.user(id: UUID(), text: "hi", attachments: attachments))
        }
        func keys(_ payload: Data) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        }

        let payload = try encoded([reference, image])

        #expect(try JSONDecoder().decode(OlderBuildPayload.self, from: payload).attachments.map(\.uri) == [image.uri])
        #expect(try keys(payload)["fileChangeReport"] != nil)
        #expect(try keys(encoded([image]))["fileChangeReport"] == nil)
    }

    @Test("a bad stored report keeps the user row, and only the sibling key can hold a reference", arguments: [
        (#""boom""#, nil),
        (#"{"requestId":"a/b"}"#, nil),
        (#"{"requestId":"ok","report":{"version":2}}"#, nil),
        // The report answers some other request.
        (#"{"requestId":"ok","report":{"version":1,"requestId":"other","status":"unavailable"}}"#, nil),
        (#"{"requestId":"ok"}"#, "ok"),
    ] as [(String, String?)])
    func badStoredReportKeepsTheUserRow(stored: String, requestId: String?) throws {
        // An older build has no agent filter, so a planted uri can sit in `attachments`.
        let attachments = #"[{"uri":"file:///a.swift","name":"a.swift"},{"uri":"alas-file-change-report://planted"}]"#
        let payload = Data(#"{"text":"hi","attachments":\#(attachments),"fileChangeReport":\#(stored)}"#.utf8)
        let expected: [ACPMessage.Attachment] = [.init(uri: "file:///a.swift", name: "a.swift")]
            + (requestId.map { [.fileChangeReportReference(requestId: $0)] } ?? [])

        guard case .user(_, _, let codecText, let codec, _, _) = try ACPMessageCodec.decode(kind: "user", payload: payload),
              case .user(_, let wireText, let wire, _, _) = try ACPMessageWire.decode(kind: "user", payload: payload) else {
            Issue.record("expected user rows")
            return
        }
        #expect(codecText == "hi")
        #expect(wireText == "hi")
        #expect(codec == expected)
        #expect(wire == expected)
    }

    @Test("a report reference is not user content to delivery evidence, recaps, suggestions or peers")
    func localReferencesStayInvisible() {
        let attachments: [ACPMessage.Attachment] = [.fileChangeReportReference(requestId: "alas-turn:a")]
        let userID = UUID()
        let wire: [ACPMessageWire] = [
            .user(messageId: nil, text: "ship it", attachments: attachments, delegatedSource: nil),
            .agent(messageId: nil, text: "shipping", phase: nil, metadata: nil),
        ]
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "w", title: "t")
        session.transcript.messages = [
            .user(id: userID, text: "ship it", attachments: attachments),
            .agent(id: UUID(), StreamingText("shipping")),
        ]
        let item = QueuedPrompt(blocks: [.text("ship it")], transcriptRecorded: true, dispatchCount: 1)

        #expect(ACPComposerDraft(segments: [.text("ship it")]).matchesPersistedUserPrompt(text: "ship it", attachments: attachments))
        #expect(QueuedPrompt.deliveredRecordedPromptIDs(in: [item], transcript: wire) == [item.id])
        #expect(SessionSummarySource.turns(in: wire).map(\.user) == ["ship it"])
        #expect(NextPromptContext.snapshot(session: session, completedUserID: userID)
            == [.init(user: "ship it", assistant: "shipping")])
        #expect(RemoteSessionGateway.toWire(session.transcript.messages[0], index: 0).text == "ship it")
    }

    @Test("an artifact row round-trips under its own kind and keeps its identity")
    func artifactRowRoundTripsUnderItsOwnKind() throws {
        let reference = ACPArtifactReference(
            id: UUID(), path: "report/index.html", version: 3, title: "Report", kind: .html,
            byteSize: 2048, publishedAt: Date(timeIntervalSince1970: 1_800_000_000), toolCallId: "call-1")
        let message = ACPMessage.artifact(reference)
        #expect(message.kind == "artifact")
        let payload = try ACPMessageCodec.encode(message)
        guard case .artifact(let back) = try ACPMessageCodec.decode(kind: "artifact", payload: payload) else {
            Issue.record("expected artifact row")
            return
        }
        #expect(back == reference)
        #expect(throws: Never.self) {
            try ACPMessageCodec.decode(kind: "artifact", payload: payload, identity: .artifact(reference.id))
        }
    }

    @Test("user message round-trips through JSON")
    func userRoundtrip() throws {
        let m = ACPMessage.user(id: UUID(), text: "hello", attachments: [.init(uri: "file:///a.swift", name: "a.swift")])
        let payload = try ACPMessageCodec.encode(m)
        let back = try ACPMessageCodec.decode(kind: m.kind, payload: payload)
        guard case .user(_, _, let text, let atts, _, _) = back else {
            Issue.record("expected user message")
            return
        }
        #expect(text == "hello")
        #expect(atts.count == 1)
        #expect(atts[0].uri == "file:///a.swift")
    }
    @Test("agent message round-trips")
    func agentRoundtrip() throws {
        let m = ACPMessage.agent(id: UUID(), messageId: "agent-1", StreamingText("world"))
        let payload = try ACPMessageCodec.encode(m)
        let back = try ACPMessageCodec.decode(kind: m.kind, payload: payload)
        guard case .agent(_, let messageId, let buf) = back else {
            Issue.record("expected agent message")
            return
        }
        #expect(messageId == "agent-1")
        #expect(back.stableId == "acp-agent:agent-1")
        #expect(buf.value == "world")
    }
    @Test("tool call round-trips")
    func toolRoundtrip() throws {
        let m = ACPMessage.toolCall(.init(
            toolCallId: "tc-1", title: "read_file", kind: "read",
            status: "completed", content: "8.2k bytes", preview: "8.2k",
            locations: ["file://x"]))
        let payload = try ACPMessageCodec.encode(m)
        let back = try ACPMessageCodec.decode(kind: m.kind, payload: payload)
        #expect(back == m)
    }

    struct DiffValidityCase: CustomTestStringConvertible, Sendable {
        let name: String
        let payload: ACPDiffPatchPayload
        let failure: ACPToolCallDiff.Failure?
        var testDescription: String { name }
    }

    nonisolated static let validPatch = """
        diff --git a/repo/a.txt b/repo/a.txt
        index 1234567..89abcde 100644
        --- a/repo/a.txt
        +++ b/repo/a.txt
        @@ -1 +1 @@
        -a
        +b

        """

    nonisolated static let diffValidityCases: [DiffValidityCase] = [
        .init(name: "valid", payload: .init(version: 1, format: "git_patch", text: validPatch), failure: nil),
        .init(name: "unnegotiated",
              payload: .init(version: 1, format: "git_patch", text: validPatch, negotiated: false),
              failure: .notNegotiated),
        .init(name: "version 2", payload: .init(version: 2, format: "git_patch", text: validPatch),
              failure: .unsupportedVersion),
        .init(name: "unified format", payload: .init(version: 1, format: "unified", text: validPatch),
              failure: .unsupportedFormat),
        .init(name: "no text", payload: .init(version: 1, format: "git_patch", text: nil), failure: .missingText),
        .init(name: "other path",
              payload: .init(version: 1, format: "git_patch",
                             text: validPatch.replacingOccurrences(of: "repo/a.txt", with: "repo/b.txt")),
              failure: .pathMismatch),
    ]

    @Test("a tool-call diff keeps only a negotiated, supported patch that parses for its path",
          arguments: diffValidityCases)
    func toolCallDiffValidity(_ row: DiffValidityCase) {
        let diff = ACPToolCallDiff.make(path: "/repo/a.txt", payload: row.payload, source: .toolCall)
        #expect(diff.path == "/repo/a.txt")
        #expect(diff.source == .toolCall)
        #expect(diff.failure == row.failure)
        #expect(diff.isValid == (row.failure == nil))
        if row.failure == nil {
            #expect(diff.patch == row.payload.text)
            #expect(diff.added == 1 && diff.removed == 1)
            #expect(diff.change == .modified)
            #expect(diff.parsed()?.diff.hunks.count == 1)
        } else {
            #expect(diff.patch == nil)
            #expect(diff.added == 0 && diff.removed == 0)
            #expect(diff.change == nil)
            #expect(diff.parsed() == nil)
        }
    }

    @Test("tool-call diffs persist through the codec and survive truncation, and stay off the wire when empty")
    func toolCallDiffsRoundTrip() throws {
        let diffs = [
            ACPToolCallDiff.make(
                path: "/repo/a.txt", payload: .init(version: 1, format: "git_patch", text: Self.validPatch),
                source: .toolCall),
            ACPToolCallDiff.make(
                path: "/repo/b.txt", payload: .init(version: 2, format: "git_patch", text: Self.validPatch),
                source: .permissionRequest),
        ]
        var call = ACPMessage.ToolCall(
            toolCallId: "tc-diffs", title: "Edit", kind: "edit", status: "completed",
            content: String(repeating: "x", count: ACPMessage.ToolCall.truncatedTailBytes + 8), diffs: diffs)
        let message = ACPMessage.toolCall(call)
        let back = try ACPMessageCodec.decode(kind: message.kind, payload: try ACPMessageCodec.encode(message))
        #expect(back == message)

        call.truncateForOffWindow()
        #expect(call.diffs == diffs)

        let plain = ACPMessage.ToolCall(toolCallId: "tc-plain", title: "Run", status: "completed")
        let encoded = try #require(String(data: try JSONEncoder().encode(plain), encoding: .utf8))
        #expect(!encoded.contains("\"diffs\""))

        let legacy = #"{"toolCallId":"tc-old","title":"Edit","status":"completed","content":"x"}"#
        let decoded = try JSONDecoder().decode(ACPMessage.ToolCall.self, from: Data(legacy.utf8))
        #expect(decoded.diffs.isEmpty)

        // A newer peer's unknown failure keeps the file as an invalid diff
        // and the rest of the array; an unknown source reads as a proposal.
        let valid = try #require(String(data: try JSONEncoder().encode(diffs[0]), encoding: .utf8))
        let future = #"{"path":"/repo/c.txt","source":"toolCall","failure":"future","added":0,"removed":0}"#
        let futureSource = #"{"path":"/repo/d.txt","source":"future","added":0,"removed":0}"#
        let mixed = #"{"toolCallId":"tc-new","title":"Edit","status":"completed","content":"x","diffs":["#
            + future + "," + futureSource + "," + valid + "]}"
        let lenient = try JSONDecoder().decode(ACPMessage.ToolCall.self, from: Data(mixed.utf8))
        #expect(lenient.diffs == [
            ACPToolCallDiff(path: "/repo/c.txt", source: .toolCall, patch: nil, failure: .malformedHunk,
                            change: nil, added: 0, removed: 0),
            ACPToolCallDiff(path: "/repo/d.txt", source: .permissionRequest, patch: nil, failure: .malformedHunk,
                            change: nil, added: 0, removed: 0),
            diffs[0],
        ])
    }

    @Test("tool call content revision advances only when displayed content changes")
    func toolCallContentRevisionTracksDisplayedContentChanges() {
        var toolCall = ACPMessage.ToolCall(
            toolCallId: "tc-revision",
            title: "run",
            kind: "execute",
            status: "in_progress",
            content: "first")

        #expect(toolCall.contentRevision == 0)
        toolCall.replaceContent("first")
        #expect(toolCall.contentRevision == 0)
        toolCall.replaceContent("second")
        #expect(toolCall.content == "second")
        #expect(toolCall.contentRevision == 1)
    }

    @Test("tool call truncation advances content revision when displayed content is shortened")
    func toolCallTruncationAdvancesContentRevisionWhenContentChanges() {
        var toolCall = ACPMessage.ToolCall(
            toolCallId: "tc-truncated-revision",
            title: "run",
            kind: "execute",
            status: "completed",
            content: String(repeating: "x", count: ACPMessage.ToolCall.truncatedTailBytes + 8))

        toolCall.truncateForOffWindow()

        #expect(toolCall.content.count == ACPMessage.ToolCall.truncatedTailBytes)
        #expect(toolCall.contentRevision == 1)
    }

    @Test("tool call enriched fields round-trip")
    func toolCallEnrichedRoundtrip() throws {
        let metadata = AnyCodable([
            "is_mcp_tool_call": AnyCodable(true),
            "tool": AnyCodable("read_file")
        ])
        let assets: [ACPMessage.ToolCallAsset] = [
            .image(
                data: "aGVsbG8=",
                uri: "file:///tmp/screenshot.png",
                mimeType: "image/png",
                name: "screenshot.png"
            ),
            .resource(uri: "file:///tmp/result.txt", name: nil, mimeType: "text/plain"),
            .resource(uri: "file:///tmp/result-named.txt", name: "result.txt", mimeType: "text/plain")
        ]
        let m = ACPMessage.toolCall(.init(
            toolCallId: "tc-2",
            title: "read_file",
            kind: "read",
            status: "completed",
            content: "response text",
            preview: "response text",
            rawInput: #"{\"command\":\"read_file\"}"#,
            rawOutput: #"{\"status\":\"ok\"}"#,
            metadata: metadata,
            assets: assets,
            locations: ["file://x"],
            terminalIds: ["term-1"]))
        let payload = try ACPMessageCodec.encode(m)
        let back = try ACPMessageCodec.decode(kind: m.kind, payload: payload)
        #expect(back == m)
    }

    @Test("context compaction facts persist with a tool call")
    func contextCompactionRoundtrip() throws {
        let message = ACPMessage.toolCall(.init(
            toolCallId: "context-compaction:compact-1",
            title: "Compacting context",
            kind: "context_compaction",
            status: "completed",
            metadata: AnyCodable([
                "contextCompaction": [
                    "version": 1,
                    "trigger": "automatic",
                    "preTokens": 128_000,
                    "postTokens": 16_000,
                    "durationMs": 950
                ]
            ])))

        let payload = try ACPMessageCodec.encode(message)
        guard case .toolCall(let restored) = try ACPMessageCodec.decode(kind: message.kind, payload: payload),
              let compaction = ACPContextCompaction(toolCall: restored) else {
            Issue.record("expected persisted context compaction")
            return
        }
        #expect(compaction.tokensBefore == 128_000)
        #expect(compaction.tokensAfter == 16_000)
        #expect(compaction.durationMs == 950)
    }

    @Test("legacy contentSummary decode keeps backward-compatible preview")
    func toolCallLegacyContentSummary() throws {
        let payload = """
        {
          "toolCallId": "tc-legacy-summary",
          "title": "read_file",
          "kind": "read",
          "status": "completed",
          "content": "raw output",
          "contentSummary": "legacy summary",
          "locations": ["/x"]
        }
        """.data(using: .utf8)!
        let back = try ACPMessageCodec.decode(kind: "tool_call", payload: payload)
        guard case .toolCall(let tc) = back else {
            Issue.record("expected toolCall")
            return
        }
        #expect(tc.preview == "legacy summary")
        #expect(tc.rawOutput == nil)
        #expect(tc.metadata == nil)
        #expect(tc.assets == [])
    }

    @Test("tool call equality differs on terminalIds")
    func toolCallTerminalIdAffectsEquality() throws {
        let a = ACPMessage.ToolCall(
            toolCallId: "tc-1", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            terminalIds: ["term-a"])
        let b = ACPMessage.ToolCall(
            toolCallId: "tc-1", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            terminalIds: ["term-b"])
        #expect(a != b)
    }

    @Test("tool call equality and hash align for same metadata")
    func toolCallMetadataEqualityAndHash() throws {
        let metadata = AnyCodable(["is_mcp_tool_call": AnyCodable(true)])
        let a = ACPMessage.ToolCall(
            toolCallId: "tc-2", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            rawOutput: #"{\"ok\":true}"#,
            metadata: metadata)
        let b = ACPMessage.ToolCall(
            toolCallId: "tc-2", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            rawOutput: #"{\"ok\":true}"#,
            metadata: metadata)
        #expect(a == b)

        var ha = Hasher()
        a.hash(into: &ha)
        var hb = Hasher()
        b.hash(into: &hb)
        #expect(ha.finalize() == hb.finalize())
    }

    @Test("tool call metadata order does not affect equality or hash")
    func toolCallMetadataDictionaryOrderIsDeterministic() throws {
        var first: [String: AnyCodable] = [:]
        first["first"] = AnyCodable("value")
        first["second"] = AnyCodable(99)

        var second: [String: AnyCodable] = [:]
        second["second"] = AnyCodable(99)
        second["first"] = AnyCodable("value")

        #expect(AnyCodable(first) == AnyCodable(second))

        let a = ACPMessage.ToolCall(
            toolCallId: "tc-order", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            metadata: AnyCodable(first))
        let b = ACPMessage.ToolCall(
            toolCallId: "tc-order", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            metadata: AnyCodable(second))
        #expect(a == b)

        var ha = Hasher()
        a.hash(into: &ha)
        var hb = Hasher()
        b.hash(into: &hb)
        #expect(ha.finalize() == hb.finalize())
    }

    @Test("AnyCodable supports raw Swift dictionary literals")
    func anyCodableSupportsRawSwiftDictionaries() throws {
        let prewrapped: [String: AnyCodable] = [
            "tool": AnyCodable("read"),
            "is_mcp_tool_call": AnyCodable(true),
            "args": AnyCodable([AnyCodable(1), AnyCodable("two"), AnyCodable(["nested": AnyCodable(false)])])
        ]
        let a = AnyCodable(prewrapped)
        let b = AnyCodable(["is_mcp_tool_call": true, "args": [1, "two", ["nested": false]], "tool": "read"])
        #expect(a == b)

        var ha = Hasher()
        a.hash(into: &ha)
        var hb = Hasher()
        b.hash(into: &hb)
        #expect(ha.finalize() == hb.finalize())

        let payload = try JSONEncoder().encode(a)
        let decoded = try JSONDecoder().decode(AnyCodable.self, from: payload)
        #expect(decoded == a)
        #expect(decoded == b)

        let arrayPayload = try JSONEncoder().encode(AnyCodable([1, "two", ["nested": false]]))
        let decodedArray = try JSONDecoder().decode(AnyCodable.self, from: arrayPayload)
        #expect(decodedArray == AnyCodable([1, "two", ["nested": false]]))

        var hc = Hasher()
        a.hash(into: &hc)
        var hd = Hasher()
        decoded.hash(into: &hd)
        #expect(hc.finalize() == hd.finalize())
    }

    @Test("AnyCodable keeps distinct dictionaries from comparing equal")
    func anyCodableDistinctDictionariesAreDistinct() throws {
        let a = AnyCodable(["a": 1, "b": 2])
        let b = AnyCodable(["a": 1, "b": 3])
        #expect(a != b)
    }

    @Test("AnyCodable preserves numeric NSNumbers")
    func anyCodablePreservesNumericNSNumbers() throws {
        let value = AnyCodable([
            "exit_code": NSNumber(value: 1),
            "ok": NSNumber(value: true)
        ])

        let payload = try JSONEncoder().encode(value)
        let json = try #require(String(data: payload, encoding: .utf8))
        #expect(json.contains(#""exit_code":1"#))
        #expect(json.contains(#""ok":true"#))
    }

    @Test("tool call equality differs on rawOutput")
    func toolCallRawOutputAffectsEquality() throws {
        let a = ACPMessage.ToolCall(
            toolCallId: "tc-3", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            rawOutput: #"{\"ok\":true}"#)
        let b = ACPMessage.ToolCall(
            toolCallId: "tc-3", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            rawOutput: #"{\"ok\":false}"#)
        #expect(a != b)
    }

    @Test("tool call equality differs on assets")
    func toolCallAssetsAffectEquality() throws {
        let a = ACPMessage.ToolCall(
            toolCallId: "tc-4", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            assets: [.image(data: "aGVsbG8=", uri: "file:///a.png", mimeType: "image/png", name: "a.png")])
        let b = ACPMessage.ToolCall(
            toolCallId: "tc-4", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output",
            assets: [.resource(uri: "file:///a.txt", name: "a.txt")])
        #expect(a != b)
    }

    @Test("tool call truncation flag is excluded from equality and hashing")
    func toolCallTruncatedFlagExcludedFromEqualityAndHash() throws {
        let a = ACPMessage.ToolCall(
            toolCallId: "tc-5", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output")
        var b = ACPMessage.ToolCall(
            toolCallId: "tc-5", title: "read", kind: "read",
            status: "completed", content: "output", preview: "output")
        b.isContentTruncated = true

        #expect(a == b)

        var ha = Hasher()
        a.hash(into: &ha)
        var hb = Hasher()
        b.hash(into: &hb)
        #expect(ha.finalize() == hb.finalize())
    }

    @Test("file edit round-trips")
    func editRoundtrip() throws {
        let m = ACPMessage.fileEdit(id: UUID(), .init(
            path: "x.swift", added: 4, removed: 1,
            oldText: "abc\ndef\n", newText: "abc\nGHI\ndef\n"
        ))
        let payload = try ACPMessageCodec.encode(m)
        let back = try ACPMessageCodec.decode(kind: m.kind, payload: payload)
        guard case .fileEdit(_, let edit) = back else {
            Issue.record("expected file edit")
            return
        }
        #expect(edit.path == "x.swift")
        #expect(edit.added == 4)
        #expect(edit.removed == 1)
        #expect(edit.oldText == "abc\ndef\n")
        #expect(edit.newText == "abc\nGHI\ndef\n")
    }

    @Test("file edit decodes with nil oldText for backward compat")
    func editRoundtripBackwardCompat() throws {
        let payload = try JSONEncoder().encode(OldFormat(path: "y.swift", added: 1, removed: 0))
        let back = try ACPMessageCodec.decode(kind: "file_edit", payload: payload)
        guard case .fileEdit(_, let edit) = back else {
            Issue.record("expected file edit")
            return
        }
        #expect(edit.path == "y.swift")
        #expect(edit.oldText == nil)
        #expect(edit.newText == "")
    }

    private struct OldFormat: Codable {
        let path: String
        let added: Int
        let removed: Int
    }

    @Test("user pasted spans round-trip through the codec and wire decoder; old payloads load without them")
    func userPastedSpansPersist() throws {
        let spans = [ACPPastedTextSpan(ordinal: 1, utf16Offset: 4, utf16Length: 3)]
        let message = ACPMessage.user(id: UUID(), messageId: nil, text: "see LOG", attachments: [], pastedSpans: spans)
        let payload = try ACPMessageCodec.encode(message)

        guard case .user(_, _, _, _, _, let decoded) = try ACPMessageCodec.decode(kind: "user", payload: payload),
              case .user(_, _, _, _, let wireSpans) = try ACPMessageWire.decode(kind: "user", payload: payload)
        else {
            Issue.record("expected user message")
            return
        }
        #expect(decoded == spans)
        #expect(wireSpans == spans)

        let legacy = Data(#"{"text":"old","attachments":[]}"#.utf8)
        guard case .user(_, _, _, _, _, let legacySpans) = try ACPMessageCodec.decode(kind: "user", payload: legacy) else {
            Issue.record("expected user message")
            return
        }
        #expect(legacySpans.isEmpty)
    }

    @Test("symbol snapshots round-trip, legacy rows decode without one, and equality ignores them")
    func symbolSnapshotPersistence() throws {
        let snapshot = ACPSymbolSnapshot(lineRange: 3...9, contentHash: "abc", excerpt: "func a() {}", truncated: false, found: true)
        let attachment = ACPMessage.Attachment(uri: "alas-symbol://symbol?x", name: "A.a()", symbol: snapshot)
        let message = ACPMessage.user(id: UUID(), text: "hi", attachments: [attachment])
        let back = try ACPMessageCodec.decode(kind: message.kind, payload: ACPMessageCodec.encode(message))
        guard case .user(_, _, _, let attachments, _, _) = back else {
            Issue.record("expected user message")
            return
        }
        #expect(attachments.first?.symbol == snapshot)

        let legacy = try JSONDecoder().decode(ACPMessage.Attachment.self, from: Data(#"{"uri":"file:///a","name":"a"}"#.utf8))
        #expect(legacy.symbol == nil)

        let echoed = ACPMessage.Attachment(uri: attachment.uri, name: attachment.name)
        #expect(echoed == attachment)
        #expect(echoed.hashValue == attachment.hashValue)
    }

    @Test("visual aid round-trips with its answer state", arguments: [
        ACPVisualAid.Answer?.none,
        .answered(selectedOptionIds: ["b"], note: "Keep it", at: Date(timeIntervalSince1970: 1_700_000_000)),
        .dismissed(at: Date(timeIntervalSince1970: 1_700_000_000)),
    ])
    func visualAidRoundtrip(answer: ACPVisualAid.Answer?) throws {
        let visual = ACPVisualAid(
            id: UUID(), title: "Layouts", html: "<h2>Pick</h2>",
            question: .init(prompt: "Which?", options: [.init(id: "a", label: "One"), .init(id: "b", label: "Two")], allowMultiple: false),
            answer: answer, createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let message = ACPMessage.visualAid(visual)
        let payload = try ACPMessageCodec.encode(message)
        #expect(message.kind == "visual_aid")
        #expect(try ACPMessageCodec.decode(kind: message.kind, payload: payload) == message)
        #expect(try ACPMessageWire.decode(kind: message.kind, payload: payload) == .visualAid(visual))
    }

    @Test("plan rows persist under the plan kind and decode back", arguments: PlanRowCase.all)
    func planRowsRoundTrip(row: PlanRowCase) throws {
        let payload = try ACPMessageCodec.encode(row.message)
        #expect(row.message.kind == "plan")
        #expect(String(decoding: payload, as: UTF8.self) == row.payload)
        let decoded = try ACPMessageCodec.decode(kind: "plan", payload: payload)
        #expect(decoded.withPlanRowID(row.id) == row.message)
    }

    @Test("plan payloads without a document kind and id stay checklists", arguments: [
        (#"{"items":[{"content":"a","status":"pending"}]}"#, [ACPMessage.PlanItem(content: "a", status: "pending")]),
        (#"{"items":[],"kind":"markdown"}"#, []),
        (#"{"items":[],"planId":"p"}"#, []),
    ])
    func legacyPlanPayloadIsChecklist(payload: String, items: [ACPMessage.PlanItem]) throws {
        let decoded = try ACPMessageCodec.decode(kind: "plan", payload: Data(payload.utf8))
        guard case .plan(_, let decodedItems) = decoded else {
            Issue.record("expected a checklist, got \(decoded)")
            return
        }
        #expect(decodedItems == items)
    }
}

extension ACPMessageTests {
    @Test("a plan document row shows its Markdown and its file, and nothing once hidden", arguments: [
        (ACPPlanDocument.markdownFixture, ACPPlanDocument.Display(markdown: "# Plan", showsFile: false, filePath: nil), nil),
        (.fileFixture, .init(markdown: nil, showsFile: true, filePath: "/p.md"), "/p.md"),
        (ACPPlanDocument(planId: "plan-mode:t", kind: .markdown, markdown: "# A", file: .init(path: "/a.md", sha256: "s")),
         .init(markdown: "# A", showsFile: true, filePath: "/a.md"), "/a.md"),
        // A peer's file plan arrives without its host path.
        (ACPPlanDocument(planId: "p", kind: .file, markdown: nil, file: nil),
         .init(markdown: nil, showsFile: true, filePath: nil), nil),
        // Shown, but never opened: the plan file reader would refuse it.
        (ACPPlanDocument(planId: "p", kind: .file, markdown: nil, file: .init(path: "/a/../etc/b.md", sha256: nil)),
         .init(markdown: nil, showsFile: true, filePath: "/a/../etc/b.md"), nil),
        (.hiddenFixture, nil, nil),
        (.markdown("p", ""), nil, nil),
    ] as [(ACPPlanDocument, ACPPlanDocument.Display?, String?)])
    func display(document: ACPPlanDocument, expected: ACPPlanDocument.Display?, openable: String?) {
        #expect(document.display == expected)
        #expect(document.display?.openableFilePath == openable)
        #expect(ACPTranscriptVisibleRow.isHidden(.planDocument(id: UUID(), document)) == (expected == nil))
    }

    @Test("a plan document collapses to one line while its own review is parked", arguments: [
        ("item_1", ACPPlanDocument.Display(markdown: nil, showsFile: false, filePath: nil, isUnderReview: true)),
        ("item_2", ACPPlanDocument.Display(markdown: "# Plan", showsFile: false, filePath: nil)),
        (nil, ACPPlanDocument.Display(markdown: "# Plan", showsFile: false, filePath: nil)),
    ] as [(String?, ACPPlanDocument.Display)])
    func displayUnderReview(reviewedPlanId: String?, expected: ACPPlanDocument.Display) {
        #expect(ACPPlanDocument.markdownFixture.display(underReview: reviewedPlanId) == expected)
        // A removed plan stays hidden even while a review names it.
        #expect(ACPPlanDocument.hiddenFixture.display(underReview: reviewedPlanId) == nil)
    }
}

extension ACPMessageTests {
    @Test func failureIncidentRoundTrips() throws {
        let incident = try ACPFailureIncident.fixture(
            details: "Details", reason: "server_error", actions: ["retry", "future"], endedTurn: true)
        let message = ACPMessage.failureIncident(id: UUID(), incident)
        #expect(message.kind == "system")

        let decoded = try ACPMessageCodec.decode(kind: message.kind, payload: ACPMessageCodec.encode(message))
        guard case .failureIncident(_, let decodedIncident) = decoded else {
            Issue.record("expected a failure incident, got \(decoded)")
            return
        }
        #expect(decodedIncident == incident)
        #expect(decodedIncident.record.reason == "server_error")
        #expect(decodedIncident.record.actions == ["retry", "future"])
    }

    @Test func failureIncidentReadsAsTitleOnOlderBuilds() throws {
        struct OlderBuildPayload: Decodable { let text: String }
        let payload = try ACPMessageCodec.encode(.failureIncident(id: UUID(), .fixture(title: "Stored title", details: "Details")))
        #expect(try JSONDecoder().decode(OlderBuildPayload.self, from: payload).text == "Stored title")
    }

    @Test(arguments: [
        #"{"endedTurn":false,"record":{"version":2,"id":"f1","revision":1,"title":"Future"}}"#,
        #""not an object""#,
    ])
    func systemRowWithBadIncidentFallsBackToText(storedIncident: String) throws {
        let payload = Data(#"{"text":"Stored title","failureIncident":\#(storedIncident)}"#.utf8)
        guard case .systemNotice(_, let text) = try ACPMessageCodec.decode(kind: "system", payload: payload) else {
            Issue.record("expected a system notice")
            return
        }
        #expect(text == "Stored title")
    }

    @Test func storedIncidentWithoutEndedTurnStaysAnIncident() throws {
        let stored = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ACPSessionFailureRecord.fixture()))
        let payload = try JSONSerialization.data(withJSONObject: ["text": "Failed", "failureIncident": ["record": stored]])
        guard case .failureIncident(_, let incident) = try ACPMessageCodec.decode(kind: "system", payload: payload) else {
            Issue.record("expected a failure incident")
            return
        }
        #expect(!incident.endedTurn)
    }

    @Test func systemNoticeRowsStayNotices() throws {
        let payload = Data(#"{"text":"x"}"#.utf8)
        guard case .systemNotice(_, let text) = try ACPMessageCodec.decode(kind: "system", payload: payload) else {
            Issue.record("expected a system notice")
            return
        }
        #expect(text == "x")
        #expect(try ACPMessageCodec.encode(.systemNotice(id: UUID(), text: "x")) == payload)
    }

    @Test func outcomeCardKeepsItsIdentityThroughTheStoreAndReadsAsTextOnOlderBuilds() throws {
        let card = ACPOutcomeCard(
            card: ACPPromptCard(origin: .merged, title: "GitHub #7 · Fix login",
                                facts: [.init(kind: .branch, text: "fix-login → main")],
                                action: .url(URL(string: "https://github.com/acme/app/pull/7")!)),
            text: "GitHub #7 \"Fix login\" was merged.")
        let message = ACPMessage.outcomeCard(card)
        let payload = try ACPMessageCodec.encode(message)

        #expect(try ACPMessageCodec.decode(kind: message.kind, payload: payload) == message)
        #expect(try ACPMessageWire.decode(kind: message.kind, payload: payload).toMessage() == message)
        struct OlderBuildPayload: Decodable { let text: String }
        #expect(try JSONDecoder().decode(OlderBuildPayload.self, from: payload).text == card.text)
    }
}

extension ACPSessionFailureRecord {
    static func fixture(
        id: String = "f1", revision: Int = 1, title: String = "Failed", severity: String = "error",
        details: String? = nil, reason: String? = nil, actions: [String] = [], kind: String? = nil
    ) throws -> ACPSessionFailureRecord {
        var json: [String: Any] = [
            "version": 1, "id": id, "revision": revision, "category": "service", "severity": severity,
            "title": title, "actions": actions,
        ]
        json["details"] = details
        json["reason"] = reason
        json["kind"] = kind
        return try JSONDecoder().decode(ACPSessionFailureRecord.self, from: JSONSerialization.data(withJSONObject: json))
    }
}

extension ACPFailureIncident {
    static func fixture(
        id: String = "f1", revision: Int = 1, title: String = "Failed", severity: String = "error",
        details: String? = nil, reason: String? = nil, actions: [String] = [], endedTurn: Bool = false
    ) throws -> ACPFailureIncident {
        try ACPFailureIncident(
            record: .fixture(id: id, revision: revision, title: title, severity: severity,
                             details: details, reason: reason, actions: actions),
            endedTurn: endedTurn)
    }
}

extension ACPPlanDocument {
    static let markdownFixture = ACPPlanDocument(planId: "item_1", kind: .markdown, markdown: "# Plan", file: nil, hidden: false)
    static let fileFixture = ACPPlanDocument(
        planId: "p", kind: .file, markdown: nil, file: .init(path: "/p.md", sha256: "abc"), hidden: false)
    static let hiddenFixture = ACPPlanDocument(planId: "item_1", kind: .markdown, markdown: "# Old", file: nil, hidden: true)

    static func markdown(_ planId: String, _ text: String, hidden: Bool = false) -> ACPPlanDocument {
        ACPPlanDocument(planId: planId, kind: .markdown, markdown: text, file: nil, hidden: hidden)
    }
}

extension ACPSessionUpdate {
    /// A standard Markdown `plan_update`.
    static func markdownPlan(_ planId: String, _ text: String) -> ACPSessionUpdate {
        .planUpdate(.init(planId: planId, content: .markdown(text)))
    }
}

extension [ACPMessage] {
    var planDocuments: [ACPPlanDocument] {
        compactMap { if case .planDocument(_, let document) = $0 { document } else { nil } }
    }
}

struct PlanRowCase: Sendable, CustomTestStringConvertible {
    let name: String
    let message: ACPMessage
    let payload: String
    var testDescription: String { name }

    var id: UUID {
        switch message {
        case .plan(let id, _), .planDocument(let id, _): id
        default: UUID()
        }
    }

    static let all: [PlanRowCase] = [
        .init(name: "checklist", message: .plan(id: UUID(), [.init(content: "a", status: "pending")]),
              payload: #"{"items":[{"content":"a","status":"pending"}]}"#),
        .init(name: "markdown", message: .planDocument(id: UUID(), .markdownFixture),
              payload: ##"{"items":[],"kind":"markdown","markdown":"# Plan","planId":"item_1"}"##),
        .init(name: "file", message: .planDocument(id: UUID(), .fileFixture),
              payload: #"{"file":{"path":"\/p.md","sha256":"abc"},"items":[],"kind":"file","planId":"p"}"#),
        .init(name: "hidden", message: .planDocument(id: UUID(), .hiddenFixture),
              payload: ##"{"hidden":true,"items":[],"kind":"markdown","markdown":"# Old","planId":"item_1"}"##),
    ]
}

private extension ACPMessage {
    func withPlanRowID(_ id: UUID) -> ACPMessage {
        switch self {
        case .plan(_, let items): .plan(id: id, items)
        case .planDocument(_, let document): .planDocument(id: id, document)
        default: self
        }
    }
}

struct FileChangeReportRowCase: Sendable, CustomTestStringConvertible {
    let name: String
    let reportFields: String?
    let companions: [ACPMessage.Attachment]
    let referenceFirst: Bool
    var testDescription: String { name }

    static let checkpoint = ACPMessage.Attachment.checkpointReference(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
    static let image = ACPMessage.Attachment(uri: "file:///a.png", name: "a.png", mimeType: "image/png")
    static let reported = #","status":"reported","paths":["/a","/b"],"uncertainty":"may be incomplete""#
    static let unavailable = #","status":"unavailable","reason":"no_snapshot""#

    static let all: [FileChangeReportRowCase] = [
        .init(name: "requested only", reportFields: nil, companions: [], referenceFirst: false),
        .init(name: "reported, after an image", reportFields: reported, companions: [image], referenceFirst: false),
        .init(name: "unavailable", reportFields: unavailable, companions: [], referenceFirst: false),
        .init(name: "requested, after a checkpoint", reportFields: nil, companions: [checkpoint], referenceFirst: false),
        .init(name: "reported, before an image and a checkpoint", reportFields: reported, companions: [image, checkpoint], referenceFirst: true),
    ]

    static func reference(_ reportFields: String?) throws -> ACPMessage.Attachment {
        let requestId = "alas-turn:a"
        let report = try reportFields.map {
            try JSONDecoder().decode(
                ACPAgentFileChangeReport.self,
                from: Data(#"{"version":1,"requestId":"\#(requestId)"\#($0)}"#.utf8))
        }
        return .fileChangeReportReference(requestId: requestId, report: report)
    }
}
