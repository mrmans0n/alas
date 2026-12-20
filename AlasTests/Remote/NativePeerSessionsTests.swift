import Combine
import Foundation
import Testing
@testable import Alas

@MainActor
struct NativePeerSessionsTests {
    @Test(arguments: [RemoteMention.file, RemoteMention.session, RemoteMention.symbol])
    func richMentionRoundTripsOnlyForItsPeer(kind: String) {
        let mention = RemoteMention(kind: kind, value: "src/Café.swift#run", name: "Café.run")
        let uri = NativePeerComposerState.mentionURI(mention, peerId: "host-a")
        #expect(NativePeerComposerState.mention(from: uri, peerId: "host-a") == mention)
        #expect(NativePeerComposerState.mention(from: uri, peerId: "host-b") == nil)
        #expect(NativePeerComposerState.mention(from: "file:///tmp/local.swift", peerId: "host-a") == nil)
    }

    /// The composer's error line: a generic rejection gives way to the
    /// agent issue a later sessionConfig brings; other errors keep priority.
    @Test(arguments: [
        (NativePeerSessions.genericPromptRejectedMessage, nil, "Codex needs sign-in.",
         "Prompt was not delivered: Codex needs sign-in. Your draft was kept."),
        (NativePeerSessions.genericPromptRejectedMessage, nil, nil, NativePeerSessions.genericPromptRejectedMessage),
        ("Peer is offline.", nil, "Codex needs sign-in.", "Peer is offline."),
        (nil, "Dictation failed.", "Codex needs sign-in.", "Dictation failed."),
        (nil, nil, "Codex needs sign-in.", "Codex needs sign-in."),
        (nil, nil, nil, nil),
    ] as [(String?, String?, String?, String?)])
    func composerMessagePrefersAReason(deliveryError: String?, notice: String?, issue: String?, shown: String?) {
        #expect(NativePeerSessions.composerMessage(
            deliveryError: deliveryError, notice: notice,
            agentIssue: issue.map { RemoteAgentIssue(kind: "needsAuth", message: $0) }) == shown)
    }

    private final class FakeLinks: FederatedPeerLinks {
        var sessionCarryingPeers: [FederatedPeerInfo] = []
        var onFederationEvent: (@MainActor (FederatedPeerLinkEvent) -> Void)?
        var sent: [(String, RemoteClientMessage)] = []

        func sendToPeer(_ message: RemoteClientMessage, serverId: String) {
            sent.append((serverId, message))
        }
        func peerSupports(_ capability: String, serverId: String) -> Bool { true }
        func online(_ id: String, name: String) {
            sessionCarryingPeers.append(.init(serverId: id, name: name))
            onFederationEvent?(.availabilityChanged(serverId: id))
        }
        func offline(_ id: String) {
            sessionCarryingPeers.removeAll { $0.serverId == id }
            onFederationEvent?(.availabilityChanged(serverId: id))
        }
        func receive(_ message: RemoteServerMessage, from id: String) {
            onFederationEvent?(.message(serverId: id, message))
        }
        func sent(to id: String) -> [RemoteClientMessage] {
            sent.filter { $0.0 == id }.map { $0.1 }
        }
    }

    private func row(_ id: String, status: String = "idle") -> RemoteSessionSummary {
        .init(id: id, title: id, agentId: "claude", status: status, canDrive: true)
    }

    private func row(_ id: String, changedFiles: Int) -> RemoteSessionSummary {
        .init(id: id, title: id, agentId: "claude", status: "idle", canDrive: true,
              worktree: .init(projectName: "alas", worktreeName: "wt", branch: "feat", path: "/peer/wt",
                              metricsAvailable: true, comparisonRef: "origin/main", commitCount: 1,
                              changedFileCount: changedFiles, addedLines: changedFiles, deletedLines: 0,
                              conflictCount: 0))
    }

    private func listChangesCount(_ links: FakeLinks, _ id: String) -> Int {
        links.sent(to: "B").filter { $0 == .listChanges(sessionId: id) }.count
    }

    private func elicitationField(
        _ key: String,
        type: String,
        required: Bool = true,
        minLength: Int? = nil,
        maxLength: Int? = nil,
        minimum: Double? = nil,
        maximum: Double? = nil,
        minItems: Int? = nil,
        maxItems: Int? = nil,
        format: String? = nil,
        pattern: String? = nil,
        isSecret: Bool = false,
        options: [RemoteElicitationOption] = [],
        defaultValue: ACPElicitationValue? = nil
    ) -> RemoteElicitationField {
        .init(key: key, type: type, title: key, description: nil, required: required,
              minLength: minLength, maxLength: maxLength, minimum: minimum, maximum: maximum,
              minItems: minItems, maxItems: maxItems, format: format, pattern: pattern,
              isSecret: isSecret, options: options, defaultValue: defaultValue)
    }

    @Test func aHostWorktreesShepherdIsTheSessionOnItsRequestAndCandidatesAreTheOnesShipWouldBind() {
        func row(_ id: String, worktree: String = "w1", canDrive: Bool = true, updatedAt: Int64) -> NativePeerSessions.PeerShepherdSession {
            (id, RemoteSessionSummary(id: "host:\(id)", title: id, agentId: "a", status: "idle", canDrive: canDrive,
                                      worktreeId: worktree, updatedAt: updatedAt))
        }
        let sessions = [
            row("old", updatedAt: 1), row("new", updatedAt: 3),
            row("history", canDrive: false, updatedAt: 4), row("elsewhere", worktree: "w2", updatedAt: 5),
        ]
        func shepherd(_ shepherds: [String: HostSessionShepherd], number: String = "#7") -> NativePeerSessions.PeerWorktreeShepherd {
            NativePeerSessions.worktreeShepherd(sessions, shepherds: shepherds, worktreeID: "w1", number: number)
        }
        let unbound = shepherd([:])
        #expect(unbound.owner == nil)
        #expect(unbound.candidates.map(\.sessionID) == ["new", "old"])

        let pill = HostSessionShepherd(badge: "watching", number: "#7", tooltip: "")
        #expect(shepherd(["history": pill]).owner?.session.sessionID == "history")
        // Another worktree's shepherd leaves the request unbound.
        #expect(shepherd(["elsewhere": pill]).owner == nil)
        // A session that shepherds, or shepherded an older request, can't Ship again.
        let older = shepherd(["old": pill], number: "#8")
        #expect(older.owner == nil)
        #expect(older.candidates.map(\.sessionID) == ["new"])
    }

    /// The sent prompt is trimmed; a paste at either end keeps its chip, cut to what the trim kept.
    @Test func pastedSpansAreCutToTheTrimmedPrompt() {
        let draft = ACPComposerDraft(segments: [.text("see "), .pastedText(ordinal: 1, content: "log 1\nlog 2\n")])
        let text = draft.plainText
        let sent = text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(NativePeerSessions.pastedSpans(of: draft, draft: text, sent: sent)
            == [ACPPastedTextSpan(ordinal: 1, utf16Offset: 4, utf16Length: 11)])
    }

    @Test func remotePermissionMapsOntoTheNativeCard() {
        let described = RemotePermissionOption(
            optionId: "allow-once", name: "Allow", kind: "allow_once", description: "For this request only."
        )
        let empty = RemotePermissionOption(optionId: "reject", name: "Reject", kind: "reject_once", description: "")
        let content = ACPPermissionCardContent(payload: RemotePermissionPayload(
            requestId: 1, toolName: "bash", options: [described, empty], title: "Run command?",
            reason: "Builds the project.", defaultToNo: true,
            mcpServerName: "build-tools", commandSummary: "swift build"
        ))

        #expect(content.heading == "Run command?")
        #expect(content.title == "bash")
        #expect(content.summary == "swift build")
        #expect(content.reason == "Builds the project.")
        #expect(content.mcpServerName == "build-tools")
        #expect(content.defaultToNo)
        #expect(content.options.map(\.description) == ["For this request only.", nil])

        let bare = ACPPermissionCardContent(payload: RemotePermissionPayload(
            requestId: 2, toolName: "bash", options: [], title: "", commandSummary: "bash"
        ))
        #expect(bare.heading == nil)
        #expect(bare.summary == nil)
    }

    @Test func structuredPeerRowsDecodeIntoNativeCards() throws {
        func json<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        let tool = ACPMessage.ToolCall(toolCallId: "tool-1", title: "Run checks",
                                       status: "completed", content: "All checks passed")
        let edit = ACPMessage.FileEdit(path: "Sources/App.swift", added: 2, removed: 1,
                                       newText: "let ready = true")
        let items = [ACPMessage.PlanItem(content: "Update the sidebar", status: "pending")]

        #expect(NativePeerRow(message: .init(
            stableId: "1", kind: "toolCall", text: nil, json: try json(tool), index: 1
        )) == .toolCall(tool))
        #expect(NativePeerRow(message: .init(
            stableId: "2", kind: "fileEdit", text: nil, json: try json(edit), index: 2
        )) == .fileEdit(edit))
        #expect(NativePeerRow(message: .init(
            stableId: "3", kind: "plan", text: nil, json: try json(items), index: 3
        )) == .plan(items))
        #expect(NativePeerRow(message: .init(
            stableId: "4", kind: "thought", text: "Hmm", json: nil, index: 4
        )) == .thought("Hmm"))
    }

    @Test func malformedOrUnknownPeerRowsFallBackToANotice() {
        let broken = NativePeerRow(message: .init(stableId: "1", kind: "toolCall", text: nil, json: "{", index: 1))
        #expect(broken == .systemNotice("Tool call details are unavailable."))

        let unknown = NativePeerRow(message: .init(stableId: "2", kind: "mystery", text: "Body", json: nil, index: 2))
        #expect(unknown == .systemNotice("Body"))
    }

    @Test func thoughtBufferKeepsItsIdentityAndPublishesWhenTextDiverges() {
        let cache = NativePeerRowCache()
        func thought(_ text: String) -> RemoteWireMessage {
            .init(stableId: "t", kind: "thought", text: text, json: nil, index: 0)
        }

        cache.sync([thought("Hel")])
        let buffer = cache.thoughtBuffer(for: "t")
        cache.sync([thought("Hello")])
        #expect(cache.thoughtBuffer(for: "t") === buffer)
        #expect(buffer.value == "Hello")

        // A mounted `ACPThoughtView` observes `buffer`; a divergent replace
        // must reach it through that same object, synchronously.
        var publishes = 0
        let subscription = buffer.objectWillChange.sink { _ in publishes += 1 }
        defer { subscription.cancel() }
        cache.sync([thought("Bye")])
        #expect(cache.thoughtBuffer(for: "t") === buffer)
        #expect(buffer.value == "Bye")
        #expect(publishes == 1)
    }

    @Test func peerQuestionRoundTripsThroughTheNativeInputForm() {
        let payload = RemoteQuestionPayload(requestId: 7, title: "Pick", questions: [
            .init(id: "branch", prompt: "Which branch?",
                  options: [.init(id: "main", label: "main"), .init(id: "dev", label: "dev")],
                  allowMultiple: false),
            .init(id: "targets", prompt: "Targets?",
                  options: [.init(id: "mac", label: "Mac")], allowMultiple: true),
        ])

        let request = NativePeerRequestBridge.userInputRequest(question: payload)
        #expect(request.title == "Pick")
        #expect(request.fields.map(\.key) == ["branch", "targets"])
        #expect(request.fields.map(\.schema.type) == ["string", "array"])
        #expect(request.fields[0].schema.options.map(\.const) == ["main", "dev"])
        guard case .cursor = request.source else {
            Issue.record("Expected a cursor question source")
            return
        }

        let answers = NativePeerRequestBridge.questionAnswers(
            for: .submit(["branch": .string("dev"), "targets": .strings(["mac"])]), question: payload
        )
        #expect(answers == [
            .init(questionId: "branch", selectedOptionIds: ["dev"]),
            .init(questionId: "targets", selectedOptionIds: ["mac"]),
        ])
        #expect(NativePeerRequestBridge.questionAnswers(for: .decline, question: payload) == nil)
        #expect(NativePeerRequestBridge.questionAnswers(for: .cancel, question: payload) == nil)
    }

    @Test func peerElicitationRoundTripsThroughTheNativeInputForm() throws {
        let payload = RemoteElicitationPayload(
            requestId: "form-request", title: "Choose", message: "Pick a value", mode: "form",
            fields: [
                elicitationField("token", type: "string", isSecret: true),
                elicitationField("scopes", type: "array", required: false, minItems: 1,
                                 options: [.init(value: "read", title: "Read", description: "Read only")],
                                 defaultValue: .strings(["read"])),
            ],
            elicitationId: nil, url: nil
        )

        let request = try #require(NativePeerRequestBridge.userInputRequest(elicitation: payload))
        #expect(request.mode == .form)
        #expect(request.title == "Choose")
        #expect(request.fields.map(\.key) == ["token", "scopes"])
        #expect(request.fields[0].schema.isSecret)
        #expect(!request.fields[1].required)
        #expect(request.fields[1].schema.minItems == 1)
        #expect(request.fields[1].schema.options.first?.description == "Read only")
        #expect(request.fields[1].schema.defaultValue?.value as? [String] == ["read"])

        let submit = NativePeerRequestBridge.elicitationReply(for: .submit(["token": .string("abc")]))
        #expect(submit.action == "accept")
        #expect(submit.content == ["token": .string("abc")])
        #expect(NativePeerRequestBridge.elicitationReply(for: .decline).action == "decline")
        #expect(NativePeerRequestBridge.elicitationReply(for: .cancel).content == nil)
    }

    @Test func peerURLElicitationRequiresAnHTTPHost() throws {
        func payload(_ url: String?) -> RemoteElicitationPayload {
            .init(requestId: "url-request", title: nil, message: "Sign in", mode: "url",
                  fields: [], elicitationId: "e1", url: url)
        }

        let valid = try #require(NativePeerRequestBridge.userInputRequest(
            elicitation: payload("https://example.com/auth")
        ))
        guard case .url(let request) = valid.mode else {
            Issue.record("Expected a URL elicitation")
            return
        }
        #expect(request.url.host == "example.com")
        #expect(request.elicitationId == "e1")
        #expect(NativePeerRequestBridge.userInputRequest(elicitation: payload("file:///etc/passwd")) == nil)
        #expect(NativePeerRequestBridge.userInputRequest(elicitation: payload(nil)) == nil)
    }

    @Test func peerPlanRoundTripsThroughTheNativeApprovalPrompt() {
        let payload = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Implement feature",
            overview: "Add peer visibility.", plan: "Render peers.",
            todos: [.init(id: "todo-1", content: "Update the sidebar", status: "pending")],
            isProject: true,
            phases: [.init(name: "Verification", todos: [
                .init(id: "todo-2", content: "Run native tests", status: "pending"),
            ])]
        )

        let params = NativePeerRequestBridge.planParams(payload)
        #expect(params.toolCallId == "tool-1")
        #expect(params.name == "Implement feature")
        #expect(params.todos.map(\.content) == ["Update the sidebar"])
        #expect(params.phases.first?.todos.map(\.id) == ["todo-2"])
        #expect(params.isProject)

        let accepted = NativePeerRequestBridge.planReply(.init(outcome: .accepted(planUri: "alas://plans/tool-1")))
        #expect(accepted.action == "accept")
        #expect(accepted.reason == nil)
        let rejected = NativePeerRequestBridge.planReply(.init(outcome: .rejected(reason: " Needs tests ")))
        #expect(rejected.action == "reject")
        #expect(rejected.reason == "Needs tests")
        #expect(NativePeerRequestBridge.planReply(.init(outcome: .cancelled)).action == "cancel")
    }

    private func startedPeerClient() -> (FakeLinks, NativePeerSessions) {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: {
                links.sessionCarryingPeers.map {
                    .init(serverId: $0.serverId, name: $0.name, state: "online")
                }
            }
        )
        client.start()
        return (links, client)
    }

    @Test func peerProjectInventoryGroupsProjectsWithTheirSessions() throws {
        let (links, client) = startedPeerClient()
        defer { client.stop() }
        links.receive(.projectList(projects: [
            .init(id: "empty", name: "Empty project"),
            .init(id: "active", name: "Active project")
        ]), from: "B")
        links.receive(.sessionList(sessions: [
            .init(id: "s", title: "Session", agentId: "claude", status: "idle", canDrive: true,
                  projectId: "active", worktreeId: "w",
                  worktree: .init(projectName: "Old name", worktreeName: "main", branch: "main",
                                  path: "/active", metricsAvailable: false, comparisonRef: nil,
                                  commitCount: 0, changedFileCount: 0, addedLines: 0,
                                  deletedLines: 0, conflictCount: 0))
        ]), from: "B")

        let repos = try #require(client.snapshot.groups.first).repos(ordering: .manual)
        #expect(Set(repos.compactMap(\.projectId)) == ["empty", "active"])
        let empty = try #require(repos.first { $0.projectId == "empty" })
        #expect(empty.name == "Empty project")
        #expect(empty.worktrees.isEmpty)
        let active = try #require(repos.first { $0.projectId == "active" })
        #expect(active.name == "Active project")
        #expect(active.worktrees.first?.sessions.map(\.id) == ["B:s"])
    }

    @Test func newSessionCanStartFromAnInventoryOnlyPeerProject() throws {
        let (links, client) = startedPeerClient()
        defer { client.stop() }
        links.receive(.projectList(projects: [.init(id: "empty", name: "Empty project")]), from: "B")

        let peer = try #require(client.snapshot.groups.first)
        let repo = try #require(peer.repos(ordering: .manual).first)
        client.beginNewSession(peer: peer, repo: repo)

        #expect(client.newSession?.projectId == "empty")
    }

    @Test func peerProjectInventoryRenameUpdatesItsSidebarLabel() throws {
        let (links, client) = startedPeerClient()
        defer { client.stop() }
        links.receive(.projectList(projects: [.init(id: "empty", name: "Old name")]), from: "B")
        links.receive(.projectList(projects: [.init(id: "empty", name: "Renamed project")]), from: "B")

        let repo = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first)
        #expect(repo.name == "Renamed project")
    }

    @Test func reconnectingPeerReplacesItsProjectInventory() throws {
        let (links, client) = startedPeerClient()
        defer { client.stop() }
        links.receive(.projectList(projects: [.init(id: "old", name: "Old project")]), from: "B")
        links.offline("B")
        links.online("B", name: "Mac B")
        client.refresh()

        #expect(client.snapshot.groups.first?.repos(ordering: .manual).isEmpty == true)
        links.receive(.projectList(projects: [.init(id: "fresh", name: "Fresh project")]), from: "B")
        #expect(client.snapshot.groups.first?.repos(ordering: .manual).compactMap(\.projectId) == ["fresh"])
    }

    @Test func startSelectionAndStopOwnOneDownstream() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s"), row("t")]), from: "B")
        #expect(client.snapshot.groups.first?.sessions.count == 2)
        client.select("B:s")
        #expect(client.selectedSessionId == "B:s")
        #expect(links.sent(to: "B").contains(.subscribe(sessionId: "s")))
        client.select("B:t")
        #expect(links.sent(to: "B").contains(.unsubscribe(sessionId: "s")))
        #expect(links.sent(to: "B").contains(.subscribe(sessionId: "t")))
        client.clearSelection()
        #expect(links.sent(to: "B").contains(.unsubscribe(sessionId: "t")))
        client.stop()
        #expect(client.snapshot.groups.isEmpty)
        #expect(client.selectedSessionId == nil)
    }

    /// A client with `B:s` selected and its transcript loaded, so it can drive it.
    private func drivenSession(_ links: FakeLinks, sessions: [RemoteSessionSummary]? = nil) -> NativePeerSessions {
        links.online("B", name: "Mac B")
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] }
        )
        client.start()
        links.receive(.sessionList(sessions: sessions ?? [row("s")]), from: "B")
        client.select("B:s")
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 1), from: "B")
        return client
    }

    /// An expanded tool call's terminal is read from its host into the
    /// card's terminal host, and no longer once it has exited.
    @Test func anExpandedToolCallReadsItsTerminalUntilItExits() throws {
        let links = FakeLinks()
        let client = drivenSession(links)
        func call(_ status: String, revision: Int) throws {
            let call = ACPToolCall(toolCallId: "c", title: "swift build", status: status, terminalIds: ["t"])
            let json = String(decoding: try JSONEncoder().encode(call), as: UTF8.self)
            let row = RemoteWireMessage(stableId: "c", kind: "toolCall", text: nil, json: json, index: 0)
            links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true,
                                           upserts: [row], epoch: 1, revision: revision), from: "B")
        }
        let reads = { links.sent(to: "B").filter { $0 == .readToolTerminal(sessionId: "s", terminalId: "t") }.count }
        try call("in_progress", revision: 2)
        // A collapsed card reads nothing.
        #expect(reads() == 0)
        let terminals = try #require(client.toolTerminals)
        terminals.setExpanded("c", true)
        #expect(reads() == 1)
        links.receive(.toolTerminal(sessionId: "s", terminalId: "t", text: "Compiling", truncated: false,
                                    exitCode: nil, signal: nil, retained: true), from: "B")
        #expect(terminals.host.terminal(id: "t")?.snapshot(byteLimit: 100).text == "Compiling")

        try call("completed", revision: 3)
        links.receive(.toolTerminal(sessionId: "s", terminalId: "t", text: "Compiling\nDone", truncated: false,
                                    exitCode: 0, signal: nil, retained: true), from: "B")
        let terminal = try #require(terminals.host.terminal(id: "t"))
        #expect(terminal.snapshot(byteLimit: 100).text == "Compiling\nDone")
        #expect(terminal.exitStatus == ACPTerminalExitStatus(exitCode: 0, signal: nil))
        let settled = reads()
        try call("completed", revision: 4)
        #expect(reads() == settled)
    }

    /// A terminal its host no longer has leaves the card, which then says so.
    @Test func aTerminalTheHostLostIsDropped() throws {
        let links = FakeLinks()
        let client = drivenSession(links)
        let call = ACPToolCall(toolCallId: "c", title: "swift build", status: "in_progress", terminalIds: ["t"])
        let json = String(decoding: try JSONEncoder().encode(call), as: UTF8.self)
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true,
                                       upserts: [RemoteWireMessage(stableId: "c", kind: "toolCall", text: nil, json: json, index: 0)],
                                       epoch: 1, revision: 2), from: "B")
        let terminals = try #require(client.toolTerminals)
        terminals.setExpanded("c", true)
        // Empty until the first read, not shown as lost.
        #expect(terminals.host.terminal(id: "t") != nil)
        links.receive(.toolTerminal(sessionId: "s", terminalId: "t", text: "", truncated: false,
                                    exitCode: nil, signal: nil, retained: false), from: "B")
        #expect(terminals.host.terminal(id: "t") == nil)
        terminals.refresh()
        #expect(terminals.host.terminal(id: "t") == nil)
    }

    /// An expanded subagent row reads the child's transcript from its host,
    /// once more when the child's row changes state, and then no longer.
    @Test func anExpandedSubagentReadsItsTranscriptUntilItFinishes() throws {
        let links = FakeLinks()
        let client = drivenSession(links)
        func parentRow(_ state: String, revision: Int) {
            var row = RemoteWireMessage(stableId: "m0", kind: "toolCall", text: nil, json: nil, index: 0)
            row.subagent = .init(id: "child", name: "Explorer", task: "Look around", state: state, lastError: nil)
            links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true,
                                           upserts: [row], epoch: 1, revision: revision), from: "B")
        }
        let reads = { links.sent(to: "B").filter { $0 == .readSubagent(sessionId: "s", subagentId: "child") }.count }
        parentRow("running", revision: 2)
        #expect(reads() == 0)
        let subagents = try #require(client.subagents)
        subagents.setExpanded("child", true)
        #expect(reads() == 1)
        let first = RemoteWireMessage(stableId: "m0", kind: "agent", text: "Looking", json: nil, index: 0)
        links.receive(.subagentTranscript(sessionId: "s", subagentId: "child", found: true, state: "running",
                                          messages: [first]), from: "B")
        #expect(subagents.transcripts["child"]?.messages == [first])

        // The row finishing first gets one more read, for the final rows.
        parentRow("completed", revision: 3)
        #expect(reads() == 2)
        #expect(NativePeerSubagents.liveChildren(
            expanded: subagents.expanded, transcripts: subagents.transcripts, parentStates: ["child": "completed"]) == ["child"])
        links.receive(.subagentTranscript(sessionId: "s", subagentId: "child", found: true, state: "completed",
                                          messages: [first]), from: "B")
        #expect(NativePeerSubagents.liveChildren(
            expanded: subagents.expanded, transcripts: subagents.transcripts, parentStates: ["child": "completed"]).isEmpty)
        parentRow("completed", revision: 4)
        #expect(reads() == 2)
    }

    /// A finished turn asks its host once for a next-prompt suggestion; a
    /// reply for an older transcript or one dismissed first is ignored, and a
    /// new turn drops it.
    @Test func aFinishedTurnAsksOnceForANextPromptSuggestion() {
        let links = FakeLinks()
        let client = drivenSession(links)
        let asks = { links.sent(to: "B").filter { $0 == .suggestNextPrompt(sessionId: "s") }.count }
        #expect(asks() == 1)
        func row(_ index: Int, revision: Int, streaming: String) {
            let message = RemoteWireMessage(stableId: "m\(index)", kind: "agent", text: "Done", json: nil, index: index)
            links.receive(.transcriptDelta(sessionId: "s", streamingState: streaming, canDrive: true,
                                           upserts: [message], epoch: 1, revision: revision), from: "B")
        }
        row(0, revision: 2, streaming: "streaming")
        #expect(asks() == 1)
        // The answer to the first ask came after the transcript moved on.
        links.receive(.nextPromptSuggestion(sessionId: "s", text: "Old"), from: "B")
        #expect(client.nextPromptSuggestion == nil)
        row(0, revision: 3, streaming: "idle")
        #expect(asks() == 2)
        // Typing before the answer lands dismisses it for this turn.
        client.dismissNextPromptSuggestion()
        links.receive(.nextPromptSuggestion(sessionId: "s", text: "Run the tests"), from: "B")
        #expect(client.nextPromptSuggestion == nil)
        row(1, revision: 4, streaming: "idle")
        #expect(asks() == 3)
        links.receive(.nextPromptSuggestion(sessionId: "s", text: "Run the tests"), from: "B")
        #expect(client.nextPromptSuggestion == "Run the tests")

        row(2, revision: 5, streaming: "streaming")
        #expect(client.nextPromptSuggestion == nil)
        #expect(asks() == 3)
        #expect(client.takeNextPromptSuggestion() == nil)
    }

    /// Loading older rows is not a new turn, and turning suggestions off hides
    /// the one shown.
    @Test func olderRowsDoNotRenewADismissedSuggestion() {
        let links = FakeLinks()
        let client = drivenSession(links)
        let asks = { links.sent(to: "B").filter { $0 == .suggestNextPrompt(sessionId: "s") }.count }
        func row(_ index: Int) -> RemoteWireMessage {
            RemoteWireMessage(stableId: "m\(index)", kind: "agent", text: "Done", json: nil, index: index)
        }
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true, messages: [row(5)],
                                          firstIndex: 5, totalCount: 6, epoch: 1, revision: 2), from: "B")
        #expect(asks() == 2)
        links.receive(.nextPromptSuggestion(sessionId: "s", text: "Run the tests"), from: "B")
        client.dismissNextPromptSuggestion()
        links.receive(.transcriptPage(sessionId: "s", epoch: 1, firstIndex: 4, messages: [row(4)]), from: "B")
        #expect(asks() == 2)

        links.receive(.transcriptDelta(sessionId: "s", streamingState: "idle", canDrive: true,
                                       upserts: [row(6)], epoch: 1, revision: 3), from: "B")
        #expect(asks() == 3)
        links.receive(.nextPromptSuggestion(sessionId: "s", text: "Ship it"), from: "B")
        #expect(client.offeredNextPromptSuggestion == "Ship it")
        client.suggestsNextPrompts = { false }
        #expect(client.offeredNextPromptSuggestion == nil)
        #expect(client.takeNextPromptSuggestion() == nil)
    }

    /// The toolbar's task pill shows the newest checklist until a later prompt starts another turn.
    @Test(arguments: [
        (["plan:old", "agent", "plan:new", "agent"], ["new"]),
        (["plan:old", "user", "agent"], nil),
        (["agent"], nil),
    ])
    func currentPlanIsTheNewestChecklistOfTheTurn(kinds: [String], expected: [String]?) throws {
        let messages = try kinds.enumerated().map { index, kind in
            let parts = kind.split(separator: ":").map(String.init)
            let json = try parts.count > 1
                ? String(decoding: JSONEncoder().encode([ACPPlanItem(content: parts[1], status: "pending")]),
                         as: UTF8.self)
                : nil
            return RemoteWireMessage(stableId: "m\(index)", kind: parts[0], text: "", json: json, index: index)
        }
        let plan = NativePeerSessions.currentPlan(in: messages, decode: NativePeerRow.init(message:))
        #expect(plan?.map(\.content) == expected)
    }

    @Test func aSideQuestionFollowsOnlyItsOwnAnswerAndKeepOpensIt() throws {
        let links = FakeLinks()
        let client = drivenSession(links)
        #expect(client.askSideQuestion("why?"))
        let requestId = try #require(client.sideQuestion?.requestId)
        #expect(links.sent(to: "B").contains(.askSideQuestion(sessionId: "s", question: "why?", requestId: requestId)))

        // An answer to another question, such as one it replaced, is not this one's.
        links.receive(.sideQuestionStarted(sessionId: "s", requestId: "stale", sideSessionId: "old", answerStart: 0), from: "B")
        #expect(client.sideQuestion?.sideSessionId == nil)
        links.receive(.sideQuestionStarted(sessionId: "s", requestId: requestId, sideSessionId: "side", answerStart: 2), from: "B")
        #expect(client.sideQuestion?.sideSessionId == "B:side")
        #expect(links.sent(to: "B").contains(.subscribe(sessionId: "side")))

        // The side session's rows fill the card, not the parent's transcript.
        let answer = RemoteWireMessage(stableId: "a", kind: "agent", text: "Because.", json: nil, index: 3)
        links.receive(.transcriptSnapshot(sessionId: "side", streamingState: "idle", canDrive: true, messages: [answer],
                                          firstIndex: 3, totalCount: 4, epoch: 1, revision: 1), from: "B")
        #expect(client.sideTranscript?.messages == [answer])
        #expect(client.transcript?.messages.isEmpty == true)

        client.keepSideQuestion()
        #expect(links.sent(to: "B").contains(.keepSideQuestion(sessionId: "s", requestId: requestId, sideSessionId: "side")))
        // The host lists the kept session before it says it kept it.
        links.receive(.sessionList(sessions: [row("s"), row("side")]), from: "B")
        links.receive(.sideQuestionKept(sessionId: "s", requestId: requestId, sideSessionId: "side"), from: "B")
        #expect(client.selectedSessionId == "B:side")
        #expect(client.sideQuestion == nil)
        #expect(!links.sent(to: "B").contains { if case .dismissSideQuestion = $0 { true } else { false } })
    }

    /// The host sends a transcript's tail; the card fetches back to the question.
    @Test func aLongSideAnswerIsFetchedBackToItsQuestion() throws {
        let links = FakeLinks()
        let client = drivenSession(links)
        client.askSideQuestion("why?")
        let requestId = try #require(client.sideQuestion?.requestId)
        links.receive(.sideQuestionStarted(sessionId: "s", requestId: requestId, sideSessionId: "side", answerStart: 10), from: "B")
        let fetches = { links.sent(to: "B").filter { if case .fetchOlder = $0 { true } else { false } } }
        func row(_ index: Int) -> RemoteWireMessage {
            RemoteWireMessage(stableId: "\(index)", kind: index == 10 ? "user" : "agent", text: "\(index)", json: nil, index: index)
        }

        links.receive(.transcriptSnapshot(sessionId: "side", streamingState: "idle", canDrive: true, messages: [row(200)],
                                          firstIndex: 200, totalCount: 201, epoch: 1, revision: 1), from: "B")
        let limit = RemoteTranscriptSync.tailWindow
        #expect(fetches() == [.fetchOlder(sessionId: "side", beforeIndex: 200, limit: limit)])
        links.receive(.transcriptPage(sessionId: "side", epoch: 1, firstIndex: 110, messages: [row(110)]), from: "B")
        links.receive(.transcriptPage(sessionId: "side", epoch: 1, firstIndex: 20, messages: [row(20)]), from: "B")
        links.receive(.transcriptPage(sessionId: "side", epoch: 1, firstIndex: 0, messages: [row(10)]), from: "B")
        #expect(fetches().map { if case .fetchOlder(_, let before, _) = $0 { before } else { -1 } } == [200, 110, 20])
        let answer = NativePeerSideAnswer(messages: client.sideTranscript?.messages ?? [], answerStart: 10)
        #expect(answer.hasPrompt)
    }

    @Test func leavingTheSessionDeletesItsSideQuestion() throws {
        let links = FakeLinks()
        let client = drivenSession(links, sessions: [row("s"), row("t")])
        client.askSideQuestion("why?")
        let requestId = try #require(client.sideQuestion?.requestId)
        links.receive(.sideQuestionStarted(sessionId: "s", requestId: requestId, sideSessionId: "side", answerStart: 0), from: "B")

        client.select("B:t")
        #expect(client.sideQuestion == nil)
        #expect(links.sent(to: "B").contains(.dismissSideQuestion(sessionId: "s", requestId: requestId)))
        #expect(links.sent(to: "B").contains(.unsubscribe(sessionId: "side")))
    }

    @Test func peerWorktreeSelectsOpenTabsRestoresTheLastOneAndFollowsHostCloses() throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] }
        )
        client.start()
        func tab(_ id: String, _ index: Int?, updatedAt: Int64 = 1) -> RemoteSessionSummary {
            .init(id: id, title: id, agentId: "claude", status: "idle", canDrive: true,
                  isActive: index != nil, tabIndex: index, worktreeId: "w", updatedAt: updatedAt)
        }
        // The history session is the most recently updated.
        links.receive(.sessionList(sessions: [tab("history", nil, updatedAt: 9), tab("s1", 0), tab("s2", 1)]), from: "B")
        let worktree = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        let selection = NativePeerWorktreeSelection(serverId: "B", worktreeId: worktree.id)

        client.selectWorktree(selection)
        #expect(client.selectedSessionId == "B:s1")
        client.selectTab(.session("B:s2"), in: selection)
        client.clearSelection()
        client.selectWorktree(selection)
        #expect(client.selectedSessionId == "B:s2")

        links.receive(.sessionList(sessions: [tab("history", nil, updatedAt: 9), tab("s1", 0), tab("s2", nil)]), from: "B")
        #expect(client.selectedSessionId == "B:s1")
        #expect(client.selectedWorktree == selection)

        links.receive(.sessionList(sessions: [tab("history", nil, updatedAt: 9), tab("s1", nil)]), from: "B")
        #expect(client.selectedSessionId == nil)
        #expect(client.selectedWorktree == selection)
        // Detached once when s2 was picked, and again when the host closed it.
        #expect(links.sent(to: "B").filter { $0 == .unsubscribe(sessionId: "s1") }.count == 2)
    }

    /// Mac B lists idle worktrees `w1` and `w2`; Mac C lists `w3`.
    private func clientWithTwoPeers(roster: @escaping @MainActor () -> [RemoteHelloPeer]) -> (FakeLinks, NativePeerSessions) {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        links.online("C", name: "Mac C")
        let client = NativePeerSessions(federation: FederatedSessionsProvider(links: links), peers: roster)
        client.start()
        func history(_ id: String, _ worktree: String) -> RemoteSessionSummary {
            .init(id: id, title: id, agentId: "claude", status: "idle", canDrive: true,
                  isActive: false, tabIndex: nil, worktreeId: worktree)
        }
        links.receive(.sessionList(sessions: [history("a", "w1"), history("b", "w2")]), from: "B")
        links.receive(.sessionList(sessions: [history("c", "w3")]), from: "C")
        return (links, client)
    }

    private func worktreeIds(on serverId: String, in client: NativePeerSessions) -> [String] {
        client.snapshot.groups.first { $0.serverId == serverId }?.repos(ordering: .manual).flatMap(\.worktrees).map(\.id) ?? []
    }

    @Test func openingAPeerPageRestoresItsLastWorktreeElseItsFirst() throws {
        let (_, client) = clientWithTwoPeers {
            [.init(serverId: "B", name: "Mac B", state: "online"), .init(serverId: "C", name: "Mac C", state: "online")]
        }
        let ids = worktreeIds(on: "B", in: client)
        try #require(ids.count == 2)

        client.openPeer(serverId: "B")
        #expect(client.selectedWorktree?.worktreeId == ids[0])
        client.selectWorktree(NativePeerWorktreeSelection(serverId: "B", worktreeId: ids[1]))
        client.openPeer(serverId: "C")
        #expect(client.activePeerServerId == "C")
        client.openPeer(serverId: "B")
        #expect(client.selectedWorktree?.worktreeId == ids[1])
    }

    @Test func aPeerPageOutlivesItsSelectionUntilLeft() throws {
        let (_, client) = clientWithTwoPeers {
            [.init(serverId: "B", name: "Mac B", state: "online"), .init(serverId: "C", name: "Mac C", state: "online")]
        }
        client.openPeer(serverId: "B")
        client.clearSelection()
        #expect(client.activePeerServerId == "B")
        #expect(client.coversCenterPane)

        // Selecting a worktree elsewhere, as an attention card does, moves the page.
        let other = try #require(worktreeIds(on: "C", in: client).first)
        client.selectWorktree(NativePeerWorktreeSelection(serverId: "C", worktreeId: other))
        #expect(client.activePeerServerId == "C")

        client.leavePeer()
        #expect(client.activePeerServerId == nil)
        #expect(!client.coversCenterPane)
    }

    @Test func forgettingTheActivePeerHandsTheCenterPaneBack() {
        let roster = Roster([
            .init(serverId: "B", name: "Mac B", state: "online"), .init(serverId: "C", name: "Mac C", state: "online"),
        ])
        let (_, client) = clientWithTwoPeers { roster.peers }
        client.openPeer(serverId: "B")
        roster.peers.removeFirst()
        client.refresh()
        #expect(client.activePeerServerId == nil)
        #expect(!client.coversCenterPane)
    }

    @Test func aPeerThatReturnsWhileItsPageShowsReselectsItsLastWorktree() throws {
        let roster = Roster([
            .init(serverId: "B", name: "Mac B", state: "online"), .init(serverId: "C", name: "Mac C", state: "online"),
        ])
        let (_, client) = clientWithTwoPeers { roster.peers }
        let last = try #require(worktreeIds(on: "B", in: client).last)
        client.selectWorktree(NativePeerWorktreeSelection(serverId: "B", worktreeId: last))
        client.clearSelection()
        roster.peers[0] = .init(serverId: "B", name: "Mac B", state: "offline")
        client.refresh()
        #expect(client.selectedWorktree == nil)

        roster.peers[0] = .init(serverId: "B", name: "Mac B", state: "online")
        client.refresh()
        #expect(client.selectedWorktree == NativePeerWorktreeSelection(serverId: "B", worktreeId: last))
    }

    /// The hello roster a test changes between refreshes.
    @MainActor private final class Roster {
        var peers: [RemoteHelloPeer]
        init(_ peers: [RemoteHelloPeer]) { self.peers = peers }
    }

    /// Open session `s` is selected; `h` is history in the same worktree.
    private func clientWithHistorySession() throws -> (FakeLinks, NativePeerSessions) {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] }
        )
        client.start()
        links.receive(historyList(hOpen: false), from: "B")
        let worktree = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        client.selectWorktree(NativePeerWorktreeSelection(serverId: "B", worktreeId: worktree.id))
        return (links, client)
    }

    private func historyList(hOpen: Bool) -> RemoteServerMessage {
        func session(_ id: String, tab: Int?) -> RemoteSessionSummary {
            .init(id: id, title: id, agentId: "claude", status: "idle", canDrive: true,
                  isActive: tab != nil, tabIndex: tab, worktreeId: "w")
        }
        return .sessionList(sessions: [session("s", tab: 0), session("h", tab: hOpen ? 1 : nil)])
    }

    @Test func openingAHistorySessionSelectsItOnceThePeerListsItOpen() throws {
        let (links, client) = try clientWithHistorySession()
        client.openSession("B:h")
        #expect(links.sent(to: "B").last == .openSessionTab(sessionId: "h"))
        #expect(client.selectedSessionId == "B:s")
        links.receive(historyList(hOpen: true), from: "B")
        #expect(client.selectedSessionId == "B:h")
    }

    @Test func aRefusedTabOpenShowsTheReasonAndKeepsTheSelection() throws {
        let (links, client) = try clientWithHistorySession()
        client.openSession("B:h")
        links.receive(.sessionTabActionFailed(sessionId: "h", message: "Session is archived."), from: "B")
        #expect(client.sessionTabError == "Session is archived.")
        #expect(client.selectedSessionId == "B:s")
    }

    @Test func aRetriedTabOpenIgnoresTheEarlierAttemptsLateFailure() throws {
        let (links, client) = try clientWithHistorySession()
        client.openSession("B:h")
        client.clearSelection()
        client.select("B:s")
        client.openSession("B:h")
        links.receive(.sessionTabActionFailed(sessionId: "h", message: "Late."), from: "B")
        #expect(client.sessionTabError == nil)
        links.receive(historyList(hOpen: true), from: "B")
        #expect(client.selectedSessionId == "B:h")
    }

    @Test func refocusingTheShownSessionCancelsAPendingTabOpen() throws {
        let (links, client) = try clientWithHistorySession()
        client.openSession("B:h")
        client.openSession("B:s")
        links.receive(historyList(hOpen: true), from: "B")
        #expect(client.selectedSessionId == "B:s")
    }

    /// Open sessions `s` and `h`, with `h` selected and asked to close.
    private func clientClosingSession() throws -> (FakeLinks, NativePeerSessions) {
        let (links, client) = try clientWithHistorySession()
        links.receive(historyList(hOpen: true), from: "B")
        client.select("B:h")
        client.closeSessionTab("B:h")
        return (links, client)
    }

    @Test func aClosingTabIsAskedForOnceAndStaysUntilThePeerDropsIt() throws {
        let (links, client) = try clientClosingSession()
        client.closeSessionTab("B:h")
        #expect(links.sent(to: "B").filter { $0 == .closeSessionTab(sessionId: "h") }.count == 1)
        #expect(client.closingSessionIds == ["B:h"])
        #expect(client.selectedSessionId == "B:h")
    }

    @Test func aClosedTabLeavingThePeerListSelectsItsNeighbour() throws {
        let (links, client) = try clientClosingSession()
        links.receive(.sessionTabActionSucceeded(sessionId: "h"), from: "B")
        links.receive(historyList(hOpen: false), from: "B")
        #expect(client.closingSessionIds.isEmpty)
        #expect(client.selectedSessionId == "B:s")
    }

    /// After a drag, a tab the host closes hands over to its neighbour in the dragged order, not the host's.
    @Test func aClosedTabSelectsItsNeighbourInTheDraggedOrder() throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] }
        )
        client.start()
        func list(_ open: [String]) -> RemoteServerMessage {
            .sessionList(sessions: open.enumerated().map { index, id in
                .init(id: id, title: id, agentId: "claude", status: "idle", canDrive: true,
                      isActive: true, tabIndex: index, worktreeId: "w")
            })
        }
        links.receive(list(["a", "b", "c"]), from: "B")
        let worktree = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        client.selectWorktree(NativePeerWorktreeSelection(serverId: "B", worktreeId: worktree.id))
        client.moveCenterTab(.host(.session("B:c")), onto: .host(.session("B:a")))
        client.select("B:a")
        #expect(client.centerTabs.prefix(3) == [.host(.session("B:c")), .host(.session("B:a")), .host(.session("B:b"))])

        links.receive(list(["b", "c"]), from: "B")

        #expect(client.selectedSessionId == "B:c")
    }

    @Test func aRefusedTabCloseClearsTheMarkAndShowsTheReason() throws {
        let (links, client) = try clientClosingSession()
        links.receive(.sessionTabActionFailed(sessionId: "h", message: "This session is archived."), from: "B")
        #expect(client.closingSessionIds.isEmpty)
        #expect(client.tabCloseError == "This session is archived.")
        #expect(client.sessionTabError == nil)
        #expect(client.selectedSessionId == "B:h")
    }

    @Test func closingTheLastConsoleOfAConsoleOnlyWorktreeLeavesItsEmptyState() throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let consoles = NativePeerConsoles(
            send: { _, _ in }, supportsConsoles: { _ in true },
            makeSurface: { _, _, _ in throw CancellationError() }
        )
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            consoles: consoles
        )
        client.start()
        consoles.receive(serverId: "B", .list(consoles: [PeerConsoleSummary(
            consoleId: "c", title: "zsh", worktreeId: "w", projectId: "p",
            projectName: "alas", worktreeName: "w", rows: 24, columns: 80)]))
        let worktree = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        let selection = NativePeerWorktreeSelection(serverId: "B", worktreeId: worktree.id)
        client.selectWorktree(selection)
        #expect(client.selectedTab == .console("c"))

        consoles.receive(serverId: "B", .list(consoles: []))

        #expect(client.selectedTab == nil)
        #expect(client.selectedWorktree == selection)
    }

    @Test func aChangedConsoleListRebuildsTheSidebarWithoutASessionListChange() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let consoles = NativePeerConsoles(
            send: { _, _ in }, supportsConsoles: { _ in true },
            makeSurface: { _, _, _ in throw CancellationError() }
        )
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            consoles: consoles
        )
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        let summary = PeerConsoleSummary(
            consoleId: "c", title: "zsh", worktreeId: "w", projectId: "p",
            projectName: "alas", worktreeName: "w", rows: 24, columns: 80)

        consoles.receive(serverId: "B", .list(consoles: [summary]))

        #expect(client.snapshot.groups.first?.consoles == [summary])
    }

    @Test func onlyPeersServingTheHostChannelAreAskedForASnapshot() async throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B") // serves host.v1 + host.events.v1
        links.online("C", name: "Mac C") // serves neither
        var sent: [(String, HostClientMessage)] = []
        let hosts = NativePeerHosts(send: { sent.append(($0, $1)) }, supports: { serverId, _ in serverId == "B" })
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { links.sessionCarryingPeers.map { .init(serverId: $0.serverId, name: $0.name, state: "online") } },
            hosts: hosts
        )
        client.start()
        defer { client.stop() }
        try await eventually("snapshot request") { sent.count == 1 }
        #expect(sent.map(\.0) == ["B"])
        #expect(sent[0].1.request == .snapshot)

        let path = URL(fileURLWithPath: "/srv/idle")
        let idle = WorktreeSnapshot(
            worktree: Worktree(id: Worktree.makeId(path: path), projectId: "p", name: "idle", branch: "idle",
                               path: path, status: .clean, lastActivity: .distantPast),
            operation: nil, isArchived: false
        )
        let project = ProjectSnapshot(ProjectConfig(
            id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast
        ))
        hosts.receive(serverId: "B", .response(id: sent[0].1.id, result: .snapshot(snapshot: HostSnapshot(
            cursor: HostCursor(generation: UUID(), sequence: 0), projects: [project], worktrees: [idle],
            workspaceCheckouts: [], runs: [], sessions: []
        ))))
        try await eventually("host worktrees") { hosts.worktrees["B"] != nil } // connect() resumes on a later turn
        #expect(hosts.worktrees["B"]?.map(\.snapshot.worktree.branch) == ["idle"])
        #expect(hosts.worktrees["C"] == nil)

        links.offline("B")
        client.refresh() // the app refreshes on availability changes; peersChanged drops B
        #expect(hosts.worktrees["B"] == nil)
    }

    @Test func availabilityFiresOnceWhenAChannelSubscribesAndWhenItIsDropped() async throws {
        var sent: [HostClientMessage] = []
        let hosts = NativePeerHosts(send: { sent.append($1) }, supports: { _, _ in true })
        var fired: [String] = []
        hosts.onAvailabilityChanged = { fired.append($0) }
        hosts.peersChanged(online: ["B"])
        try await eventually("snapshot request") { sent.count == 1 }
        let cursor = HostCursor(generation: UUID(), sequence: 0)
        hosts.receive(serverId: "B", .response(id: sent[0].id, result: .snapshot(snapshot: HostSnapshot(
            cursor: cursor, projects: [], worktrees: [], workspaceCheckouts: [], runs: [], sessions: []
        ))))
        try await eventually("subscribe request") { sent.count == 2 }
        #expect(fired.isEmpty)
        hosts.receive(serverId: "B", .response(id: sent[1].id, result: .subscribed))
        #expect(fired == ["B"])
        // A later change on the same subscription is not a transition.
        let project = ProjectSnapshot(ProjectConfig(
            id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast
        ))
        hosts.receive(serverId: "B", .events(events: [.projectChanged(project)], cursor: cursor))
        #expect(fired == ["B"])
        hosts.peersChanged(online: [])
        #expect(fired == ["B", "B"])
    }

    @Test func anIdleHostWorktreeSelectsIntoItsEmptyStateAndClearsWhenTheHostDropsIt() async throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        var sent: [HostClientMessage] = []
        let hosts = NativePeerHosts(send: { sent.append($1) }, supports: { _, _ in true })
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            hosts: hosts
        )
        client.start()
        defer { client.stop() }
        try await eventually("snapshot request") { sent.count == 1 }
        let path = URL(fileURLWithPath: "/srv/idle")
        let idle = Worktree(id: Worktree.makeId(path: path), projectId: "p", name: "idle", branch: "idle",
                            path: path, status: .clean, lastActivity: .distantPast)
        let project = ProjectSnapshot(ProjectConfig(
            id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast
        ))
        let cursor = HostCursor(generation: UUID(), sequence: 0)
        hosts.receive(serverId: "B", .response(id: sent[0].id, result: .snapshot(snapshot: HostSnapshot(
            cursor: cursor, projects: [project],
            worktrees: [WorktreeSnapshot(worktree: idle, operation: nil, isArchived: false)],
            workspaceCheckouts: [], runs: [], sessions: []
        ))))
        try await eventually("subscribe request") { sent.count == 2 }
        hosts.receive(serverId: "B", .response(id: sent[1].id, result: .subscribed))

        let idleRow = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        let selection = NativePeerWorktreeSelection(serverId: "B", worktreeId: idleRow.id)
        client.selectWorktree(selection)
        #expect(client.selectedWorktree == selection)
        #expect(client.selectedTab == nil)
        #expect(client.selectedWorktreeGroup?.worktree != nil)
        #expect(client.newSessionTarget(in: selection) != nil)

        hosts.receive(serverId: "B", .events(events: [.worktreeRemoved(projectID: "p", worktreeID: idle.id)], cursor: cursor))
        #expect(client.selectedWorktree == nil)
    }

    /// A selected idle worktree reads its Changes and Files over the host
    /// channel, only from a host that serves worktree reads, and drops an
    /// answer that lands after the selection moved.
    @Test(arguments: [false, true])
    func aSelectedIdleWorktreeReadsItsFilesOverTheHostChannel(servesReads: Bool) async throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        var sent: [HostClientMessage] = []
        let hosts = NativePeerHosts(
            send: { sent.append($1) },
            supports: { _, capability in capability != HostProtocolCapability.worktreesReadV1 || servesReads }
        )
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            hosts: hosts
        )
        client.start()
        defer { client.stop() }
        try await eventually("snapshot request") { sent.count == 1 }
        func worktree(_ name: String) -> Worktree {
            let path = URL(fileURLWithPath: "/srv/\(name)")
            return Worktree(id: Worktree.makeId(path: path), projectId: "p", name: name, branch: name,
                            path: path, status: .clean, lastActivity: .distantPast)
        }
        let idle = worktree("idle")
        let other = worktree("other")
        let cursor = HostCursor(generation: UUID(), sequence: 0)
        hosts.receive(serverId: "B", .response(id: sent[0].id, result: .snapshot(snapshot: HostSnapshot(
            cursor: cursor,
            projects: [ProjectSnapshot(ProjectConfig(id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast))],
            worktrees: [idle, other].map { WorktreeSnapshot(worktree: $0, operation: nil, isArchived: false) },
            workspaceCheckouts: [], runs: [], sessions: []
        ))))
        try await eventually("subscribe request") { sent.count == 2 }
        hosts.receive(serverId: "B", .response(id: sent[1].id, result: .subscribed))
        let rows = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees)
        func selection(_ worktree: Worktree) throws -> NativePeerWorktreeSelection {
            let row = try #require(rows.first { $0.host?.snapshot.worktree.id == worktree.id })
            return NativePeerWorktreeSelection(serverId: "B", worktreeId: row.id)
        }
        func reads() -> [(id: Int, ref: WorktreeRef, read: HostWorktreeRead)] {
            sent.compactMap { message in
                guard case .readWorktree(let ref, let read) = message.request else { return nil }
                return (message.id, ref, read)
            }
        }

        let idleSelection = try selection(idle)
        let otherSelection = try selection(other)
        client.selectWorktree(idleSelection)

        #expect(client.canReadWorkspace == servesReads)
        guard servesReads else {
            #expect(reads().isEmpty)
            return
        }
        try await eventually("reads of the idle worktree") { reads().count == 2 }
        #expect(reads().allSatisfy { $0.ref == WorktreeRef(projectID: "p", path: idle.path.path) })
        let changesRequestID = try #require(reads().first { $0.read == .changes(comparisonMode: nil) }?.id)
        let filesRequestID = try #require(reads().first { $0.read == .files(path: nil, comparisonMode: nil) }?.id)
        let nodes = [RemoteFileNode(name: "notes.txt", path: "notes.txt", kind: "file", badge: nil, childrenState: "loaded", isSubmodule: false)]
        hosts.receive(serverId: "B", .response(id: filesRequestID, result: .worktreeRead(
            reply: .fileTree(sessionId: idle.id, path: nil, nodes: nodes, truncated: false))))
        try await eventually("file tree") {
            if case .loaded(let loaded) = client.workspace.fileTree { loaded.map(\.path) == ["notes.txt"] } else { false }
        }

        client.selectWorktree(otherSelection)
        try await eventually("reads of the other worktree") { reads().count == 4 }
        let otherFilesRequestID = try #require(reads().last { $0.read == .files(path: nil, comparisonMode: nil) }?.id)
        hosts.receive(serverId: "B", .response(id: changesRequestID, result: .worktreeRead(
            reply: .changeListFailed(sessionId: idle.id, reason: .gitFailed, message: "late"))))
        hosts.receive(serverId: "B", .response(id: otherFilesRequestID, result: .worktreeRead(
            reply: .fileTree(sessionId: other.id, path: nil, nodes: [], truncated: false))))
        try await eventually("other's file tree") { client.workspace.fileTree == .loaded([]) }
        // The late answer resumed first, and was dropped.
        #expect(client.workspace.changes == .loading)
    }

    private final class SentHostMessages {
        var all: [HostClientMessage] = []

        var historyReads: [(id: Int, path: String)] {
            all.compactMap { message in
                guard case .readWorktree(_, .fileHistory(let path)) = message.request else { return nil }
                return (message.id, path)
            }
        }

        var commitFilesReads: [(id: Int, sha: String)] {
            all.compactMap { message in
                guard case .readWorktree(_, .commitFiles(let sha)) = message.request else { return nil }
                return (message.id, sha)
            }
        }
    }

    private struct HistoryHost {
        let links: FakeLinks
        let hosts: NativePeerHosts
        let client: NativePeerSessions
        let sent: SentHostMessages
        let idle: Worktree
        let idleSelection: NativePeerWorktreeSelection
        let otherSelection: NativePeerWorktreeSelection

        @MainActor func answer(_ id: Int, _ reply: RemoteServerMessage) {
            hosts.receive(serverId: "B", .response(id: id, result: .worktreeRead(reply: reply)))
        }

        func history(_ path: String, _ entries: [HostFileHistoryEntry]) -> RemoteServerMessage {
            .fileHistory(sessionId: idle.id, path: path, entries: entries, truncated: false)
        }
    }

    /// A started client on a host serving every read, with two idle worktrees and `idle` selected.
    private func historyHost() async throws -> HistoryHost {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let sent = SentHostMessages()
        let hosts = NativePeerHosts(send: { sent.all.append($1) }, supports: { _, _ in true })
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            hosts: hosts
        )
        client.start()
        try await eventually("snapshot request") { sent.all.count == 1 }
        let worktrees = ["idle", "other"].map { name in
            let path = URL(fileURLWithPath: "/srv/\(name)")
            return Worktree(id: Worktree.makeId(path: path), projectId: "p", name: name, branch: name,
                            path: path, status: .clean, lastActivity: .distantPast)
        }
        hosts.receive(serverId: "B", .response(id: sent.all[0].id, result: .snapshot(snapshot: HostSnapshot(
            cursor: HostCursor(generation: UUID(), sequence: 0),
            projects: [ProjectSnapshot(ProjectConfig(id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast))],
            worktrees: worktrees.map { WorktreeSnapshot(worktree: $0, operation: nil, isArchived: false) },
            workspaceCheckouts: [], runs: [], sessions: []
        ))))
        try await eventually("subscribe request") { sent.all.count == 2 }
        hosts.receive(serverId: "B", .response(id: sent.all[1].id, result: .subscribed))
        let rows = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees)
        func selection(_ worktree: Worktree) throws -> NativePeerWorktreeSelection {
            let row = try #require(rows.first { $0.host?.snapshot.worktree.id == worktree.id })
            return NativePeerWorktreeSelection(serverId: "B", worktreeId: row.id)
        }
        let host = try HistoryHost(
            links: links, hosts: hosts, client: client, sent: sent, idle: worktrees[0],
            idleSelection: selection(worktrees[0]), otherSelection: selection(worktrees[1])
        )
        client.selectWorktree(host.idleSelection)
        return host
    }

    private func historyEntry(_ sha: String, at path: String) -> HostFileHistoryEntry {
        HostFileHistoryEntry(
            commit: CommitInfo(
                sha: sha, shortSha: String(sha.prefix(7)), author: "A", authorInitials: "A", date: .distantPast,
                subject: sha, conventionalTag: nil, filesChanged: 1, insertions: 1, deletions: 0
            ),
            pathAtCommit: path
        )
    }

    /// A host file's history shows its first row's diff, keeps showing as rows are picked (each under the
    /// path the file had then), drops a replaced history's late answer, and closes back to the document
    /// open before the first history: none, or one whose read is still in flight.
    @Test(arguments: [nil, NativePeerWorkspace.Document.file(path: "notes.txt")])
    func aHostFileHistoryFollowsItsRowsAndClosesBackToThePreviousDocument(
        previous: NativePeerWorkspace.Document?
    ) async throws {
        let host = try await historyHost()
        let client = host.client
        defer { client.stop() }
        if let previous { client.open(previous) }

        client.openFileHistory(path: "b.txt")
        try await eventually("history read") { host.sent.historyReads.count == 1 }
        host.answer(host.sent.historyReads[0].id, host.history("b.txt", [historyEntry("b1", at: "b.txt")]))
        try await eventually("first row's diff") { client.workspace.document == .commitDiff(path: "b.txt", sha: "b1") }
        client.loadFileHistory()
        try await eventually("retried read") { host.sent.historyReads.count == 2 }

        client.openFileHistory(path: "c.txt")
        try await eventually("second history read") { host.sent.historyReads.count == 3 }
        let entries = [historyEntry("c1", at: "c.txt"), historyEntry("c2", at: "old/c.txt")]
        host.answer(host.sent.historyReads[1].id, host.history("b.txt", [historyEntry("b1", at: "b.txt")]))
        host.answer(host.sent.historyReads[2].id, host.history("c.txt", entries))
        try await eventually("second history") {
            client.openedFileHistory?.listing == .loaded(.init(entries: entries, truncated: false))
        }
        #expect(client.openedFileHistory?.path == "c.txt")
        #expect(client.workspace.document == .commitDiff(path: "c.txt", sha: "c1"))

        client.selectFileHistoryEntry(entries[1])
        #expect(client.openedFileHistory?.selectedSha == "c2")
        #expect(client.workspace.document == .commitDiff(path: "old/c.txt", sha: "c2"))

        client.closeFileHistory()
        #expect(client.openedFileHistory == nil)
        #expect(client.workspace.document == previous)
    }

    /// Opening another document closes the history, and so does moving to another worktree or selecting
    /// a document tab: a history opened again after that ignores the answer to the one before.
    @Test func navigatingAwayClosesAHostFileHistoryAndDropsItsLateAnswer() async throws {
        let host = try await historyHost()
        let client = host.client
        defer { client.stop() }
        client.openFileHistory(path: "b.txt")
        #expect(client.openedFileHistory != nil)
        client.open(.diff(path: "b.txt", stage: .unstaged))
        #expect(client.openedFileHistory == nil)

        client.openFileHistory(path: "b.txt")
        try await eventually("history reads") { host.sent.historyReads.count == 2 }
        client.selectWorktree(host.otherSelection)
        #expect(client.openedFileHistory == nil)
        client.selectWorktree(host.idleSelection)
        client.openFileHistory(path: "b.txt")
        try await eventually("history read after returning") { host.sent.historyReads.count == 3 }
        let current = [historyEntry("b2", at: "b.txt")]
        host.answer(host.sent.historyReads[1].id, host.history("b.txt", [historyEntry("b1", at: "b.txt")]))
        host.answer(host.sent.historyReads[2].id, host.history("b.txt", current))
        try await eventually("current history") {
            client.openedFileHistory?.listing == .loaded(.init(entries: current, truncated: false))
        }
        #expect(client.workspace.document == .commitDiff(path: "b.txt", sha: "b2"))

        // Selecting the tab of the very document the history shows still closes it.
        client.openDocumentTab(.commitDiff(path: "b.txt", sha: "b2"))
        #expect(client.openedFileHistory == nil)
        #expect(client.workspace.document == .commitDiff(path: "b.txt", sha: "b2"))
    }

    /// A host worktree's changes reads, with "Load older"'s, answered by the test.
    private struct OlderCommitsHost {
        let host: HistoryHost

        var olderReads: [(id: Int, before: String, comparisonRef: String?, skip: Int?)] {
            host.sent.all.compactMap { message in
                guard case .olderCommits(_, let before, _, let ref, let skip) = message.request else { return nil }
                return (message.id, before, ref, skip)
            }
        }

        func commit(_ sha: String) -> CommitInfo {
            CommitInfo(sha: sha, shortSha: String(sha.prefix(7)), author: "A", authorInitials: "A", date: .distantPast,
                       subject: sha, conventionalTag: nil, filesChanged: 1, insertions: 1, deletions: 0)
        }

        /// Answers the `count`th changes read, once sent, with commits `ahead` and HEAD at `head`.
        @MainActor func answerChanges(_ count: Int, ahead: [String], head: String, truncated: Bool = false) async throws {
            func reads() -> [HostClientMessage] {
                host.sent.all.filter { if case .readWorktree(_, .changes) = $0.request { true } else { false } }
            }
            try await eventually("changes read \(count)") { reads().count == count }
            host.answer(reads()[count - 1].id, .changeList(
                sessionId: host.idle.id, comparisonRef: "main", metricsAvailable: true, files: [], staged: [], unstaged: [],
                commits: ahead.map { RemoteCommit(commit($0)) }, truncated: false, commitsTruncated: truncated, headSHA: head))
            try await eventually("changes") {
                if case .loaded(let changes) = host.client.workspace.changes { changes.headSHA == head } else { false }
            }
        }

        /// Answers "Load older"'s `index`th read with `shas`, `aheadCount` of them still ahead.
        @MainActor func answerPage(_ index: Int, _ shas: [String], aheadCount: Int? = nil) async throws {
            try await eventually("page \(index) asked") { olderReads.count > index }
            host.hosts.receive(serverId: "B", .response(
                id: olderReads[index].id, result: .commits(commits: shas.map(commit), aheadCount: aheadCount)))
            try await eventually("page \(index)") { host.client.olderCommits?.commits.last?.sha == shas.last }
        }
    }

    /// "Load older" pages from the oldest commit ahead, then from the last page, until a short page ends
    /// them. They hold while that commit does; a rewritten branch starts them over.
    @Test func olderCommitsArePagedAfterTheCommitsAheadUntilAShortPage() async throws {
        let paging = OlderCommitsHost(host: try await historyHost())
        let client = paging.host.client
        defer { client.stop() }
        try await paging.answerChanges(1, ahead: ["ahead1"], head: "ahead1")

        client.olderCommits?.load()
        let fullPage = (0..<NativePeerSessions.olderCommitsPageSize).map { "old\($0)" }
        try await paging.answerPage(0, fullPage)
        #expect(paging.olderReads[0].before == "ahead1")
        #expect(client.olderCommits?.canLoadMore == true)

        client.olderCommits?.load()
        try await paging.answerPage(1, ["oldest"])
        #expect(paging.olderReads[1].before == fullPage.last)
        #expect(client.olderCommits?.canLoadMore == false)

        client.reloadWorkspace()
        try await paging.answerChanges(2, ahead: ["ahead2", "ahead1"], head: "ahead2")
        #expect(client.olderCommits?.commits.count == fullPage.count + 1)
        client.reloadWorkspace()
        try await paging.answerChanges(3, ahead: ["rebased"], head: "rebased")
        #expect(client.olderCommits?.commits.isEmpty == true)
        #expect(client.olderCommits?.canLoadMore == true)
    }

    /// With no commits ahead, "Load older" pages from the commit checked out, so moving it, by a pull
    /// or a reset, starts them over.
    @Test func olderCommitsWithNoneAheadStartOverWhenHeadMoves() async throws {
        let paging = OlderCommitsHost(host: try await historyHost())
        let client = paging.host.client
        defer { client.stop() }
        try await paging.answerChanges(1, ahead: [], head: "h1")

        client.olderCommits?.load()
        try await paging.answerPage(0, ["h0"])
        #expect(paging.olderReads[0].before == "h1")
        client.reloadWorkspace()
        try await paging.answerChanges(2, ahead: [], head: "h2")
        #expect(client.olderCommits?.commits.isEmpty == true)
    }

    /// Past a list of commits ahead cut short, the host lists on from the ones shown, and those still
    /// ahead stay the branch's own; once a page reaches the comparison branch, history pages as usual.
    @Test func olderCommitsPastACutShortListKeepTheOnesStillAhead() async throws {
        let paging = OlderCommitsHost(host: try await historyHost())
        let client = paging.host.client
        defer { client.stop() }
        try await paging.answerChanges(1, ahead: ["a1"], head: "a0", truncated: true)

        client.olderCommits?.load()
        let page = (0..<NativePeerSessions.olderCommitsPageSize).map { "p\($0)" }
        try await paging.answerPage(0, page, aheadCount: 3)
        #expect(paging.olderReads[0].comparisonRef == "main")
        #expect(paging.olderReads[0].skip == 1)
        #expect(client.olderCommits?.aheadCount == 3)
        client.olderCommits?.load()
        try await paging.answerPage(1, ["q0"])
        #expect(paging.olderReads[1].comparisonRef == nil)
        #expect(paging.olderReads[1].before == page.last)
        #expect(client.olderCommits?.aheadCount == 3)
    }

    /// A picked base branch is read against, for that worktree only: another worktree reads against the
    /// host's base, and the first one's pick holds when it is selected again.
    @Test func aPickedBaseBranchIsReadAgainstForItsWorktreeOnly() async throws {
        let host = try await historyHost()
        let client = host.client
        defer { client.stop() }
        func changesReads() -> [String?] {
            host.sent.all.compactMap { message in
                guard case .readWorktree(_, .changes(_, let base)) = message.request else { return nil }
                return base
            }
        }
        try await eventually("first changes read") { changesReads().count == 1 }
        // Answered, so the next read is sent rather than queued behind it.
        let first = try #require(host.sent.all.last { if case .readWorktree(_, .changes) = $0.request { true } else { false } })
        host.answer(first.id, .changeListFailed(sessionId: host.idle.id, reason: .gitFailed, message: nil))
        try await eventually("first answer applied") { client.workspace.changes != .loading }

        client.selectComparisonBase("release")
        try await eventually("read against the pick") { changesReads().last == "release" }
        #expect(client.comparisonBase == "release")
        client.selectWorktree(host.otherSelection)
        try await eventually("other worktree read") { changesReads().count == 3 }
        #expect(changesReads().last == .some(nil))
        client.selectWorktree(host.idleSelection)
        try await eventually("idle read again") { changesReads().count == 4 }
        #expect(changesReads().last == "release")
    }

    /// Picking the same search hit again reveals it again, though opening its tab clears the last reveal.
    @Test func aHostFileRevealedAgainAtTheSamePositionGetsANewRevision() async throws {
        let host = try await historyHost()
        let client = host.client
        defer { client.stop() }
        client.openHostFile("b.txt", revealLine: 3, character: 1)
        let first = try #require(client.hostFileReveal)
        client.openHostFile("b.txt", revealLine: 3, character: 1)
        let second = try #require(client.hostFileReveal)
        #expect(second.revision > first.revision)
    }

    /// A commit tab shows its first file's diff once the host lists its files and stays the active tab as
    /// files are picked. Another document closes it; selecting its tab again shows the files it read, and
    /// closing the tab leaves nothing behind.
    @Test func aHostCommitTabShowsItsFilesDiffsUntilAnotherDocumentOpens() async throws {
        let host = try await historyHost()
        let client = host.client
        defer { client.stop() }
        let tab = NativePeerCenterTab.commit(sha: "c1")
        client.openCommitTab(sha: "c1", title: "c1 subject")
        try await eventually("commit files read") { host.sent.commitFilesReads.count == 1 }
        let files = ["a.txt", "b.txt"].map {
            RemoteChangedFile(path: $0, status: "M", add: 1, del: 0, conflict: nil, renameFrom: nil)
        }
        host.answer(host.sent.commitFilesReads[0].id, .commitFiles(sessionId: host.idle.id, sha: "c1", files: files, truncated: false))
        try await eventually("first file's diff") { client.workspace.document == .commitDiff(path: "a.txt", sha: "c1") }
        #expect(client.localTabs == [tab])
        #expect(client.activeCenterTab == tab)
        #expect(client.commitTabTitle("c1") == "c1 subject")

        client.selectCommitFile("b.txt")
        #expect(client.workspace.document == .commitDiff(path: "b.txt", sha: "c1"))
        #expect(client.activeCenterTab == tab)

        client.open(.diff(path: "a.txt", stage: .unstaged))
        #expect(client.openedCommit == nil)
        #expect(client.activeCenterTab != tab)

        client.selectCenterTab(tab)
        #expect(client.activeCenterTab == tab)
        #expect(client.workspace.document == .commitDiff(path: "a.txt", sha: "c1"))

        client.closeLocalTab(tab)
        #expect(client.openedCommit == nil)
        #expect(client.localTabs.isEmpty)
        #expect(client.commitTabTitle("c1") == "c1")
    }

    /// A host file is followed once for all its followers, again on each new subscription (which
    /// released the old one's follows) with a nudge to look again, and unfollowed with its last follower.
    @Test func aHostFileIsFollowedAgainOnEachSubscriptionUntilItsLastFollowerStops() async throws {
        var sent: [HostClientMessage] = []
        let hosts = NativePeerHosts(send: { sent.append($1) }, supports: { _, _ in true })
        defer { hosts.stop() }
        let path = URL(fileURLWithPath: "/srv/idle")
        let idle = Worktree(id: Worktree.makeId(path: path), projectId: "p", name: "idle", branch: "idle",
                            path: path, status: .clean, lastActivity: .distantPast)
        let cursor = HostCursor(generation: UUID(), sequence: 0)
        let ref = WorktreeRef(projectID: "p", path: path.path)
        let follow = HostRequest.followFile(worktree: ref, path: "a.txt")
        func requests(_ matches: (HostRequest) -> Bool) -> [HostClientMessage] { sent.filter { matches($0.request) } }
        /// Answers the `count`th snapshot and subscribe.
        func subscribe(_ count: Int) async throws {
            try await eventually("snapshot request") { requests { $0 == .snapshot }.count == count }
            hosts.receive(serverId: "B", .response(id: requests { $0 == .snapshot }[count - 1].id, result: .snapshot(snapshot: HostSnapshot(
                cursor: cursor,
                projects: [ProjectSnapshot(ProjectConfig(id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast))],
                worktrees: [WorktreeSnapshot(worktree: idle, operation: nil, isArchived: false)],
                workspaceCheckouts: [], runs: [], sessions: []
            ))))
            func isSubscribe(_ request: HostRequest) -> Bool {
                if case .subscribeAccepting = request { true } else { false }
            }
            try await eventually("subscribe request") { requests(isSubscribe).count == count }
            hosts.receive(serverId: "B", .response(id: requests(isSubscribe)[count - 1].id, result: .subscribed))
        }
        /// Answers the `count`th followFile.
        func answerFollow(_ count: Int) async throws {
            try await eventually("followFile") { requests { $0 == follow }.count == count }
            hosts.receive(serverId: "B", .response(id: requests { $0 == follow }[count - 1].id, result: .done))
        }
        hosts.peersChanged(online: ["B"])
        try await subscribe(1)
        let worktree = try #require(hosts.worktrees["B"]?.first)

        let heard = Heard()
        let first = Task { await hosts.followFile("a.txt", in: worktree, serverId: "B") { heard.versions.append($0?.contentHash) } }
        try await answerFollow(1)
        let stopFirst = await first.value
        let stopSecond = await hosts.followFile("a.txt", in: worktree, serverId: "B") { _ in }
        #expect(requests { $0 == follow }.count == 1)

        let changed = WorktreeFileVersion(contentHash: "h2", modified: .distantPast)
        hosts.receive(serverId: "B", .events(events: [.fileChanged(worktreeID: idle.id, path: "a.txt", version: changed)], cursor: cursor))
        #expect(heard.versions == ["h2"])

        hosts.receive(serverId: "B", .events(events: [.resync], cursor: cursor))
        try await subscribe(2)
        try await answerFollow(2)
        try await eventually("look again") { heard.versions == ["h2", nil] }

        stopFirst()
        stopSecond()
        try await eventually("unfollowFile") { sent.last?.request == .unfollowFile(worktree: ref, path: "a.txt") }
        #expect(requests { $0 == follow }.count == 2)
    }

    /// A host serving the host channel without `host.worktrees.lifecycle.v1`
    /// lists its worktrees with no controls and is never sent a lifecycle request.
    @Test(arguments: [false, true])
    func peerWorktreeControlsNeedTheLifecycleCapability(lifecycle: Bool) async throws {
        var sent: [(String, HostClientMessage)] = []
        let hosts = NativePeerHosts(
            send: { sent.append(($0, $1)) },
            supports: { _, capability in capability != HostProtocolCapability.worktreesLifecycleV1 || lifecycle }
        )
        defer { hosts.stop() }
        hosts.peersChanged(online: ["B"])
        try await eventually("snapshot request") { sent.count == 1 }
        let path = URL(fileURLWithPath: "/srv/feature")
        let worktree = Worktree(id: Worktree.makeId(path: path), projectId: "p", name: "feature", branch: "feature",
                                path: path, status: .clean, lastActivity: .distantPast)
        let cursor = HostCursor(generation: UUID(), sequence: 0)
        hosts.receive(serverId: "B", .response(id: sent[0].1.id, result: .snapshot(snapshot: HostSnapshot(
            cursor: cursor,
            projects: [ProjectSnapshot(ProjectConfig(id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast))],
            worktrees: [WorktreeSnapshot(worktree: worktree, operation: nil, isArchived: false)],
            workspaceCheckouts: [], runs: [], sessions: []
        ))))
        try await eventually("subscribe request") { sent.count == 2 }
        hosts.receive(serverId: "B", .response(id: sent[1].1.id, result: .subscribed))
        try await eventually("host worktrees") { hosts.worktrees["B"] != nil }
        let feature = try #require(hosts.worktrees["B"]?.first)
        #expect(hosts.controls(for: feature, serverId: "B") == (lifecycle ? .available : .hidden))

        let before = sent.count
        hosts.archive(feature, serverId: "B", peerName: "Mac B")
        guard lifecycle else {
            #expect(sent.count == before) // an older host is never sent a lifecycle request
            return
        }
        try await eventually("archive request") { sent.count == before + 1 }
        let request = try #require(sent.last?.1)
        #expect(request.request == .archiveWorktree(
            worktree: WorktreeRef(projectID: "p", path: path.path),
            lineageID: worktree.lineageID, branch: "feature", discardUnsavedEdits: false
        ))
        hosts.receive(serverId: "B", .response(id: request.id, result: .done))
    }

    /// An idle worktree selected before its host's subscription is ready is
    /// read once it is, and read again after the host reconnects, even
    /// though the reads in flight when the link dropped never got answers.
    @Test func anIdleWorktreeIsReadOnceItsHostIsReadyAndAgainAfterAReconnect() async throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        var sent: [HostClientMessage] = []
        let hosts = NativePeerHosts(send: { sent.append($1) }, supports: { _, _ in true })
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            // As `helloPeers` does: a disconnected peer stays listed, offline.
            peers: { [.init(serverId: "B", name: "Mac B", state: links.sessionCarryingPeers.isEmpty ? "offline" : "online")] },
            hosts: hosts
        )
        client.start()
        defer { client.stop() }
        let path = URL(fileURLWithPath: "/srv/idle")
        let idle = Worktree(id: Worktree.makeId(path: path), projectId: "p", name: "idle", branch: "idle",
                            path: path, status: .clean, lastActivity: .distantPast)
        let snapshot = HostSnapshot(
            cursor: HostCursor(generation: UUID(), sequence: 0),
            projects: [ProjectSnapshot(ProjectConfig(id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast))],
            worktrees: [WorktreeSnapshot(worktree: idle, operation: nil, isArchived: false)],
            workspaceCheckouts: [], runs: [], sessions: []
        )
        func last(_ matches: (HostRequest) -> Bool) -> HostClientMessage? { sent.last { matches($0.request) } }
        func connect(snapshots: Int) async throws {
            try await eventually("snapshot request") { sent.count { $0.request == .snapshot } == snapshots }
            let snapshotID = try #require(last { $0 == .snapshot }?.id)
            hosts.receive(serverId: "B", .response(id: snapshotID, result: .snapshot(snapshot: snapshot)))
            try await eventually("subscribe request") { sent.count { if case .subscribeAccepting = $0.request { true } else { false } } == snapshots }
        }
        func subscribed() throws {
            let subscribeID = try #require(last { if case .subscribeAccepting = $0 { true } else { false } }?.id)
            hosts.receive(serverId: "B", .response(id: subscribeID, result: .subscribed))
        }
        func readCount() -> Int { sent.count { if case .readWorktree = $0.request { true } else { false } } }

        try await connect(snapshots: 1)
        let row = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        client.selectWorktree(NativePeerWorktreeSelection(serverId: "B", worktreeId: row.id))
        #expect(!client.canReadWorkspace)
        #expect(readCount() == 0)

        try subscribed()
        try await eventually("reads once subscribed") { readCount() == 2 }

        // The link drops with both reads unanswered, then comes back.
        links.offline("B")
        client.refresh()
        links.online("B", name: "Mac B")
        client.refresh()
        try await connect(snapshots: 2)
        try subscribed()
        try await eventually("reads after the reconnect") { readCount() == 4 }
    }

    /// A run's forward starts once, is reused by the next Open, and stops
    /// when the host's run stops.
    @Test func aRunsForwardIsReusedAndStopsWithItsRun() async throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        var sent: [HostClientMessage] = []
        let hosts = NativePeerHosts(send: { sent.append($1) }, sendPortForward: { _, _ in }, supports: { _, _ in true })
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            hosts: hosts
        )
        client.start()
        defer { client.stop() }
        // The endpoint's port is taken here, so the forward binds an ephemeral one.
        let busy = try TCPPortListener()
        defer { busy.close() }
        let endpoint = try #require(URL(string: "http://127.0.0.1:\(busy.port)/app"))
        func run(_ status: RunStatus) -> RunRecord {
            RunRecord(
                id: "run-1", scriptKey: "repo:dev.sh", scriptName: "Dev", worktreeID: "wt", branch: "main",
                target: RunExecutionTarget(host: nil, workingDirectory: "/srv/wt"), endpoint: endpoint,
                status: status, startedAt: .distantPast
            )
        }
        let cursor = HostCursor(generation: UUID(), sequence: 0)
        try await eventually("snapshot request") { sent.count == 1 }
        hosts.receive(serverId: "B", .response(id: sent[0].id, result: .snapshot(snapshot: HostSnapshot(
            cursor: cursor, projects: [], worktrees: [], workspaceCheckouts: [], runs: [run(.running)], sessions: []
        ))))
        try await eventually("subscribe request") { sent.count == 2 }
        hosts.receive(serverId: "B", .response(id: sent[1].id, result: .subscribed))

        let url = try #require(await hosts.forwardedEndpoint(endpoint, runID: "run-1", serverId: "B"))
        let port = try #require(url.port)
        #expect(port != busy.port)
        #expect(await hosts.forwardedEndpoint(endpoint, runID: "run-1", serverId: "B") == url)
        #expect(RunPortProbe.isLocalPortInUse(port))

        hosts.receive(serverId: "B", .events(events: [.runChanged(run(.finished(.stopped)))], cursor: cursor))
        try await eventually("forward stopped") { !RunPortProbe.isLocalPortInUse(port) }
    }

    @Test func selectingAPeerSessionLoadsItsWorktreeAndRoutesReplies() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(
            federation: federation,
            peers: {
                [.init(serverId: "B", name: "Mac B", state: "online")]
            },
            comparisonMode: { .branchUpstream }
        )
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        #expect(links.sent(to: "B").contains(
            .listChanges(sessionId: "s", comparisonMode: .branchUpstream)
        ))
        #expect(links.sent(to: "B").contains(
            .listFiles(sessionId: "s", path: nil, comparisonMode: .branchUpstream)
        ))

        links.receive(.changeList(sessionId: "s", comparisonRef: "origin/main", metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        #expect(client.workspace.changes == .loaded(.init(
            comparisonRef: "origin/main", branchFiles: [], staged: [], unstaged: [], commits: [],
            truncated: false, commitsTruncated: false)))

        client.open(.diff(path: "a.swift", stage: nil))
        #expect(links.sent(to: "B").contains(
            .fileDiff(
                sessionId: "s",
                path: "a.swift",
                stage: nil,
                comparisonMode: .branchUpstream
            )
        ))
        // Clicking the selected session again returns to the transcript.
        client.select("B:s")
        #expect(client.workspace.document == nil)
    }

    /// The Files tab lists ignored files only from a host that serves them, while the setting shows them,
    /// and lists again when the setting changes.
    @Test(arguments: [(serves: true, shown: true), (serves: true, shown: false), (serves: false, shown: true)])
    func aPeerListsIgnoredFilesWhileTheSettingShowsThem(serves: Bool, shown: Bool) {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        var showIgnored = shown
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            showsIgnoredFiles: { showIgnored },
            hosts: NativePeerHosts(supports: { _, capability in serves && capability == HostProtocolCapability.filesIgnoredV1 })
        )
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        let rootListings = { links.sent(to: "B").filter {
            if case .listFiles(_, nil, _, _, _) = $0 { true } else { false }
        } }
        #expect(rootListings() == [.listFiles(sessionId: "s", path: nil, includeIgnored: serves && shown)])
        #expect(client.canShowIgnoredFiles == serves)

        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")
        showIgnored.toggle()
        client.showIgnoredFilesChanged()
        #expect(rootListings().dropFirst() == (serves ? [.listFiles(sessionId: "s", path: nil, includeIgnored: !shown)] : []))
    }

    /// A folder project has no git, so a peer never asks it for changes.
    @Test func folderWorktreeSessionPollsItsFilesInsteadOfChanges() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let client = NativePeerSessions(federation: FederatedSessionsProvider(links: links), peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        let folder = RemoteSessionSummary(
            id: "s", title: "s", agentId: "claude", status: "idle", canDrive: true,
            worktree: .init(projectName: "notes", worktreeName: "notes", branch: "", path: "/peer/notes",
                            metricsAvailable: false, comparisonRef: nil, commitCount: 0, changedFileCount: 0,
                            addedLines: 0, deletedLines: 0, conflictCount: 0, isFolder: true))
        links.receive(.sessionList(sessions: [folder]), from: "B")

        client.select("B:s")

        #expect(listChangesCount(links, "s") == 0)
        #expect(!client.requestChanges())

        // Files created on the host show up without a changes reply.
        let fileTreeReads = { links.sent(to: "B").filter { $0 == .listFiles(sessionId: "s", path: nil) }.count }
        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")
        let reads = fileTreeReads()
        client.pollChanges()
        #expect(fileTreeReads() == reads + 1)
        #expect(listChangesCount(links, "s") == 0)
    }

    @Test func worktreeSummaryChangeRefreshesChanges() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        // Let the initial request complete, so a later summary change is
        // not racing a request that's still outstanding.
        links.receive(.changeList(sessionId: "s", comparisonRef: nil, metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        let initial = listChangesCount(links, "s")

        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        #expect(listChangesCount(links, "s") == initial)

        links.receive(.sessionList(sessions: [row("s", changedFiles: 2)]), from: "B")
        #expect(listChangesCount(links, "s") == initial + 1)
    }

    /// A poll reads the changes alone until they differ; only then does the
    /// file tree, like an open document, go stale enough to read again.
    @Test func aPolledChangeReloadsTheFileTreeOnlyWhenTheChangesDiffer() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        let fileTreeReads = { links.sent(to: "B").filter { $0 == .listFiles(sessionId: "s", path: nil) }.count }
        func reply(staged: [RemoteChangedFile]) {
            links.receive(.changeList(sessionId: "s", comparisonRef: nil, metricsAvailable: true,
                                      files: [], staged: staged, unstaged: [], commits: [], truncated: false), from: "B")
        }
        reply(staged: [])
        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")
        let reads = fileTreeReads()

        client.pollChanges()
        reply(staged: [])
        #expect(fileTreeReads() == reads)

        client.pollChanges()
        reply(staged: [RemoteChangedFile(path: "a", status: "M", add: 1, del: 0, conflict: nil, renameFrom: "")])
        #expect(fileTreeReads() == reads + 1)
    }

    /// An edit can keep a file's stats, so a poll reads the open diff again,
    /// keeping it on screen rather than loading.
    @Test func aPollReadsTheOpenDiffAgainWithoutShowingItLoading() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        let diffReads = { links.sent(to: "B").filter { if case .fileDiff = $0 { true } else { false } }.count }
        client.open(.diff(path: "a", stage: .unstaged))
        links.receive(.fileDiffResult(sessionId: "s", path: "a", stage: "unstaged", hunks: [], truncated: false,
                                      metadataNote: nil), from: "B")
        let reads = diffReads()

        client.pollChanges()

        #expect(diffReads() == reads + 1)
        guard case .loaded = client.workspace.documentContent else {
            Issue.record("the open diff showed loading: \(client.workspace.documentContent)")
            return
        }
    }

    /// What a poll reads again: the documents that can change on the host
    /// without an editor buffer watching them.
    @Test(arguments: [
        (NativePeerWorkspace.Document.diff(path: "a.swift", stage: .unstaged), true),
        (.file(path: "logo.png"), true),
        (.file(path: "a.swift"), false),
        (.commitDiff(path: "a.swift", sha: "abc"), false),
        (.checkpointDiff(path: "a.swift", checkpointID: CheckpointID()), true),
    ])
    func aPollReadsAgainOnlyTheDocumentsThatCanChange(document: NativePeerWorkspace.Document, polled: Bool) {
        #expect(NativePeerSessions.pollsDocument(document) == polled)
    }

    /// Install is offered only for a missing adapter Alas manages, on a host
    /// that can install it.
    @Test(arguments: [
        ("codex", "needsSetup", true, true),
        ("codex", "needsSetup", false, false),
        ("codex", "needsAuth", true, false),
        ("gemini", "needsSetup", true, false),
    ])
    func installIsOfferedOnlyForAManagedMissingAdapter(agentID: String, kind: String, hostInstalls: Bool, offered: Bool) {
        let issue = RemoteAgentIssue(kind: kind, message: "")
        #expect(NativePeerSessions.offersAdapterInstall(agentID: agentID, issue: issue, hostInstalls: hostInstalls) == offered)
    }

    /// A session whose row carries no worktree summary keeps comparing its
    /// own (absent) summary, not the one its worktree's console lends the row.
    @Test func aSessionWithoutASummaryIsNotReloadedOnEverySessionList() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let consoles = NativePeerConsoles(
            send: { _, _ in }, supportsConsoles: { _ in true },
            makeSurface: { _, _, _ in throw CancellationError() }
        )
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            consoles: consoles
        )
        client.start()
        let session = RemoteSessionSummary(id: "s", title: "s", agentId: "claude", status: "idle", canDrive: true, worktreeId: "w")
        links.receive(.sessionList(sessions: [session]), from: "B")
        consoles.receive(serverId: "B", .list(consoles: [PeerConsoleSummary(
            consoleId: "c", title: "zsh", worktreeId: "w", projectId: "p", projectName: "alas", worktreeName: "w",
            rows: 24, columns: 80, worktree: row("x", changedFiles: 1).worktree)]))
        client.select("B:s")
        links.receive(.changeList(sessionId: "s", comparisonRef: nil, metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        let initial = listChangesCount(links, "s")

        links.receive(.sessionList(sessions: [session]), from: "B")
        links.receive(.sessionList(sessions: [session]), from: "B")

        #expect(listChangesCount(links, "s") == initial)
    }

    @Test func secondChangesRefreshWhileFirstRefreshInFlightQueuesARetry() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        links.receive(.changeList(sessionId: "s", comparisonRef: nil, metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        let afterInitialLoad = listChangesCount(links, "s")

        // First refresh: nothing in flight, so this sends.
        links.receive(.sessionList(sessions: [row("s", changedFiles: 2)]), from: "B")
        #expect(listChangesCount(links, "s") == afterInitialLoad + 1)

        // Second refresh while the first is still outstanding: must not send
        // a second request the peer's dedup would silently drop.
        links.receive(.sessionList(sessions: [row("s", changedFiles: 3)]), from: "B")
        #expect(listChangesCount(links, "s") == afterInitialLoad + 1)

        // The first refresh's reply lands — the queued retry must fire now.
        links.receive(.changeList(sessionId: "s", comparisonRef: nil, metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        #expect(listChangesCount(links, "s") == afterInitialLoad + 2)
    }

    @Test func worktreeSummaryChangeAlsoRefreshesTheFileTree() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        // Let the root listing finish loading, so a later summary change is
        // re-requesting an already-loaded tree rather than one still in flight.
        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")
        let listFilesCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .listFiles(sessionId: "s", path: nil) }.count
        }
        let initial = listFilesCount()

        links.receive(.sessionList(sessions: [row("s", changedFiles: 2)]), from: "B")
        #expect(listFilesCount() == initial + 1)
    }

    @Test func worktreeSummaryChangeDuringRootLoadQueuesARetryOnReply() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s") // the root listFiles request is now in flight

        let listFilesCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .listFiles(sessionId: "s", path: nil) }.count
        }
        let afterSelect = listFilesCount()

        // A summary change arrives before the root listing's reply: blocked
        // by the in-flight load, so nothing new is sent yet.
        links.receive(.sessionList(sessions: [row("s", changedFiles: 2)]), from: "B")
        #expect(listFilesCount() == afterSelect)

        // The (now-stale) reply for the first request arrives — this must
        // queue an immediate retry instead of leaving the tree stale.
        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")
        #expect(listFilesCount() == afterSelect + 1)
    }

    @Test func secondRootRefreshWhileFirstRefreshInFlightQueuesARetry() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        // Let the initial root load finish, so the tree is `.loaded` — the
        // case `beginRootLoad()` always permits sending on its own.
        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")

        let listFilesCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .listFiles(sessionId: "s", path: nil) }.count
        }
        let afterInitialLoad = listFilesCount()

        // First refresh: the tree is loaded but nothing is in flight, so this sends.
        links.receive(.sessionList(sessions: [row("s", changedFiles: 2)]), from: "B")
        #expect(listFilesCount() == afterInitialLoad + 1)

        // Second refresh while the first is still outstanding: must not send
        // a second request the peer's dedup would silently drop.
        links.receive(.sessionList(sessions: [row("s", changedFiles: 3)]), from: "B")
        #expect(listFilesCount() == afterInitialLoad + 1)

        // The first refresh's reply lands — the queued retry must fire now.
        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")
        #expect(listFilesCount() == afterInitialLoad + 2)
    }

    @Test func switchingSessionsStartsAFreshWorkspace() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s"), row("t")]), from: "B")
        client.select("B:s")
        // "s" finishes loading and opens a document before the switch, so a
        // missing reset would leave both visibly carried over into "t".
        links.receive(.changeList(sessionId: "s", comparisonRef: "origin/main", metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        client.open(.file(path: "a.swift"))
        #expect(client.workspace.changes != .loading)
        #expect(client.workspace.document != nil)

        client.select("B:t")
        #expect(client.workspace.changes == .loading)
        #expect(client.workspace.document == nil)

        // The earlier session's reply arrives late and must not land on "t".
        links.receive(.changeList(sessionId: "s", comparisonRef: nil, metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        #expect(client.workspace.changes == .loading)
    }

    @Test func transcriptRevisionGapResubscribesUntilANewSnapshotArrives() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        let subscriptionCount: () -> Int = {
            links.sent(to: "B").filter { if case .subscribe = $0 { true } else { false } }.count
        }
        let initialSubscriptions = subscriptionCount()

        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 3, revision: 8), from: "B")
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: false,
                                       upserts: [], epoch: 3, revision: 10), from: "B")
        let subscriptionsAfterGap = subscriptionCount()
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "idle", canDrive: false,
                                       upserts: [], epoch: 3, revision: 11), from: "B")
        #expect(subscriptionsAfterGap == initialSubscriptions + 1)
        #expect(subscriptionCount() == subscriptionsAfterGap)
        #expect(client.transcript?.canDrive == false)

        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 3, revision: 10), from: "B")
        let row = RemoteWireMessage(stableId: "m", kind: "agent", text: "Recovered", json: nil, index: 0)
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "idle", canDrive: true,
                                       upserts: [row], epoch: 3, revision: 11), from: "B")
        #expect(subscriptionCount() == subscriptionsAfterGap)
        #expect(client.transcript?.messages.map(\.stableId) == ["m"])
        #expect(client.transcript?.canDrive == true)
    }

    @Test func offlineRemovesRowsAndAttentionButPreservesDraftUntilForgotten() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        var peers = [RemoteHelloPeer(serverId: "B", name: "Mac B", state: "online")]
        let client = NativePeerSessions(federation: federation, peers: { peers })
        client.start()
        links.receive(.sessionList(sessions: [row("s", status: "awaitingInput")]), from: "B")
        client.select("B:s")
        client.draft = "keep this"
        #expect(client.snapshot.attentionCount == 1)
        links.offline("B")
        peers = [.init(serverId: "B", name: "Mac B", state: "offline")]
        client.refresh()
        #expect(client.workspace.changes == .failed(NativePeerWorkspace.offlineMessage))
        #expect(client.snapshot.attentionCount == 0)
        #expect(client.snapshot.groups.first?.sessions.isEmpty == true)
        #expect(client.selectedSessionId == "B:s")
        #expect(client.transcript?.isClosed == true)
        #expect(client.draft == "keep this")
        peers = []
        client.refresh()
        #expect(client.selectedSessionId == nil)
    }

    @Test func onlyHomeConfirmedDriveCanSendAndRejectionKeepsDraft() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        client.draft = "hello"
        client.sendPrompt()
        #expect(!links.sent(to: "B").contains { if case .sendPrompt = $0 { true } else { false } })
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0), from: "B")
        client.sendPrompt()
        #expect(links.sent(to: "B").contains(.sendPrompt(sessionId: "s", text: "hello", attachments: [], intent: "auto")))
        links.receive(.promptRejected(sessionId: "s"), from: "B")
        #expect(client.draft == "hello")
        #expect(client.deliveryError != nil)
    }

    @Test(arguments: [
        ACPComposerDraft(segments: [.pastedText(ordinal: 1, content: "pasted context")]),
        ACPComposerDraft(segments: [.image(uri: "file:///tmp/selected.png", mimeType: "image/png")]),
    ], [true, false])
    func richPeerDraftSurvivesNavigationAndQueueEditKeepsItsChips(rich: ACPComposerDraft, restoredWhileAway: Bool) {
        let (links, client) = drivenClient(canDrive: true)
        let state = client.composerState(for: "B:s")
        state.replaceDraft(rich)
        client.draft = rich.plainText
        client.queueEdit("q")
        client.clearSelection()
        let restore = RemoteServerMessage.queueEditRestored(sessionId: "s", itemId: "q", text: "follow up")
        if restoredWhileAway { links.receive(restore, from: "B") }
        client.select("B:s")
        #expect(client.composerState(for: "B:s") === state)
        if !restoredWhileAway {
            #expect(state.draft == rich)
            #expect(client.draft == rich.plainText)
            links.receive(restore, from: "B")
        }
        #expect(state.draft.segments == rich.segments + [.text(rich.plainText.isEmpty ? "follow up" : "\nfollow up")])
    }

    @Test(arguments: [(true, false), (false, false), (false, true)])
    func imageOnlyRichDraftClearsOnlyAfterHostConfirmationWithoutNewEdits(rejected: Bool, edited: Bool) {
        let (links, client) = drivenClient(canDrive: true)
        let state = client.composerState(for: "B:s")
        let draft = ACPComposerDraft(segments: [.image(uri: "file:///tmp/selected.png", mimeType: "image/png")])
        state.replaceDraft(draft)
        var completed: Bool?
        let accepted = client.sendComposerPrompt(
            images: [.init(name: "selected.png", mimeType: "image/png", data: png)],
            mentions: [], intent: .auto, completion: { completed = $0 })
        #expect(accepted)
        #expect(state.draft == draft)
        let current = edited
            ? ACPComposerDraft(segments: [.image(uri: "file:///tmp/replacement.png", mimeType: "image/png")])
            : draft
        if edited { state.replaceDraft(current) }
        if rejected {
            links.receive(.promptRejected(sessionId: "s"), from: "B")
        } else {
            links.receive(.queueState(sessionId: "s", items: [
                .init(id: "new", text: "", imageCount: 1, resourceCount: 0, status: "pending",
                      lastError: nil, scheduledAt: nil)
            ]), from: "B")
        }
        #expect(!client.isPromptPending)
        #expect(state.draft == (rejected || edited ? current : .empty))
        #expect(completed == !rejected)
    }

    @Test(arguments: [
        (false, false, false), (false, true, false), (true, false, false), (true, true, false),
        (false, false, true), (false, true, true), (true, false, true), (true, true, true),
    ])
    func queueEditDuringPendingSendKeepsBothDraftsOnRejection(whileAway: Bool, edited: Bool, rejected: Bool) {
        let (links, client) = drivenClient(canDrive: true)
        client.draft = "submitted prompt"
        client.sendPrompt()
        if edited { client.draft = "next prompt" }
        client.queueEdit("q")
        if whileAway { client.clearSelection() }
        links.receive(.queueEditRestored(sessionId: "s", itemId: "q", text: "restored item"), from: "B")
        if whileAway && !rejected { client.select("B:s") }
        if rejected {
            links.receive(.promptRejected(sessionId: "s"), from: "B")
        } else {
        links.receive(.queueState(sessionId: "s", items: [
            .init(id: "new", text: "submitted prompt", imageCount: 0, resourceCount: 0, status: "pending",
                  lastError: nil, scheduledAt: nil)
        ]), from: "B")
        }
        if whileAway && rejected { client.select("B:s") }
        let next = edited ? "next prompt\nrestored item" : "restored item"
        #expect(client.draft == (rejected ? "submitted prompt\n" + next : next))
        #expect(client.composerState(for: "B:s").draft.plainText == client.draft)
        #expect(!client.isPromptPending)
    }

    @Test(arguments: [false, true])
    func identicallyRetypedDraftSurvivesSendConfirmation(whileAway: Bool) {
        let (links, client) = drivenClient(canDrive: true)
        client.draft = "continue"
        client.sendPrompt()
        client.draft = ""
        client.draft = "continue"
        if whileAway { client.clearSelection() }
        links.receive(.queueState(sessionId: "s", items: [
            .init(id: "new", text: "continue", imageCount: 0, resourceCount: 0, status: "pending",
                  lastError: nil, scheduledAt: nil)
        ]), from: "B")
        if whileAway { client.select("B:s") }
        #expect(!client.isPromptPending)
        #expect(client.draft == "continue")
        #expect(client.composerState(for: "B:s").draft.plainText == "continue")
    }

    @Test(arguments: [(true, false, false), (false, false, false), (true, true, false), (true, true, true)])
    func pendingSendIsConfirmedAfterNavigatingBack(
        confirmationWhileAway: Bool, reconnect: Bool, disconnectedBeforeNavigation: Bool
    ) {
        let (links, client) = drivenClient(canDrive: true)
        links.receive(.sessionList(sessions: [row("s"), row("t")]), from: "B")
        client.draft = "submitted"
        client.sendPrompt()
        if disconnectedBeforeNavigation {
            links.offline("B")
            #expect(client.transcript?.isClosed == true)
            client.clearSelection()
            links.online("B", name: "Mac B")
            links.receive(.sessionList(sessions: [row("s"), row("t")]), from: "B")
        }
        client.select("B:t")
        client.draft = "other session"
        if reconnect, !disconnectedBeforeNavigation {
            links.offline("B")
            links.online("B", name: "Mac B")
            links.receive(.sessionList(sessions: [row("s"), row("t")]), from: "B")
        }
        let confirmation = RemoteServerMessage.queueState(sessionId: "s", items: [
            .init(id: "new", text: "submitted", imageCount: 0, resourceCount: 0, status: "pending",
                  lastError: nil, scheduledAt: nil)
        ])
        if confirmationWhileAway {
            links.receive(confirmation, from: "B")
            #expect(client.draft == "other session")
        }
        client.select("B:s")
        if !confirmationWhileAway {
            #expect(client.isPromptPending)
            links.receive(confirmation, from: "B")
        }
        #expect(client.draft.isEmpty)
        #expect(client.composerState(for: "B:s").draft.isEmpty)
        #expect(!client.isPromptPending)
    }

    @Test func editorContextTracksConnectionAndCapabilitiesWithoutRemounting() {
        let (links, client) = drivenClient(canDrive: true)
        let context = NativePeerComposerState.EditorContext(client: client, sessionId: "B:s")
        #expect(context.isOpen)
        var config = RemoteSessionConfig(sessionId: "s", models: [], modes: [], autoRunEnabled: false, acceptsImages: false)
        links.receive(.sessionConfig(config), from: "B")
        #expect(context.config?.acceptsImages == false)
        config = RemoteSessionConfig(sessionId: "s", models: [], modes: [], autoRunEnabled: false, acceptsImages: true)
        links.receive(.sessionConfig(config), from: "B")
        #expect(context.config?.acceptsImages == true)
        client.clearSelection()
        #expect(!context.isOpen)
        #expect(context.config == nil)
        client.select("B:s")
        #expect(!context.isOpen)
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 2, revision: 0), from: "B")
        #expect(context.isOpen)
    }

    @Test(arguments: [(1, false), (2, false), (2, true)])
    func hostReplaySettlesPendingDeliveryWhenItsEpochChanged(epoch: Int, queued: Bool) {
        let (links, client) = drivenClient(canDrive: true)
        client.draft = "submitted"
        var completed: Bool?
        let accepted = client.sendComposerPrompt(images: [], mentions: [], intent: .auto, completion: { completed = $0 })
        #expect(accepted)
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: epoch, revision: 1), from: "B")
        let queue: [RemoteQueuedPrompt] = queued ? [
            .init(id: "new", text: "submitted", imageCount: 0, resourceCount: 0, status: "pending",
                  lastError: nil, scheduledAt: nil)
        ] : []
        links.receive(.queueState(sessionId: "s", items: queue), from: "B")
        if queued {
            #expect(!client.isPromptPending)
            #expect(completed == true)
            #expect(client.draft.isEmpty)
        } else if epoch == 1 {
            #expect(client.isPromptPending)
            #expect(completed == nil)
        } else {
            #expect(!client.isPromptPending)
            #expect(completed == false)
            #expect(client.draft == "submitted")
            client.sendPrompt()
            #expect(client.isPromptPending)
        }
    }

    private func drivenClient(canDrive: Bool) -> (FakeLinks, NativePeerSessions) {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: canDrive,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0), from: "B")
        return (links, client)
    }

    @Test func chipChangeWhileNotWriterTakesOverFirst() {
        let (links, client) = drivenClient(canDrive: false)
        let spec = ChipSpec(source: .configOption(id: "effort"), options: [], currentId: "low")
        client.selectChip(spec, itemId: "high")
        let drive = links.sent(to: "B").filter {
            switch $0 { case .takeOver, .setConfigOption: true
            default: false }
        }
        #expect(drive == [.takeOver(sessionId: "s"),
                          .setConfigOption(sessionId: "s", configId: "effort", value: .string("high"))])
    }

    @Test(arguments: [
        (ChipSpec.Source.model, "opus", RemoteClientMessage.setModel(sessionId: "s", modelId: "opus")),
        (ChipSpec.Source.mode, "plan", RemoteClientMessage.setMode(sessionId: "s", modeId: "plan")),
        (ChipSpec.Source.configOption(id: "model"), "gpt",
         RemoteClientMessage.setConfigOption(sessionId: "s", configId: "model", value: .string("gpt"))),
    ])
    func chipSourcesDispatchTheirVerb(source: ChipSpec.Source, itemId: String, expected: RemoteClientMessage) {
        let (links, client) = drivenClient(canDrive: true)
        client.selectChip(ChipSpec(source: source, options: [], currentId: nil), itemId: itemId)
        let verbs = links.sent(to: "B").filter {
            switch $0 { case .setModel, .setMode, .setConfigOption, .takeOver: true
            default: false }
        }
        #expect(verbs == [expected])
    }

    @Test func chipsAndSteeringSurviveFederationRescoping() {
        let (links, client) = drivenClient(canDrive: true)
        let chips = RemoteChipState(model: nil, thinking: nil, mode: nil, parameters: [], booleans: [],
                                    autoRun: "supported")
        links.receive(.sessionConfig(RemoteSessionConfig(
            sessionId: "s", models: [], modes: [], currentModel: nil, currentMode: nil, autoRunEnabled: false,
            acceptsImages: false, chips: chips, supportsSteering: true)), from: "B")
        #expect(client.transcript?.config?.chips == chips)
        #expect(client.transcript?.config?.supportsSteering == true)
    }

    @Test func olderHostConfigFallsBackToLegacyModelAndModeChips() {
        let config = RemoteSessionConfig(sessionId: "s", models: [.init(id: "opus", name: "Opus")],
                                         modes: [.init(id: "plan", name: "Plan")], currentModel: "opus",
                                         currentMode: "plan", autoRunEnabled: false, acceptsImages: false)
        let state = NativePeerComposerState.chipState(from: config)
        #expect(state.models?.source == .model)
        #expect(state.models?.currentId == "opus")
        #expect(state.mode?.source == .mode)
        #expect(state.thinking == nil)
    }

    @Test func unknownChipSourceIsHiddenAndUnknownPresentationIsStandard() {
        var config = RemoteSessionConfig(sessionId: "s", models: [], modes: [], currentModel: nil,
                                         currentMode: nil, autoRunEnabled: false, acceptsImages: false)
        let future = RemoteChip(source: "telepathy", configId: nil, options: [], currentId: nil)
        let known = RemoteChip(source: "config", configId: "ctx",
                               options: [.init(id: "1m", name: "1M", description: nil, kind: nil)], currentId: "1m")
        config.chips = RemoteChipState(model: future, thinking: nil, mode: nil,
                                       parameters: [.init(id: "ctx", label: "Context", presentation: "hologram", chip: known)],
                                       booleans: [], autoRun: "supported")
        let state = NativePeerComposerState.chipState(from: config)
        #expect(state.models == nil)
        #expect(state.parameters.map(\.presentation) == [.standard])
    }

    @Test func queuedSendIsConfirmedByQueueState() {
        let (links, client) = drivenClient(canDrive: true)
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true, upserts: [],
                                       epoch: 1, revision: 1), from: "B")
        client.draft = "next"
        client.sendPrompt()
        links.receive(.queueState(sessionId: "s", items: [
            RemoteQueuedPrompt(id: UUID().uuidString, text: "next", imageCount: 0, resourceCount: 0,
                               status: "pending", lastError: nil, scheduledAt: nil)
        ]), from: "B")
        #expect(client.draft.isEmpty)
        client.draft = "after"
        client.sendPrompt()
        #expect(links.sent(to: "B").contains(.sendPrompt(sessionId: "s", text: "after", attachments: [], intent: "auto")))
    }

    @Test func queueStateWithAnIdenticalOlderItemDoesNotConfirmTheSend() {
        let (links, client) = drivenClient(canDrive: true)
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true, upserts: [],
                                       epoch: 1, revision: 1), from: "B")
        func item(_ id: UUID) -> RemoteQueuedPrompt {
            RemoteQueuedPrompt(id: id.uuidString, text: "continue", imageCount: 0, resourceCount: 0,
                               status: "pending", lastError: nil, scheduledAt: nil)
        }
        let older = UUID()
        links.receive(.queueState(sessionId: "s", items: [item(older)]), from: "B")
        client.draft = "continue"
        client.sendPrompt()
        links.receive(.queueState(sessionId: "s", items: [item(older)]), from: "B")
        #expect(client.draft == "continue")
        #expect(client.isPromptPending)
        links.receive(.queueState(sessionId: "s", items: [item(older), item(UUID())]), from: "B")
        #expect(client.draft.isEmpty)
        #expect(!client.isPromptPending)
    }

    @Test(arguments: [("", "fix this"), ("unsent", "unsent\nfix this")])
    func queueEditRestoredKeepsAnUnsentDraft(existing: String, expected: String) {
        let (links, client) = drivenClient(canDrive: true)
        client.draft = existing
        links.receive(.queueEditRestored(sessionId: "s", itemId: "i", text: "fix this"), from: "B")
        #expect(client.draft == expected)
    }

    @Test func queueEditRestoredAfterSwitchingSessionsReturnsWithTheSession() {
        let (links, client) = drivenClient(canDrive: true)
        links.receive(.sessionList(sessions: [row("s"), row("t")]), from: "B")
        client.queueEdit("i")
        client.select("B:t")
        links.receive(.queueEditRestored(sessionId: "s", itemId: "i", text: "fix this"), from: "B")
        #expect(client.draft.isEmpty)
        client.select("B:s")
        #expect(client.draft == "fix this")
        client.select("B:t")
        client.select("B:s")
        #expect(client.draft == "fix this")
    }

    /// The smallest bytes that sniff as a PNG.
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    @Test(arguments: ["look at this", ""])
    func attachedImagesRideThePromptAndClearOnceTheHostEchoesThem(text: String) {
        let (links, client) = drivenClient(canDrive: true)
        client.draft = text
        #expect(client.addAttachment(png, name: "shot.png") == nil)
        client.sendPrompt()
        let wire = RemoteAttachment(name: "shot.png", mimeType: "image/png", dataBase64: png.base64EncodedString())
        #expect(links.sent(to: "B").contains(.sendPrompt(sessionId: "s", text: text, attachments: [wire], intent: "auto")))
        #expect(client.attachments.count == 1)

        // The host labels each image on the user row it records with the
        // file it stored it as, not the name the viewer sent.
        let label = "🖼 3F2504E0-4F89-11D3-9A0C-0305E82C3301.png"
        let rowText = text.isEmpty ? label : text + "\n\n" + label
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true, upserts: [
            .init(stableId: "m0", kind: "user", text: rowText, json: nil, index: 0),
        ], epoch: 1, revision: 1), from: "B")
        #expect(!client.isPromptPending)
        #expect(client.draft.isEmpty)
        #expect(client.attachments.isEmpty)
    }

    @Test func attachmentsTheHostWouldRefuseAreNeverStaged() {
        let (_, client) = drivenClient(canDrive: true)
        #expect(client.addAttachment(Data("not an image".utf8), name: "notes.txt") != nil)
        for _ in 0..<RemoteAttachmentLimits.maxCount { client.addAttachment(png, name: nil) }
        #expect(client.addAttachment(png, name: nil) != nil)
        #expect(client.attachments.count == RemoteAttachmentLimits.maxCount)
    }

    @Test(arguments: [false, true])
    func artifactCardsReadTheirVersionFromAPeerThatServesThem(serves: Bool) async throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let client = NativePeerSessions(
            federation: FederatedSessionsProvider(links: links),
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            hosts: NativePeerHosts(supports: { _, capability in serves && capability == HostProtocolCapability.artifacts })
        )
        client.start()
        defer { client.stop() }
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        guard let reader = client.artifactReader() else {
            #expect(!serves)
            return
        }
        #expect(serves)
        let reference = ACPArtifactReference(
            id: UUID(), path: "notes/plan.md", version: 3, title: "Plan", kind: .markdown, byteSize: 4,
            publishedAt: Date(), toolCallId: nil)
        let asked = RemoteClientMessage.readArtifact(sessionId: "s", path: "notes/plan.md", version: 3)
        func askedCount() -> Int { links.sent(to: "B").filter { $0 == asked }.count }
        let read = Task { await reader.read(reference) }
        try await eventually("the read") { askedCount() == 1 }
        // Another Version's answer settles nothing.
        links.receive(.artifactUnavailable(sessionId: "s", path: "notes/plan.md", version: 2, reason: .notFound, byteSize: nil),
                      from: "B")
        links.receive(.artifactContents(sessionId: "s", path: "notes/plan.md", version: 3, kind: .markdown,
                                        data: Data("# Hi".utf8)), from: "B")
        #expect(await read.value == .contents(ArtifactContent(kind: .markdown, data: Data("# Hi".utf8))))

        // Closing the sheet cancels its read: it ends then, and a late answer settles nothing twice.
        let closed = Task { await reader.read(reference) }
        try await eventually("the second read") { askedCount() == 2 }
        closed.cancel()
        #expect(await closed.value == .unavailable(NativePeerSessions.peerUnavailableMessage))
        links.receive(.artifactContents(sessionId: "s", path: "notes/plan.md", version: 3, kind: .markdown,
                                        data: Data("# Hi".utf8)), from: "B")

        // A read cancelled before it starts is never sent.
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await reader.read(reference)
        }
        #expect(await early.value == .unavailable(NativePeerSessions.peerUnavailableMessage))
        #expect(askedCount() == 2)

        // Leaving the session ends a read its answer would no longer reach.
        let left = Task { await reader.read(reference) }
        try await eventually("the third read") { askedCount() == 3 }
        client.clearSelection()
        #expect(await left.value == .unavailable(NativePeerSessions.peerUnavailableMessage))
    }

    @Test func promptsCarryOnlyTheMentionsStillInTheDraftAndDropStaleCandidates() {
        let (links, client) = drivenClient(canDrive: true)
        var config = RemoteSessionConfig(sessionId: "s", models: [], modes: [], currentModel: nil, currentMode: nil,
                                         autoRunEnabled: false, acceptsImages: false)
        config.supportsMentions = true
        links.receive(.sessionConfig(config), from: "B")
        let file = RemoteMention(kind: RemoteMention.file, value: "App.swift", name: "App.swift")
        let session = RemoteMention(kind: RemoteMention.session, value: "s2", name: "Refactor")

        client.searchMentions("ap")
        client.searchMentions("app")
        #expect(links.sent(to: "B").contains(.searchMentions(sessionId: "s", query: "app")))
        links.receive(.mentionCandidates(sessionId: "s", query: "ap", candidates: [session]), from: "B")
        #expect(client.mentionCandidates.isEmpty)
        #expect(client.mentionCandidatesQuery == nil)
        links.receive(.mentionCandidates(sessionId: "s", query: "app", candidates: [file]), from: "B")
        #expect(client.mentionCandidates == [file])
        #expect(client.mentionCandidatesQuery == "app")

        // Past the host's cap a pick is refused up front.
        let many = (0..<RemoteAttachmentLimits.maxMentionCount).map {
            RemoteMention(kind: RemoteMention.file, value: "f\($0)", name: "f\($0)")
        }
        client.draft = many.map { "@" + $0.name }.joined(separator: " ")
        #expect(many.allSatisfy { client.addMention($0, in: client.draft) == nil })
        #expect(client.addMention(file, in: client.draft) == NativePeerComposerState.tooManyMentions)

        // A pick replaced by another of the same name loses its marker.
        let otherFile = RemoteMention(kind: RemoteMention.file, value: "Old/App.swift", name: "App.swift")
        client.addMention(otherFile, in: "fix ")
        client.addMention(file, in: "fix ")
        client.addMention(session, in: "fix @App.swift ")
        client.draft = "fix @App.swift"
        client.sendPrompt()
        #expect(links.sent(to: "B").last == .sendPrompt(
            sessionId: "s", text: "fix @App.swift", attachments: [], intent: "auto", mentions: [file]))

        // Only a queue item carrying the mention confirms the send.
        func queue(resources: Int) -> RemoteServerMessage {
            .queueState(sessionId: "s", items: [RemoteQueuedPrompt(
                id: UUID().uuidString, text: "fix @App.swift", imageCount: 0, resourceCount: resources,
                status: "pending", lastError: nil, scheduledAt: nil)])
        }
        links.receive(queue(resources: 0), from: "B")
        #expect(client.isPromptPending)
        links.receive(queue(resources: 1), from: "B")
        #expect(!client.isPromptPending)
    }

    @Test func queueRowsMoveByTheLocalRulesAndRouteMoveAndPromote() {
        func item(_ id: UUID, status: String = "pending", scheduled: Bool = false) -> RemoteQueuedPrompt {
            RemoteQueuedPrompt(id: id.uuidString, text: "t", imageCount: 0, resourceCount: 0, status: status,
                               lastError: nil, scheduledAt: scheduled ? 1_800_000_000_000 : nil)
        }
        let (head, a, b, later) = (UUID(), UUID(), UUID(), UUID())
        let targets = NativePeerComposerState.moveTargets([
            item(head, status: "sending"), item(a), item(b), item(later, scheduled: true),
        ])
        // Nothing passes the in-flight head; scheduled items neither move nor get passed.
        #expect(targets[a.uuidString] == .init(up: nil, down: b.uuidString))
        #expect(targets[b.uuidString] == .init(up: a.uuidString, down: nil))
        #expect(targets[later.uuidString] == .init(up: nil, down: nil))
        #expect(targets[head.uuidString] == nil)

        let (links, client) = drivenClient(canDrive: true)
        client.queueMove(b.uuidString, to: a.uuidString)
        client.queuePromote(b.uuidString)
        #expect(links.sent(to: "B").suffix(2) == [
            .queueMove(sessionId: "s", itemId: b.uuidString, targetItemId: a.uuidString),
            .queuePromote(sessionId: "s", itemId: b.uuidString),
        ])
    }

    @Test func selectedSessionResubscribesWhenPeerReturns() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        var peers = [RemoteHelloPeer(serverId: "B", name: "Mac B", state: "online")]
        let client = NativePeerSessions(federation: federation, peers: { peers })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        client.draft = "continue later"
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 4, revision: 0), from: "B")
        links.offline("B")
        peers = [.init(serverId: "B", name: "Mac B", state: "offline")]
        client.refresh()
        #expect(client.transcript?.isClosed == true)

        peers = [.init(serverId: "B", name: "Mac B", state: "online")]
        links.online("B", name: "Mac B")
        let subscriptionsBefore = links.sent(to: "B").filter { $0 == .subscribe(sessionId: "s") }.count
        let changesBefore = listChangesCount(links, "s")
        let listFilesCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .listFiles(sessionId: "s", path: nil) }.count
        }
        let filesBefore = listFilesCount()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        let subscriptionsAfter = links.sent(to: "B").filter { $0 == .subscribe(sessionId: "s") }.count
        #expect(subscriptionsAfter == subscriptionsBefore + 1)
        #expect(listChangesCount(links, "s") > changesBefore)
        // The root file listing was in flight when the peer went offline;
        // reconnecting must not leave it gated on a request that will never
        // get a reply.
        #expect(listFilesCount() > filesBefore)
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0), from: "B")
        #expect(client.transcript?.canDrive == true)
        #expect(client.draft == "continue later")
    }

    @Test func openDocumentSurvivesAReconnectAndReplaysItsRequest() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        var peers = [RemoteHelloPeer(serverId: "B", name: "Mac B", state: "online")]
        let client = NativePeerSessions(federation: federation, peers: { peers })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        client.open(.file(path: "a.swift"))
        #expect(client.workspace.document == .file(path: "a.swift"))

        links.offline("B")
        peers = [.init(serverId: "B", name: "Mac B", state: "offline")]
        client.refresh()
        // Content is unreadable while offline, but the user's place is kept.
        #expect(client.workspace.document == .file(path: "a.swift"))
        #expect(client.workspace.documentContent == .failed(NativePeerWorkspace.offlineMessage))

        peers = [.init(serverId: "B", name: "Mac B", state: "online")]
        links.online("B", name: "Mac B")
        let readFileCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .readFile(sessionId: "s", path: "a.swift") }.count
        }
        let before = readFileCount()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        // Reconnecting must not silently fall back to the transcript.
        #expect(client.workspace.document == .file(path: "a.swift"))
        #expect(readFileCount() == before + 1)
    }

    @Test func anOpenCommitTabReadsItsFilesAgainAfterAReconnect() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        var peers = [RemoteHelloPeer(serverId: "B", name: "Mac B", state: "online")]
        let client = NativePeerSessions(federation: federation, peers: { peers })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        client.openCommitTab(sha: "c1")
        let commitFilesCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .listCommitFiles(sessionId: "s", sha: "c1") }.count
        }
        #expect(commitFilesCount() == 1)

        links.offline("B")
        peers = [.init(serverId: "B", name: "Mac B", state: "offline")]
        client.refresh()
        peers = [.init(serverId: "B", name: "Mac B", state: "online")]
        links.online("B", name: "Mac B")
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        #expect(client.openedCommit?.sha == "c1")
        #expect(commitFilesCount() == 2)
    }

    @Test func reloadWorkspaceQueuesRetriesWhenRequestsAreAlreadyInFlight() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s") // sends the initial listChanges and root listFiles

        let changesCount: () -> Int = { listChangesCount(links, "s") }
        let filesCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .listFiles(sessionId: "s", path: nil) }.count
        }
        let changesAfterSelect = changesCount()
        let filesAfterSelect = filesCount()

        // A manual "Refresh from peer" click while both are still outstanding
        // must not resend yet, but must queue a retry.
        client.reloadWorkspace()
        #expect(changesCount() == changesAfterSelect)
        #expect(filesCount() == filesAfterSelect)

        // The original replies arrive — the queued retries must fire.
        links.receive(.changeList(sessionId: "s", comparisonRef: nil, metricsAvailable: true,
                                  files: [], staged: [], unstaged: [], commits: [], truncated: false), from: "B")
        links.receive(.fileTree(sessionId: "s", path: nil, nodes: [], truncated: false), from: "B")
        #expect(changesCount() == changesAfterSelect + 1)
        #expect(filesCount() == filesAfterSelect + 1)
    }

    @Test func reloadWorkspaceAlsoRefreshesAnOpenDocument() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        client.open(.file(path: "a.swift"))
        // Let the initial read complete, so the later summary change finds
        // nothing in flight to gate on.
        links.receive(.fileContents(sessionId: "s", path: "a.swift", text: "old", truncated: false), from: "B")

        let readFileCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .readFile(sessionId: "s", path: "a.swift") }.count
        }
        let afterOpen = readFileCount()

        // The peer edited the open file — its summary changes, and the open
        // document should be re-requested along with changes and files.
        links.receive(.sessionList(sessions: [row("s", changedFiles: 2)]), from: "B")
        #expect(readFileCount() == afterOpen + 1)
    }

    @Test func documentRefreshWhileInFlightQueuesARetry() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s", changedFiles: 1)]), from: "B")
        client.select("B:s")
        client.open(.file(path: "a.swift")) // readFile is now in flight

        let readFileCount: () -> Int = {
            links.sent(to: "B").filter { $0 == .readFile(sessionId: "s", path: "a.swift") }.count
        }
        let afterOpen = readFileCount()

        // Summary changes while the read is still outstanding: must not
        // resend yet (the peer would drop the duplicate), but must queue
        // a retry.
        links.receive(.sessionList(sessions: [row("s", changedFiles: 2)]), from: "B")
        #expect(readFileCount() == afterOpen)

        // The original reply arrives — the queued retry must fire now.
        links.receive(.fileContents(sessionId: "s", path: "a.swift", text: "old", truncated: false), from: "B")
        #expect(readFileCount() == afterOpen + 1)
    }

    @Test func openingADifferentDocumentIsNeverGatedByThePreviousOnesInFlightState() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        client.open(.file(path: "a.swift")) // readFile("a.swift") in flight, no reply yet

        client.open(.file(path: "b.swift"))
        #expect(links.sent(to: "B").contains(.readFile(sessionId: "s", path: "b.swift")))
        #expect(client.workspace.document == .file(path: "b.swift"))
    }

    @Test func returningToAnEarlierDocumentWaitsForItsOriginalReplyRatherThanResending() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")

        client.open(.file(path: "a.swift")) // readFile(a) in flight, no reply yet
        client.open(.file(path: "b.swift")) // readFile(b) in flight, a's reply still pending

        let readFileACount: () -> Int = {
            links.sent(to: "B").filter { $0 == .readFile(sessionId: "s", path: "a.swift") }.count
        }
        let afterFirstOpenOfA = readFileACount()

        // Back to A, before its original reply ever arrived.
        client.open(.file(path: "a.swift"))
        #expect(client.workspace.document == .file(path: "a.swift"))
        // Must not resend — the peer would drop the duplicate by request key.
        #expect(readFileACount() == afterFirstOpenOfA)

        // A's original (now-stale) reply finally arrives — must trigger a
        // fresh request rather than silently standing in as current.
        links.receive(.fileContents(sessionId: "s", path: "a.swift", text: "old", truncated: false), from: "B")
        #expect(readFileACount() == afterFirstOpenOfA + 1)
    }

    @Test func planRejectionRequiresAndTrimsReason() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0), from: "B")
        links.receive(.planRequest(sessionId: "s", payload: .init(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "",
            plan: "", todos: [], isProject: false, phases: []
        )), from: "B")

        client.respondToPlan(requestId: .string("plan-1"), action: "reject", reason: "  \n ")
        #expect(!links.sent(to: "B").contains {
            if case .planResponse(_, .string("plan-1"), _, _) = $0 { return true }
            return false
        })

        client.respondToPlan(requestId: .string("plan-1"), action: "reject", reason: "  Needs a clearer scope.  ")
        #expect(links.sent(to: "B").contains(
            .planResponse(sessionId: "s", requestId: .string("plan-1"),
                          action: "reject", reason: "Needs a clearer scope.")
        ))
    }

    @Test(arguments: ["confirmed", "dismissed", "rejected", "offline", "selection", "ownership", "readonly", "wrongSession", "rollback", "lateRejection", "streaming"])
    func visualAnswersWaitForHostOutcome(outcome: String) async throws {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        var decodes = 0
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        }, decodeVisualRow: {
            decodes += 1
            return NativePeerRow(message: $0)
        })
        client.start()
        defer { client.stop() }
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        var visual = ACPVisualAid(
            id: UUID(), title: "Pick", html: "<p>Pick</p>",
            question: .init(prompt: "Which?", options: [.init(id: "a", label: "A"), .init(id: "b", label: "B")],
                            allowMultiple: false), createdAt: .distantPast)
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: outcome != "readonly",
                                          messages: [RemoteSessionGateway.toWire(.visualAid(visual), index: 0)],
                                          firstIndex: 0, totalCount: 1, epoch: 1, revision: 0), from: "B")
        let answer: ACPVisualAid.Answer = outcome == "dismissed" ? .dismissed(at: .distantPast)
            : .answered(selectedOptionIds: ["b"], note: "Looks good", at: .distantPast)
        if outcome == "readonly" || outcome == "wrongSession" {
            #expect(await client.answerVisualAid(visual.id, answer: answer,
                                                sessionId: outcome == "wrongSession" ? "B:other" : "B:s") == false)
            #expect(!links.sent(to: "B").contains { if case .visualAidResponse = $0 { true } else { false } })
            return
        }
        let submission = Task { await client.answerVisualAid(visual.id, answer: answer, sessionId: "B:s") }
        try await eventually("visual response") {
            links.sent(to: "B").contains { if case .visualAidResponse = $0 { true } else { false } }
        }
        let request = try #require(links.sent(to: "B").first {
            if case .visualAidResponse = $0 { true } else { false }
        })
        guard case .visualAidResponse(let sessionId, let id, let action, let ids, let note, let requestId) = request else { return }
        #expect(sessionId == "s")
        #expect(id == visual.id.uuidString)
        #expect(action == (outcome == "dismissed" ? "dismiss" : "answer"))
        #expect(ids == (outcome == "dismissed" ? [] : ["b"]))
        #expect(note == (outcome == "dismissed" ? nil : "Looks good"))
        switch outcome {
        case "confirmed", "dismissed", "rollback", "lateRejection", "streaming":
            visual.answer = answer
            links.receive(.transcriptDelta(sessionId: "s", streamingState: "idle", canDrive: true,
                                           upserts: [RemoteSessionGateway.toWire(.visualAid(visual), index: 0)],
                                           epoch: 1, revision: 1), from: "B")
        case "rejected":
            links.receive(.visualAidRejected(sessionId: "s", visualId: id, reason: "notWriter", requestId: requestId), from: "B")
        case "offline":
            links.offline("B")
            client.refresh()
        case "ownership":
            links.receive(.transcriptDelta(sessionId: "s", streamingState: "idle", canDrive: false,
                                           upserts: [], epoch: 1, revision: 1), from: "B")
        default: client.clearSelection()
        }
        #expect(await submission.value == (["confirmed", "dismissed", "rollback", "lateRejection", "streaming"].contains(outcome)))
        if outcome == "streaming" {
            let confirmedDecodes = decodes
            #expect(confirmedDecodes > 0)
            for revision in 2...5 {
                links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true,
                                               upserts: [.init(stableId: "text", kind: "agent", text: "Chunk \(revision)", json: nil, index: 1)],
                                               epoch: 1, revision: revision), from: "B")
            }
            #expect(decodes == confirmedDecodes)
        }
        if outcome == "rollback" || outcome == "lateRejection" {
            let status = client.visualStatus(for: visual.id, sessionId: "B:s")
            #expect(status.error == nil)
            if outcome == "lateRejection" {
                links.receive(.visualAidRejected(sessionId: "s", visualId: id, reason: "invalid", requestId: requestId), from: "B")
            } else {
                visual.answer = nil
                links.receive(.transcriptDelta(sessionId: "s", streamingState: "idle", canDrive: true,
                                               upserts: [RemoteSessionGateway.toWire(.visualAid(visual), index: 0)],
                                               epoch: 1, revision: 2), from: "B")
            }
            #expect(status.error == ACPVisualAidSendStatus.failureMessage)
        }
    }

    @Test func urlElicitationCannotBeAcceptedBeforeOpeningBrowser() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0), from: "B")
        links.receive(.elicitationRequest(sessionId: "s", payload: .init(
            requestId: "url-request", title: nil, message: "Sign in", mode: "url", fields: [],
            elicitationId: "oauth", url: "https://example.com/connect"
        )), from: "B")

        client.respondToElicitation(requestId: "url-request", action: "accept", content: [:])

        #expect(!links.sent(to: "B").contains {
            if case .elicitationResponse(_, "url-request", "accept", _) = $0 { return true }
            return false
        })

        var requestedURL: URL?
        var finishOpening: (@MainActor (Bool) -> Void)?
        var didOpen = false
        client.openElicitationURL(requestId: "url-request", openURL: { url, finish in
            requestedURL = url
            finishOpening = finish
        }, completion: { didOpen = $0 })
        #expect(requestedURL?.absoluteString == "https://example.com/connect")
        finishOpening?(false)
        #expect(!didOpen)
        #expect(!links.sent(to: "B").contains {
            if case .elicitationResponse(_, "url-request", "accept", _) = $0 { return true }
            return false
        })

        client.openElicitationURL(requestId: "url-request", openURL: { url, finish in
            requestedURL = url
            finishOpening = finish
        }, completion: { didOpen = $0 })
        finishOpening?(true)
        #expect(didOpen)
        #expect(links.sent(to: "B").contains(
            .elicitationResponse(sessionId: "s", requestId: "url-request", action: "accept", content: [:])
        ))
    }

    @Test func formElicitationCanBeCancelled() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0), from: "B")
        links.receive(.elicitationRequest(sessionId: "s", payload: .init(
            requestId: "form-request", title: "Choose", message: "Pick a value", mode: "form", fields: [],
            elicitationId: nil, url: nil
        )), from: "B")

        client.respondToElicitation(requestId: "form-request", action: "cancel")

        #expect(links.sent(to: "B").contains(
            .elicitationResponse(sessionId: "s", requestId: "form-request", action: "cancel", content: nil)
        ))
    }

    @Test(arguments: [false, true])
    func stopControlIsShownForEveryActivePeerState(hasCancellableBackgroundWork: Bool) {
        #expect(NativePeerSessionControls.showsStop(for: "streaming"))
        #expect(NativePeerSessionControls.showsStop(for: "awaitingPermission"))
        #expect(NativePeerSessionControls.showsStop(for: "awaitingInput"))
        #expect(NativePeerSessionControls.showsStop(for: "idle", hasCancellableBackgroundWork: hasCancellableBackgroundWork)
            == hasCancellableBackgroundWork)
    }

    @Test func pendingPromptCannotBeRoutedTwiceBeforeConfirmation() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0), from: "B")
        client.draft = "run the checks"

        client.sendPrompt()
        client.sendPrompt()

        #expect(links.sent(to: "B").filter {
            if case .sendPrompt(_, "run the checks", _, _, _, _, _) = $0 { return true }
            return false
        }.count == 1)
        #expect(client.isPromptPending)
    }

    @Test func olderTranscriptPageCannotConfirmPendingPrompt() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        let tail = RemoteWireMessage(stableId: "agent-1", kind: "agent", text: "Earlier response", json: nil, index: 1)
        links.receive(.transcriptSnapshot(sessionId: "s", streamingState: "idle", canDrive: true,
                                          messages: [tail], firstIndex: 1, totalCount: 2, epoch: 1, revision: 0), from: "B")
        client.draft = "run the checks"

        client.sendPrompt()
        let historicalDuplicate = RemoteWireMessage(
            stableId: "old-user", kind: "user", text: "run the checks", json: nil, index: 0
        )
        links.receive(.transcriptPage(sessionId: "s", epoch: 1, firstIndex: 0,
                                      messages: [historicalDuplicate]), from: "B")

        #expect(client.isPromptPending)
        #expect(client.draft == "run the checks")

        let deliveredPrompt = RemoteWireMessage(
            stableId: "new-user", kind: "user", text: "run the checks", json: nil, index: 2
        )
        links.receive(.transcriptDelta(sessionId: "s", streamingState: "streaming", canDrive: true,
                                       upserts: [deliveredPrompt], epoch: 1, revision: 1), from: "B")
        #expect(!client.isPromptPending)
        #expect(client.draft.isEmpty)
    }

    @Test func olderTranscriptFetchIsSingleFlight() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        client.start()
        links.receive(.sessionList(sessions: [row("s")]), from: "B")
        client.select("B:s")
        let tail = RemoteWireMessage(
            stableId: "agent-180", kind: "agent", text: "Latest response", json: nil, index: 180
        )
        links.receive(.transcriptSnapshot(
            sessionId: "s", streamingState: "idle", canDrive: true,
            messages: [tail], firstIndex: 180, totalCount: 181, epoch: 1, revision: 0
        ), from: "B")

        client.fetchOlder()
        client.fetchOlder()

        #expect(links.sent(to: "B").filter {
            $0 == .fetchOlder(
                sessionId: "s", beforeIndex: 180, limit: RemoteTranscriptSync.tailWindow
            )
        }.count == 1)

        let older = RemoteWireMessage(
            stableId: "agent-90", kind: "agent", text: "Older response", json: nil, index: 90
        )
        links.receive(.transcriptPage(
            sessionId: "s", epoch: 1, firstIndex: 90, messages: [older]
        ), from: "B")
        client.fetchOlder()

        #expect(links.sent(to: "B").filter {
            $0 == .fetchOlder(
                sessionId: "s", beforeIndex: 90, limit: RemoteTranscriptSync.tailWindow
            )
        }.count == 1)
    }

    private func projectRow(_ id: String, projectId: String = "p", worktreeId: String = "w1") -> RemoteSessionSummary {
        .init(id: id, title: id, agentId: "claude", status: "idle", canDrive: true,
              projectId: projectId, worktreeId: worktreeId,
              worktree: .init(projectName: "alas", worktreeName: "wt", branch: "feat", path: "/peer/\(worktreeId)",
                              metricsAvailable: false, comparisonRef: nil, commitCount: 0,
                              changedFileCount: 0, addedLines: 0, deletedLines: 0, conflictCount: 0))
    }

    private func worktreeOption(_ id: String, projectId: String?, projectName: String = "alas") -> RemoteWorktreeOption {
        .init(id: id, projectName: projectName, worktreeName: id, branch: id, path: "/peer/\(id)",
              metricsAvailable: false, comparisonRef: nil, commitCount: 0, changedFileCount: 0,
              addedLines: 0, deletedLines: 0, conflictCount: 0, projectId: projectId)
    }

    private func startedClientWithPeerRepo(
        supportsRepoHookApproval: @escaping @MainActor (String) -> Bool = { _ in false },
        decideRepoHook: @escaping @MainActor (String, PeerRepoHook, RepoHookApprovalContext) async
            -> RepoHookApprovalDecision = { _, _, _ in .skip }
    ) -> (FakeLinks, NativePeerSessions, NativePeerGroup, NativePeerRepoGroup) {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        let client = NativePeerSessions(
            federation: federation,
            peers: { [.init(serverId: "B", name: "Mac B", state: "online")] },
            supportsRepoHookApproval: supportsRepoHookApproval,
            decideRepoHook: decideRepoHook
        )
        client.start()
        links.receive(.sessionList(sessions: [projectRow("s")]), from: "B")
        let peer = client.snapshot.groups[0]
        let repo = peer.repos(ordering: .lastUpdateDesc)[0]
        return (links, client, peer, repo)
    }

    @Test func aCreatedPeerSessionIsSelectedOnceItsRowArrives() throws {
        let (links, client, peer, repo) = startedClientWithPeerRepo()
        client.beginNewSession(peer: peer, repo: repo)
        #expect(links.sent(to: "B").contains(.listWorktrees))
        #expect(links.sent(to: "B").contains(.listAgents))

        links.receive(.worktreeList(worktrees: [worktreeOption("w1", projectId: "p"),
                                                worktreeOption("w9", projectId: "other")]), from: "B")
        links.receive(.agentList(agents: [.init(id: "claude", name: "Claude", isDefault: true)]), from: "B")
        #expect(client.newSession?.worktrees?.map(\.id) == ["w1"])
        #expect(client.newSession?.isLoading == false)

        client.createNewSession(worktreeId: "w1", agentId: "claude", modelId: "opus", effortId: "high")
        #expect(client.newSession?.phase == .creating)
        #expect(links.sent(to: "B").last
            == .createSession(worktreeId: "w1", agentId: "claude", modelId: "opus", effortId: "high"))

        links.receive(.sessionCreated(session: projectRow("new")), from: "B")
        #expect(client.newSession == nil)
        links.receive(.sessionList(sessions: [projectRow("new"), projectRow("s")]), from: "B")
        #expect(client.selectedSessionId == "B:new")
    }

    @Test func aHandoffPromptWaitsInOnlyTheSessionItsSheetCreates() throws {
        let (links, client, peer, repo) = startedClientWithPeerRepo()
        links.receive(.projectList(projects: [.init(id: "p", name: "alas")]), from: "B")
        let worktree = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        let handoff = "Fix the failing checks."

        client.beginNewSession(in: NativePeerWorktreeSelection(serverId: "B", worktreeId: worktree.id), initialPrompt: handoff)
        client.createNewSession(worktreeId: nil, agentId: "claude", modelId: nil, effortId: nil)
        links.receive(.sessionCreated(session: projectRow("new")), from: "B")
        #expect(client.composerState(for: "B:new").draft == ACPComposerDraft(segments: [.text(handoff)]))

        client.beginNewSession(peer: peer, repo: repo)
        client.createNewSession(worktreeId: "w1", agentId: "claude", modelId: nil, effortId: nil)
        links.receive(.sessionCreated(session: projectRow("plain")), from: "B")
        #expect(client.composerState(for: "B:plain").draft.isEmpty)
    }

    @Test func aWorktreesNewSessionNeedsOnlyAgentOptions() throws {
        let (links, client, _, _) = startedClientWithPeerRepo()
        links.receive(.projectList(projects: [
            .init(id: "p", name: "alas"),
            .init(id: "p-ssh", name: "alas", linkedProjectId: "p"),
        ]), from: "B")
        let history = RemoteSessionSummary(id: "s", title: "s", agentId: "claude", status: "idle", canDrive: true,
                                           isActive: false, projectId: "p-ssh", worktreeId: "w1",
                                           worktree: projectRow("s").worktree)
        links.receive(.sessionList(sessions: [history]), from: "B")
        let worktree = try #require(client.snapshot.groups.first?.repos(ordering: .manual).first?.worktrees.first)
        let selection = NativePeerWorktreeSelection(serverId: "B", worktreeId: worktree.id)
        // Its only session is history, so selecting the worktree opens no tab.
        client.selectWorktree(selection)
        #expect(client.selectedTab == nil)
        links.sent.removeAll()

        client.beginNewSession(in: selection)

        #expect(links.sent(to: "B") == [.listAgents])
        links.receive(.agentList(agents: [
            .init(id: "local", name: "Local only", isDefault: true, unavailableProjectIds: ["p-ssh"]),
            .init(id: "claude", name: "Claude", isDefault: false),
        ]), from: "B")
        #expect(client.newSession?.isLoading == false)
        let request = try #require(client.newSession)
        let agents = request.availableAgents(worktreeId: nil, createsWorktree: false)
        #expect(agents.map(\.id) == ["claude"])
        let agentId = try #require(NativePeerNewSession.preselectedAgentId(in: agents))

        client.createNewWorktreeSession(base: "main", branch: "feature/x", agentId: "claude", modelId: nil, effortId: nil)
        #expect(links.sent(to: "B") == [.listAgents])

        client.createNewSession(worktreeId: "w2", agentId: agentId, modelId: "opus", effortId: "high")
        #expect(links.sent(to: "B").last
            == .createSession(worktreeId: "w1", agentId: "claude", modelId: "opus", effortId: "high"))
        links.offline("B")
        #expect(client.newSessionTarget(in: selection) == nil)
    }

    @Test func aRefusedCreateKeepsTheSheetWithTheReason() {
        let (links, client, peer, repo) = startedClientWithPeerRepo()
        client.beginNewSession(peer: peer, repo: repo)
        client.createNewSession(worktreeId: "w1", agentId: "claude", modelId: nil, effortId: nil)
        links.receive(.createSessionFailed(message: "Agent is no longer available."), from: "B")
        #expect(client.newSession?.phase == .failed("Agent is no longer available."))
    }

    @Test func aWorktreeCreatedOnThePeerSelectsItsSession() {
        let (links, client, peer, repo) = startedClientWithPeerRepo()
        client.beginNewSession(peer: peer, repo: repo)
        #expect(links.sent(to: "B").contains(.listBranches(projectId: "p")))
        links.receive(.branchList(projectId: "p", branches: ["dev", "main"], preferredBase: "main"), from: "B")
        #expect(client.newSession?.branches == .loaded(names: ["dev", "main"], preferredBase: "main"))

        client.createNewWorktreeSession(
            base: "main", branch: "feature/x", agentId: "claude", modelId: "opus", effortId: "high")
        #expect(client.newSession?.phase == .creating)
        #expect(links.sent(to: "B").last == .createWorktreeSession(
            projectId: "p", base: "main", branch: "feature/x", agentId: "claude",
            modelId: "opus", effortId: "high"))

        links.receive(.worktreeSessionCreated(session: projectRow("new", worktreeId: "w2")), from: "B")
        #expect(client.newSession == nil)
        links.receive(.sessionList(sessions: [projectRow("new", worktreeId: "w2"), projectRow("s")]), from: "B")
        #expect(client.selectedSessionId == "B:new")
    }

    @Test(arguments: [
        (.approve, .approve(hash: "h")),
        (.skip, .skip),
        (.cancel, nil),   // nothing is created; the sheet can be edited again
    ] as [(RepoHookApprovalDecision, RepoHookConsent?)])
    func aCreateWaitingOnHookApprovalIsSentAgainWithTheAnswer(
        decision: RepoHookApprovalDecision, resent: RepoHookConsent?
    ) async throws {
        var asked: [(String, PeerRepoHook, RepoHookApprovalContext)] = []
        let (links, client, peer, repo) = startedClientWithPeerRepo(
            supportsRepoHookApproval: { $0 == "B" },
            decideRepoHook: {
                asked.append(($0, $1, $2))
                return decision
            }
        )
        client.beginNewSession(peer: peer, repo: repo)
        client.createNewWorktreeSession(base: "main", branch: "feature/x", agentId: "claude", modelId: nil, effortId: nil)
        #expect(links.sent(to: "B").last == .createWorktreeSession(
            projectId: "p", base: "main", branch: "feature/x", agentId: "claude", repoHook: .ask))
        links.sent.removeAll()

        let hook = PeerRepoHook(event: .worktreeCreate, text: "echo hi\n", hash: "h")
        links.receive(.worktreeSessionNeedsRepoHookApproval(hook: hook), from: "B")

        if let resent {
            try await eventually("re-sent create") { !links.sent(to: "B").isEmpty }
            #expect(links.sent(to: "B") == [.createWorktreeSession(
                projectId: "p", base: "main", branch: "feature/x", agentId: "claude", repoHook: resent)])
            #expect(client.newSession?.phase == .creating)
        } else {
            try await eventually("sheet editable again") { client.newSession?.phase == .editing }
            #expect(links.sent(to: "B").isEmpty)
        }
        #expect(asked.map(\.0) == ["B"])
        #expect(asked.map(\.1) == [hook])
        #expect(asked.map(\.2) == [.peerWorktreeCreate])
    }

    @Test func aWorktreeCreatedWithoutItsSessionIsOfferedForRetry() {
        let (links, client, peer, repo) = startedClientWithPeerRepo()
        client.beginNewSession(peer: peer, repo: repo)
        links.receive(.worktreeList(worktrees: [worktreeOption("w1", projectId: "p")]), from: "B")
        client.createNewWorktreeSession(base: "main", branch: "feature/x", agentId: "claude", modelId: nil, effortId: nil)
        links.sent.removeAll()

        let message = "Worktree created, but the session could not be created."
        links.receive(.worktreeSessionCreationFailed(stage: .session, message: message, worktreeId: "w2"), from: "B")

        #expect(client.newSession?.phase == .failed(message))
        #expect(client.newSession?.recoveredWorktreeId == "w2")
        #expect(links.sent(to: "B") == [.listWorktrees])
    }

    @Test(arguments: [
        ("main", "feature/x", true),
        ("gone", "feature/x", false),   // the peer only accepts a base it lists
        ("main", "", false),
        ("main", "bad name", false),
    ] as [(String, String, Bool)])
    func aNewPeerWorktreeNeedsAListedBaseAndAValidBranch(base: String, branch: String, allowed: Bool) {
        let branches = NativePeerNewSession.Branches.loaded(names: ["dev", "main"], preferredBase: "main")
        #expect(NativePeerNewSession.canCreateWorktree(base: base, branch: branch, branches: branches) == allowed)
        #expect(!NativePeerNewSession.canCreateWorktree(base: base, branch: branch, branches: .failed("no git")))
    }

    @Test func repliesForACancelledSheetAreIgnored() {
        let (links, client, peer, repo) = startedClientWithPeerRepo()
        client.beginNewSession(peer: peer, repo: repo)
        client.cancelNewSession()
        client.beginNewSession(peer: peer, repo: repo)
        // Answers the first sheet's request; the second's is sent next.
        links.receive(.worktreeList(worktrees: [worktreeOption("w1", projectId: "p")]), from: "B")
        #expect(client.newSession?.worktrees == nil)
        links.receive(.worktreeList(worktrees: [worktreeOption("w1", projectId: "p")]), from: "B")
        #expect(client.newSession?.worktrees?.map(\.id) == ["w1"])
    }

    @Test func newSessionSheetRecoversWhenThePeerComesBack() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        var peerState = "online"
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: peerState)]
        })
        client.start()
        links.receive(.sessionList(sessions: [projectRow("s")]), from: "B")
        let peer = client.snapshot.groups[0]
        client.beginNewSession(peer: peer, repo: peer.repos(ordering: .lastUpdateDesc)[0])

        peerState = "offline"
        links.offline("B")
        client.refresh()
        #expect(client.newSession?.phase == .failed(NativePeerSessions.peerUnavailableMessage))

        peerState = "online"
        links.sent.removeAll()
        links.online("B", name: "Mac B")
        client.refresh()
        #expect(client.newSession?.phase == .editing)
        #expect(links.sent(to: "B").contains(.listWorktrees))
        #expect(links.sent(to: "B").contains(.listAgents))
    }

    @Test func aCreateInterruptedByThePeerGoingOfflineCanBeRetried() {
        let links = FakeLinks()
        links.online("B", name: "Mac B")
        let federation = FederatedSessionsProvider(links: links)
        var peerState = "online"
        let client = NativePeerSessions(federation: federation, peers: {
            [.init(serverId: "B", name: "Mac B", state: peerState)]
        })
        client.start()
        links.receive(.sessionList(sessions: [projectRow("s")]), from: "B")
        let peer = client.snapshot.groups[0]
        client.beginNewSession(peer: peer, repo: peer.repos(ordering: .lastUpdateDesc)[0])
        client.createNewSession(worktreeId: "w1", agentId: "claude", modelId: nil, effortId: nil)
        #expect(client.newSession?.phase == .creating)

        peerState = "offline"
        links.offline("B")
        client.refresh()
        #expect(client.newSession?.phase == .failed(NativePeerSessions.peerUnavailableMessage))

        peerState = "online"
        links.online("B", name: "Mac B")
        client.refresh()
        #expect(client.newSession?.phase == .editing)
    }

    /// `nil` leaves the peer selection entirely, the way picking a local
    /// worktree does.
    @Test(arguments: ["B:s", nil] as [String?])
    func aCreatedSessionDoesNotStealSelectionAfterTheUserNavigates(to destination: String?) {
        let (links, client, peer, repo) = startedClientWithPeerRepo()
        client.beginNewSession(peer: peer, repo: repo)
        client.createNewSession(worktreeId: "w1", agentId: "claude", modelId: nil, effortId: nil)
        links.receive(.sessionCreated(session: projectRow("new")), from: "B")
        if let destination { client.select(destination) } else { client.clearSelection() }
        links.receive(.sessionList(sessions: [projectRow("new"), projectRow("s")]), from: "B")
        #expect(client.selectedSessionId == destination)
    }
}

/// What a follower heard, by reference so a follow's handler can append to it.
@MainActor
private final class Heard {
    var versions: [String?] = []
}
