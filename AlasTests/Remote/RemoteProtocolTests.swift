import Testing
import Foundation
@testable import Alas

struct RemoteProtocolTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    @Test func peerConsoleMessagesRoundTripAndStayUnscoped() throws {
        let bytes = Data([0x1B, 0x5B, 0x41, 0x00, 0xFF])
        let requests: [PeerConsoleRequest] = [
            .list,
            .attach(consoleId: "c", attachmentId: "a", scrollbackRows: 500),
            .takeControl(attachmentId: "a"),
            .releaseControl(attachmentId: "a"),
            .input(attachmentId: "a", generation: 3, sequence: 9, data: bytes),
            .resync(attachmentId: "a"),
            .detach(attachmentId: "a"),
            .terminate(consoleId: "c"),
            .resizeToViewport(attachmentId: "a", generation: 3, rows: 30, columns: 88),
        ]
        let control = PeerConsoleControl(owner: .you, generation: 3, change: .granted)
        let events: [PeerConsoleEvent] = [
            .list(consoles: [PeerConsoleSummary(
                consoleId: "c", title: "zsh", worktreeId: "w", projectId: nil,
                projectName: "alas", worktreeName: nil, rows: 40, columns: 120)]),
            .attached(attachmentId: "a", rows: 40, columns: 120, control: control),
            .snapshot(attachmentId: "a", sequence: 0, reason: .peerBackpressure, data: bytes),
            .output(attachmentId: "a", sequence: 1, data: bytes),
            .control(attachmentId: "a", control: control),
            .inputAck(attachmentId: "a", sequence: 9, accepted: false),
            .geometry(attachmentId: "a", rows: 50, columns: 132),
            .detached(attachmentId: "a", reason: .restartRequired),
            .detached(attachmentId: "a", reason: .terminated),
        ]
        for request in requests {
            let message = RemoteClientMessage.console(request)
            #expect(try roundTrip(message) == message)
            #expect(message.sessionId == nil)
        }
        for event in events {
            let message = RemoteServerMessage.console(event)
            #expect(try roundTrip(message) == message)
            #expect(message.sessionId == nil)
        }
        // Host protocol messages ride the same frames, outside any session.
        let hostRequest = RemoteClientMessage.host(HostClientMessage(id: 1, request: .listSessions))
        #expect(try roundTrip(hostRequest) == hostRequest)
        #expect(hostRequest.sessionId == nil)
        let hostReply = RemoteServerMessage.host(.response(id: 1, result: .sessions(sessions: [])))
        #expect(try roundTrip(hostReply) == hostReply)
        #expect(hostReply.sessionId == nil)
        let worktree = RemoteWorktreeSummary(
            projectName: "alas", worktreeName: "feat", branch: "feat", path: "~/alas/feat",
            metricsAvailable: false, comparisonRef: nil, commitCount: 0, changedFileCount: 0,
            addedLines: 0, deletedLines: 0, conflictCount: 0, isMain: false)
        let placed = RemoteServerMessage.console(.list(consoles: [PeerConsoleSummary(
            consoleId: "c", title: "zsh", worktreeId: "w", projectId: "p",
            projectName: "alas", worktreeName: "feat", rows: 40, columns: 120, worktree: worktree, tabIndex: 2)]))
        #expect(try roundTrip(placed) == placed)
        let olderHost = Data(#"{"type":"console","console":{"list":{"consoles":[{"consoleId":"c","title":"zsh","rows":40,"columns":120}]}}}"#.utf8)
        #expect(try JSONDecoder().decode(RemoteServerMessage.self, from: olderHost)
            == .console(.list(consoles: [PeerConsoleSummary(
                consoleId: "c", title: "zsh", worktreeId: nil, projectId: nil,
                projectName: nil, worktreeName: nil, rows: 40, columns: 120)])))
        let futureReason = Data(#"{"type":"console","console":{"detached":{"attachmentId":"a","reason":"later"}}}"#.utf8)
        #expect(try JSONDecoder().decode(RemoteServerMessage.self, from: futureReason)
            == .console(.detached(attachmentId: "a", reason: .unknown)))
    }

    @Test func helloAdvertisesPeerCapabilitiesAndHostVersion() throws {
        let advertised = RemoteServerMessage.hello(RemoteServerIdentity(serverId: "s", name: "n", hostVersion: "0.41.0"))
        guard case .hello(_, _, _, _, _, _, let capabilities, let hostVersion) = try roundTrip(advertised) else {
            Issue.record("expected hello")
            return
        }
        #expect(hostVersion == "0.41.0")
        #expect(capabilities == PeerConsoleCapability.appHost + [PeerSessionTabsCapability.v1, PeerAdapterInstallCapability.v1, PushRelayCapability.v1, HostProtocolCapability.worktreesGitPhoneV1, HostProtocolCapability.worktreesHunksPhoneV1, HostProtocolCapability.worktreesGitBrowserV1, HostProtocolCapability.shepherdsPhoneV1, HostProtocolCapability.attentionPhoneV1, HostProtocolCapability.reviewsPhoneV1, HostProtocolCapability.reviewsProviderPhoneV1, HostProtocolCapability.reviewsBrowserV1, HostProtocolCapability.reviewStatusBrowserV1, HostProtocolCapability.reviewsProviderBrowserV1, HostProtocolCapability.workspacesPhoneV1, PeerToolTerminalCapability.v1, PeerSubagentCapability.v1, PeerSideQuestionCapability.v1, HostProtocolCapability.commitMessageAgentPhoneV1] + HostProtocolCapability.served)
    }

    @Test func sessionTabAndAdapterInstallMessagesRoundTripAndKeepTheirSessionScope() throws {
        let requests: [RemoteClientMessage] = [
            .openSessionTab(sessionId: "s"), .closeSessionTab(sessionId: "s"), .installAdapter(sessionId: "s"),
        ]
        for request in requests {
            #expect(try roundTrip(request) == request)
            #expect(request.sessionId == "s")
            #expect(request.replacingSessionId("peer:s").sessionId == "peer:s")
        }
        let wire = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(RemoteClientMessage.closeSessionTab(sessionId: "s"))) as? [String: Any])
        #expect(wire["type"] as? String == "closeSessionTab")
        let succeeded = RemoteServerMessage.sessionTabActionSucceeded(sessionId: "s")
        #expect(try roundTrip(succeeded) == succeeded)
        #expect(succeeded.replacingSessionId("peer:s") == .sessionTabActionSucceeded(sessionId: "peer:s"))
        let failed = RemoteServerMessage.sessionTabActionFailed(sessionId: "s", message: "This session is archived.")
        #expect(try roundTrip(failed) == failed)
        #expect(failed.replacingSessionId("peer:s")
            == .sessionTabActionFailed(sessionId: "peer:s", message: "This session is archived."))
    }

    @Test func commitInspectionMessagesPreserveRevisionAndSessionRouting() throws {
        let requests: [RemoteClientMessage] = [
            .listCommitFiles(sessionId: "B:s", sha: "abc1234"),
            .commitFileDiff(sessionId: "B:s", sha: "abc1234", path: "src/a.txt"),
            .commitFileDiff(sessionId: "B:s", sha: "def5678", path: "src/a.txt"),
        ]
        for request in requests {
            #expect(try roundTrip(request) == request)
            let forwarded = request.replacingSessionId("s")
            #expect(forwarded.sessionId == "s")
            #expect(forwarded.replacingSessionId("B:s") == request)
        }
        #expect(Set(requests.compactMap(\.fileRequestDedupKey)).count == 3)
        let replies: [RemoteServerMessage] = [
            .changeList(sessionId: "s", comparisonRef: "main", metricsAvailable: true,
                files: [], staged: [], unstaged: [], commits: [
                    RemoteCommit(sha: String(repeating: "a", count: 40), shortSha: "aaaaaaa",
                                 subject: "change", author: "author", add: 1, del: 0),
                ], truncated: false),
            .commitFiles(sessionId: "s", sha: "abc1234", files: [], truncated: true),
            .commitFilesFailed(sessionId: "s", sha: "abc1234", reason: .gitFailed, message: nil),
            .commitDiffResult(sessionId: "s", sha: "abc1234", path: "src/a.txt", hunks: [],
                              truncated: false, metadataNote: "File renamed"),
            .commitDiffFailed(sessionId: "s", sha: "abc1234", path: "src/a.txt", reason: .binary, message: nil),
        ]
        for reply in replies {
            #expect(try roundTrip(reply) == reply)
            let forwarded = reply.replacingSessionId("B:s")
            #expect(forwarded.sessionId == "B:s")
            #expect(forwarded.replacingSessionId("s") == reply)
        }
    }

    @Test func worktreeCreationClientMessagesRoundTripAndEncodeRequiredFields() throws {
        let listProjects = RemoteClientMessage.listProjects
        #expect(try roundTrip(listProjects) == listProjects)

        let listBranches = RemoteClientMessage.listBranches(projectId: "project-1")
        #expect(try roundTrip(listBranches) == listBranches)

        let create = RemoteClientMessage.createWorktreeSession(
            projectId: "project-1", base: "origin/main", branch: "feature/remote-create", agentId: "codex")
        #expect(try roundTrip(create) == create)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(create)) as? [String: Any])
        #expect(object["type"] as? String == "createWorktreeSession")
        #expect(object["projectId"] as? String == "project-1")
        #expect(object["base"] as? String == "origin/main")
        #expect(object["branch"] as? String == "feature/remote-create")
        #expect(object["agentId"] as? String == "codex")
    }

    @Test func helloAckRoundTripsAndEncodesType() throws {
        let ack = RemoteClientMessage.helloAck(protocolVersion: 1)
        #expect(try roundTrip(ack) == ack)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ack)) as? [String: Any])
        #expect(object["type"] as? String == "helloAck")
        #expect(object["protocolVersion"] as? Int == 1)
        #expect(ack.isControl == false)
        #expect(ack.fileRequestDedupKey == nil)
        #expect(ack.isDriveOrdering == false)
        // A browser's ack carries no challenge and must not invent one:
        // an empty-but-present key would have the server sign for nothing.
        #expect(object["challenge"] == nil)
    }

    @Test func helloAckCarriesAnIdentityChallengeWhenPinned() throws {
        let ack = RemoteClientMessage.helloAck(protocolVersion: 1, challenge: "nonce-1")
        #expect(try roundTrip(ack) == ack)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ack)) as? [String: Any])
        #expect(object["challenge"] as? String == "nonce-1")
        // Older servers read no capabilities, and are sent none.
        #expect(object["capabilities"] == nil)
    }

    @Test func helloAckCarriesTheCapabilitiesThePeerServesBack() throws {
        let ack = RemoteClientMessage.helloAck(
            protocolVersion: 1, challenge: "nonce-1", capabilities: [HostProtocolCapability.delegationReverseV1])
        #expect(try roundTrip(ack) == ack)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ack)) as? [String: Any])
        #expect(object["capabilities"] as? [String] == ["host.delegation.reverse.v1"])
    }

    /// A request travels from server to client and its answer back, each in
    /// the other direction's `peerHost`.
    @Test func peerHostRoundTripsInBothDirections() throws {
        let request = RemoteServerMessage.peerHost(HostClientMessage(id: 3, request: .delegation(.outbox(after: 5))))
        #expect(try roundTrip(request) == request)
        let answer = RemoteClientMessage.peerHost(.response(id: 3, result: .subscribed))
        #expect(try roundTrip(answer) == answer)
        let requestType = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])["type"]
        let answerType = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(answer)) as? [String: Any])["type"]
        #expect(requestType as? String == "peerHost")
        #expect(answerType as? String == "peerHost")
        #expect(request.sessionId == nil && answer.sessionId == nil)
    }

    // An older peer's ack has no `challenge` key at all; it must still
    // decode rather than killing the socket.
    @Test func helloAckWithoutAChallengeDecodes() throws {
        let data = Data(#"{"type":"helloAck","protocolVersion":1}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteClientMessage.self, from: data)
        #expect(decoded == .helloAck(protocolVersion: 1, challenge: nil))
    }

    @Test func fileInspectionRequestsCarryComparisonModeAndBaseAndDecodeOlderPayloads() throws {
        let listChanges = RemoteClientMessage.listChanges(
            sessionId: "s1",
            comparisonMode: .branchUpstream,
            base: "origin/release"
        )
        let fileDiff = RemoteClientMessage.fileDiff(
            sessionId: "s1",
            path: "Sources/App.swift",
            stage: nil,
            comparisonMode: .manual,
            base: "origin/release"
        )
        let listFiles = RemoteClientMessage.listFiles(
            sessionId: "s1",
            path: nil,
            comparisonMode: .branchUpstream,
            includeIgnored: true,
            base: "origin/release"
        )

        #expect(try roundTrip(listChanges) == listChanges)
        #expect(try roundTrip(fileDiff) == fileDiff)
        #expect(try roundTrip(listFiles) == listFiles)

        let oldListChanges = try JSONDecoder().decode(
            RemoteClientMessage.self,
            from: Data(#"{"type":"listChanges","sessionId":"s1"}"#.utf8)
        )
        let oldFileDiff = try JSONDecoder().decode(
            RemoteClientMessage.self,
            from: Data(#"{"type":"fileDiff","sessionId":"s1","path":"Sources/App.swift"}"#.utf8)
        )
        let oldListFiles = try JSONDecoder().decode(
            RemoteClientMessage.self,
            from: Data(#"{"type":"listFiles","sessionId":"s1"}"#.utf8)
        )
        #expect(oldListChanges == .listChanges(sessionId: "s1", comparisonMode: nil))
        #expect(oldFileDiff == .fileDiff(
            sessionId: "s1",
            path: "Sources/App.swift",
            stage: nil,
            comparisonMode: nil
        ))
        #expect(oldListFiles == .listFiles(sessionId: "s1", path: nil, comparisonMode: nil))
    }

    @Test func identityProofRoundTripsAndEncodesItsFields() throws {
        let proof = RemoteServerMessage.identityProof(challenge: "nonce-1", publicKey: "pk", signature: "sig")
        #expect(try roundTrip(proof) == proof)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(proof)) as? [String: Any])
        #expect(object["type"] as? String == "identityProof")
        #expect(object["challenge"] as? String == "nonce-1")
        #expect(object["publicKey"] as? String == "pk")
        #expect(object["signature"] as? String == "sig")
    }

    @Test func worktreeCreationServerMessagesRoundTripAndEncodeRequiredFields() throws {
        let projects = [RemoteProjectOption(id: "project-1", name: "alas")]
        #expect(try roundTrip(RemoteServerMessage.projectList(projects: projects)) == .projectList(projects: projects))

        let branchList = RemoteServerMessage.branchList(
            projectId: "project-1", branches: ["main", "develop"], preferredBase: "main")
        #expect(try roundTrip(branchList) == branchList)

        let branchFailure = RemoteServerMessage.branchListFailed(
            projectId: "project-1", message: "Could not load branches.")
        #expect(try roundTrip(branchFailure) == branchFailure)

        let session = RemoteSessionSummary(id: "s1", title: "New", agentId: "codex", status: "idle", canDrive: true)
        let created = RemoteServerMessage.worktreeSessionCreated(session: session)
        #expect(try roundTrip(created) == created)

        let failure = RemoteServerMessage.worktreeSessionCreationFailed(
            stage: .session,
            message: "Worktree created, but the session could not be created.",
            worktreeId: "/tmp/alas-feature")
        #expect(try roundTrip(failure) == failure)

        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(failure)) as? [String: Any])
        #expect(object["type"] as? String == "worktreeSessionCreationFailed")
        #expect(object["stage"] as? String == "session")
        #expect(object["message"] as? String == "Worktree created, but the session could not be created.")
        #expect(object["worktreeId"] as? String == "/tmp/alas-feature")
    }

    @Test func worktreeCreationMessagesRejectMissingRequiredFields() throws {
        let invalidClientPayloads = [
            #"{"type":"listBranches"}"#,
            #"{"type":"createWorktreeSession","base":"main","branch":"feature","agentId":"codex"}"#,
            #"{"type":"createWorktreeSession","projectId":"p","branch":"feature","agentId":"codex"}"#,
            #"{"type":"createWorktreeSession","projectId":"p","base":"main","agentId":"codex"}"#,
            #"{"type":"createWorktreeSession","projectId":"p","base":"main","branch":"feature"}"#,
        ]
        for payload in invalidClientPayloads {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(RemoteClientMessage.self, from: Data(payload.utf8))
            }
        }

        let invalidServerPayloads = [
            #"{"type":"branchList","branches":[],"preferredBase":"main"}"#,
            #"{"type":"branchListFailed","message":"failed"}"#,
            #"{"type":"worktreeSessionCreationFailed","message":"failed"}"#,
            #"{"type":"worktreeSessionCreationFailed","message":"failed","stage":"invalid"}"#,
        ]
        for payload in invalidServerPayloads {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(RemoteServerMessage.self, from: Data(payload.utf8))
            }
        }

        for stage in [RemoteWorktreeSessionCreationStage.worktree, .session] {
            let withoutWorktreeId = try #require(
                try? JSONDecoder().decode(
                    RemoteServerMessage.self,
                    from: Data(#"{"type":"worktreeSessionCreationFailed","message":"failed","stage":"\#(stage.rawValue)"}"#.utf8)
                )
            )
            #expect(
                withoutWorktreeId == .worktreeSessionCreationFailed(
                    stage: stage, message: "failed", worktreeId: nil)
            )
            #expect(try roundTrip(withoutWorktreeId) == withoutWorktreeId)
        }
    }

    /// Older clients send no `repoHook`; newer ones send consent and hear
    /// back the hook to approve.
    @Test func worktreeCreationCarriesRepoHookConsent() throws {
        let legacy = #"{"type":"createWorktreeSession","projectId":"p","base":"main","branch":"b","agentId":"a"}"#
        #expect(try JSONDecoder().decode(RemoteClientMessage.self, from: Data(legacy.utf8))
            == .createWorktreeSession(projectId: "p", base: "main", branch: "b", agentId: "a", repoHook: nil))

        let approve = RemoteClientMessage.createWorktreeSession(
            projectId: "p", base: "main", branch: "b", agentId: "a", repoHook: .approve(hash: "h"))
        #expect(try roundTrip(approve) == approve)
        let needsApproval = RemoteServerMessage.worktreeSessionNeedsRepoHookApproval(
            hook: PeerRepoHook(event: .worktreeCreate, text: "make\n", hash: "h"))
        #expect(try roundTrip(needsApproval) == needsApproval)
    }

    @Test func worktreeCreationClientMessagesAreNotControlOrDriveOrdered() {
        let messages: [RemoteClientMessage] = [
            .listProjects,
            .listBranches(projectId: "project-1"),
            .createWorktreeSession(projectId: "project-1", base: "main", branch: "feature", agentId: "codex"),
        ]
        for message in messages {
            #expect(!message.isControl)
            #expect(!message.isDriveOrdering)
        }
    }

    @Test func clientMessageDecodesSubscribe() throws {
        let json = #"{"type":"subscribe","sessionId":"s1"}"#.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        #expect(msg == .subscribe(sessionId: "s1"))
    }

    @Test func clientMessageDecodesPermissionDecision() throws {
        let json = #"{"type":"permissionDecision","sessionId":"s1","requestId":7,"optionId":"allow_once","persistScope":"session"}"#.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        #expect(msg == .permissionDecision(sessionId: "s1", requestId: 7, optionId: "allow_once", persistScope: "session"))
    }

    @Test func clientMessageDecodesMissingPersistScope() throws {
        let json = #"{"type":"permissionDecision","sessionId":"s1","requestId":3,"optionId":"reject_once"}"#.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        #expect(msg == .permissionDecision(sessionId: "s1", requestId: 3, optionId: "reject_once", persistScope: nil))
    }

    @Test func clientMessageThrowsOnUnknownType() {
        let json = #"{"type":"bogus"}"#.data(using: .utf8)!
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        }
    }

    @Test func serverMessageThrowsOnUnknownType() {
        let json = #"{"type":"bogus"}"#.data(using: .utf8)!
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(RemoteServerMessage.self, from: json)
        }
    }

    @Test(arguments: [false, true])
    func backgroundCancellationRoundTripsAndOlderFramesDefaultToFalse(delta: Bool) throws {
        let snap = RemoteServerMessage.transcriptSnapshot(
            sessionId: "s1",
            streamingState: "streaming",
            canDrive: false,
            messages: [RemoteWireMessage(stableId: "m0", kind: "agent", text: "hi", json: nil, index: 0)],
            firstIndex: 0,
            totalCount: 1,
            epoch: 0,
            revision: 0,
            hasCancellableBackgroundWork: true
        )
        let message = delta ? RemoteServerMessage.transcriptDelta(
            sessionId: "s1", streamingState: "idle", canDrive: true, upserts: [],
            epoch: 0, revision: 0, hasCancellableBackgroundWork: true) : snap
        #expect(try roundTrip(message) == message)
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        fields.removeValue(forKey: "hasCancellableBackgroundWork")
        let legacy = try JSONDecoder().decode(RemoteServerMessage.self, from: JSONSerialization.data(withJSONObject: fields))
        let encodedLegacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        #expect(encodedLegacy["hasCancellableBackgroundWork"] as? Bool == false)
    }

    @Test(arguments: [
        nil,
        "",
        "Plain transcript content.",
        String(repeating: "\"\\/", count: 128),
        String(repeating: (0..<32).map { String(UnicodeScalar($0)!) }.joined(), count: 16),
        String(repeating: "é漢字e\u{301}\u{1d11e}\u{2028}\u{2029}", count: 64),
    ] as [String?], [Int.min, 0, Int.max])
    func wireMessageTransportByteCountBoundsEncoding(content: String?, index: Int) throws {
        let row = RemoteWireMessage(
            stableId: content ?? "m0",
            kind: content ?? "agent",
            text: content,
            json: content,
            index: index,
            images: content.map { [.init(uri: $0, name: $0), .init(uri: $0, name: nil)] }
        )
        let encoded = try JSONEncoder().encode(row)
        #expect(row.transportByteCount >= encoded.count)
    }

    @Test(arguments: [
        RemoteWireMessage(stableId: "m3", kind: "agent", text: "A complete reply.", json: nil, index: 3),
        RemoteWireMessage(stableId: "m4", kind: "toolCall", text: nil, json: #"{"name":"bash","output":"done"}"#, index: 4),
        RemoteWireMessage(stableId: "m5", kind: "plan", text: "A plan.", json: #"{"entries":[]}"#, index: 5),
    ])
    func wireMessageAtTransportBudgetRetainsAllContent(row: RemoteWireMessage) throws {
        let budget = row.transportByteCount
        let bounded = row.boundedForTransport(maximumBytes: budget)
        #expect(bounded.message == row)
        #expect(bounded.byteCount >= (try JSONEncoder().encode(bounded.message)).count)
        #expect(bounded.byteCount <= budget)
    }

    @Test(arguments: [
        RemoteWireMessage(
            stableId: "large-text", kind: "agent",
            text: String(repeating: "x", count: 8192), json: nil, index: 42
        ),
        RemoteWireMessage(
            stableId: "escaped-text", kind: "user",
            text: String(repeating: "\u{0}", count: 512), json: nil, index: 43
        ),
        RemoteWireMessage(
            stableId: "large-card", kind: "user", text: "Ship it.", json: nil, index: 46,
            card: #"{"title":""# + String(repeating: "x", count: 8192) + #""}"#
        ),
        RemoteWireMessage(
            stableId: "large-tool", kind: "toolCall", text: nil,
            json: #"{"output":""# + String(repeating: "x", count: 8192) + #""}"#, index: 44
        ),
        RemoteWireMessage(
            stableId: "large-edit", kind: "fileEdit", text: "A file edit.",
            json: #"{"diff":""# + String(repeating: "x", count: 8192) + #""}"#, index: 45
        ),
    ])
    func oversizedWireMessageBecomesVisibleNoticeAtSamePosition(row: RemoteWireMessage) throws {
        let budget = 1024
        #expect(try JSONEncoder().encode(row).count > budget)

        let bounded = row.boundedForTransport(maximumBytes: budget)
        let encoded = try JSONEncoder().encode(bounded.message)
        let decoded = try JSONDecoder().decode(RemoteWireMessage.self, from: encoded)
        #expect(encoded.count <= bounded.byteCount)
        #expect(bounded.byteCount <= budget)
        #expect(decoded.stableId == row.stableId)
        #expect(decoded.index == row.index)
        #expect(decoded.kind == "systemNotice")
        #expect(decoded.json == nil)
        let notice = try #require(decoded.text)
        #expect(notice.contains(row.kind))
    }

    @Test func sessionListRoundTrips() throws {
        let list = RemoteServerMessage.sessionList(sessions: [
            RemoteSessionSummary(id: "s1", title: "Build feature", agentId: "claude", status: "streaming", canDrive: false)
        ])
        #expect(try roundTrip(list) == list)
    }

    @Test func sessionSummaryRoundTripsWithoutWorktreePayload() throws {
        let summary = RemoteSessionSummary(
            id: "s1",
            title: "Build feature",
            agentId: "claude",
            status: "idle",
            canDrive: true,
            isActive: false
        )
        #expect(try roundTrip(summary) == summary)
    }

    @Test func sessionSummaryRoundTripsWithWorktreePayload() throws {
        let summary = RemoteSessionSummary(
            id: "s1",
            title: "Build feature",
            agentId: "claude",
            status: "streaming",
            canDrive: false,
            tabIndex: 3,
            projectId: "project-1",
            worktreeId: "worktree-1",
            updatedAt: 123,
            worktree: RemoteWorktreeSummary(
                projectName: "alas",
                worktreeName: "nacho-improve-remote-sessions",
                branch: "nacho/improve-remote-sessions",
                path: "/tmp/alas",
                metricsAvailable: true,
                comparisonRef: "origin/main",
                commitCount: 3,
                changedFileCount: 7,
                addedLines: 184,
                deletedLines: 39,
                conflictCount: 0
            )
        )
        #expect(try roundTrip(summary) == summary)
    }

    @Test func sessionSummaryDecodesLegacyPayloadWithoutProjectOrActivity() throws {
        let summary = try JSONDecoder().decode(
            RemoteSessionSummary.self,
            from: Data(#"{"id":"s1","title":"Legacy","agentId":"claude","status":"idle","canDrive":true}"#.utf8)
        )

        #expect(summary.projectId == nil)
        #expect(summary.worktreeId == nil)
        #expect(summary.updatedAt == 0)
    }

    @Test func worktreeOptionRoundTrips() throws {
        let option = RemoteWorktreeOption(
            id: "wt1",
            projectName: "alas",
            worktreeName: "feature-a",
            branch: "nacho/feature-a",
            path: "/tmp/alas-feature-a",
            metricsAvailable: true,
            comparisonRef: "origin/main",
            commitCount: 2,
            changedFileCount: 3,
            addedLines: 10,
            deletedLines: 4,
            conflictCount: 1
        )
        #expect(try roundTrip(option) == option)
    }

    @Test func agentOptionRoundTrips() throws {
        let option = RemoteAgentOption(id: "claude", name: "Claude", isDefault: true)
        #expect(try roundTrip(option) == option)
    }

    @Test func clientCreationMessagesRoundTrip() throws {
        #expect(try roundTrip(RemoteClientMessage.listWorktrees) == .listWorktrees)
        #expect(try roundTrip(RemoteClientMessage.listAgents) == .listAgents)
        #expect(
            try roundTrip(RemoteClientMessage.createSession(worktreeId: "wt1", agentId: "claude"))
                == .createSession(worktreeId: "wt1", agentId: "claude")
        )
    }

    @Test func clientCreationMessagesDecode() throws {
        let worktrees = try JSONDecoder().decode(
            RemoteClientMessage.self,
            from: Data(#"{"type":"listWorktrees"}"#.utf8)
        )
        #expect(worktrees == .listWorktrees)

        let agents = try JSONDecoder().decode(
            RemoteClientMessage.self,
            from: Data(#"{"type":"listAgents"}"#.utf8)
        )
        #expect(agents == .listAgents)

        let create = try JSONDecoder().decode(
            RemoteClientMessage.self,
            from: Data(#"{"type":"createSession","worktreeId":"wt1","agentId":"claude"}"#.utf8)
        )
        #expect(create == .createSession(worktreeId: "wt1", agentId: "claude"))
    }

    @Test func serverCreationMessagesRoundTrip() throws {
        let worktree = RemoteWorktreeOption(
            id: "wt1",
            projectName: "alas",
            worktreeName: "feature-a",
            branch: "nacho/feature-a",
            path: "/tmp/alas-feature-a",
            metricsAvailable: false,
            comparisonRef: nil,
            commitCount: 0,
            changedFileCount: 0,
            addedLines: 0,
            deletedLines: 0,
            conflictCount: 0
        )
        let agent = RemoteAgentOption(id: "claude", name: "Claude", isDefault: true)
        let session = RemoteSessionSummary(
            id: "s1",
            title: "New session",
            agentId: "claude",
            status: "idle",
            canDrive: true
        )

        #expect(try roundTrip(RemoteServerMessage.worktreeList(worktrees: [worktree])) == .worktreeList(worktrees: [worktree]))
        #expect(try roundTrip(RemoteServerMessage.agentList(agents: [agent])) == .agentList(agents: [agent]))
        #expect(try roundTrip(RemoteServerMessage.sessionCreated(session: session)) == .sessionCreated(session: session))
        #expect(try roundTrip(RemoteServerMessage.createSessionFailed(message: "Could not create session.")) == .createSessionFailed(message: "Could not create session."))
    }

    @Test func sessionSummaryDecodesLegacyPayloadWithoutWorktree() throws {
        let json = #"{"id":"s1","title":"T","agentId":"codex","status":"idle","canDrive":false}"#
        let decoded = try JSONDecoder().decode(RemoteSessionSummary.self, from: Data(json.utf8))
        #expect(decoded == RemoteSessionSummary(id: "s1", title: "T", agentId: "codex", status: "idle", canDrive: false))
        #expect(decoded.isActive)
        #expect(decoded.tabIndex == nil)
    }

    @Test func sessionSummaryDecodesInactivePayload() throws {
        let json = #"{"id":"s1","title":"T","agentId":"codex","status":"idle","canDrive":false,"isActive":false}"#
        let decoded = try JSONDecoder().decode(RemoteSessionSummary.self, from: Data(json.utf8))
        #expect(decoded == RemoteSessionSummary(id: "s1", title: "T", agentId: "codex", status: "idle", canDrive: false, isActive: false))
    }

    @Test func transcriptDeltaRoundTrips() throws {
        let delta = RemoteServerMessage.transcriptDelta(
            sessionId: "s1",
            streamingState: "idle",
            canDrive: false,
            upserts: [RemoteWireMessage(stableId: "m1", kind: "toolCall", text: nil, json: #"{"name":"bash"}"#, index: 1)],
            epoch: 0,
            revision: 0
        )
        #expect(try roundTrip(delta) == delta)
    }

    @Test func permissionRequestRoundTrips() throws {
        let req = RemoteServerMessage.permissionRequest(
            sessionId: "s1",
            payload: RemotePermissionPayload(
                requestId: 9,
                toolName: "bash",
                options: [
                    RemotePermissionOption(optionId: "allow_once", name: "Allow", kind: "allow_once"),
                    RemotePermissionOption(optionId: "reject_once", name: "Deny", kind: "reject_once")
                ]))
        #expect(try roundTrip(req) == req)
    }

    @Test func permissionRequestWithPresentationRoundTrips() throws {
        let req = RemoteServerMessage.permissionRequest(
            sessionId: "s1",
            payload: RemotePermissionPayload(
                requestId: 9,
                toolName: "bash",
                options: [
                    RemotePermissionOption(optionId: "allow_once", name: "Allow", kind: "allow_once",
                        description: "Run this command one time"),
                    RemotePermissionOption(optionId: "reject_once", name: "Deny", kind: "reject_once")
                ],
                title: "Run command?",
                reason: "Reason: needs shell access",
                defaultToNo: true,
                mcpServerName: "github",
                commandSummary: "swift build"))
        #expect(try roundTrip(req) == req)
    }

    @Test func permissionRequestDecodesLegacyPayloadWithoutDefaultToNo() throws {
        // An older peer/protocol-v1 Alas instance that predates defaultToNo
        // entirely (RemotePeerConnection can bridge mixed versions) omits
        // the key rather than sending it false. Missing must not throw.
        let json = """
        {"type":"permissionRequest","sessionId":"s1","payload":{
            "requestId":9,"toolName":"bash",
            "options":[{"optionId":"allow_once","name":"Allow","kind":"allow_once"}]
        }}
        """.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteServerMessage.self, from: json)
        guard case .permissionRequest(_, let payload) = msg else {
            Issue.record("expected a permissionRequest message")
            return
        }
        #expect(payload.defaultToNo == false)
        #expect(payload.title == nil)
    }

    @Test func permissionResolvedRoundTrips() throws {
        let resolved = RemoteServerMessage.permissionResolved(sessionId: "s1", requestId: 9)
        #expect(try roundTrip(resolved) == resolved)
    }

    @Test func visualAidResponseRoundTrips() throws {
        let answer = RemoteClientMessage.visualAidResponse(
            sessionId: "s1", visualId: "V", action: "answer", selectedOptionIds: ["a", "b"], note: "hi")
        #expect(try roundTrip(answer) == answer)
        let dismiss = RemoteClientMessage.visualAidResponse(
            sessionId: "s1", visualId: "V", action: "dismiss", selectedOptionIds: [], note: nil)
        #expect(try roundTrip(dismiss) == dismiss)
    }

    @Test func visualAidRequestIdRoundTripsAndOldJSONDecodes() throws {
        let response = RemoteClientMessage.visualAidResponse(
            sessionId: "s1", visualId: "V", action: "dismiss", selectedOptionIds: [], note: nil, requestId: "r-1")
        #expect(try roundTrip(response) == response)
        let rejected = RemoteServerMessage.visualAidRejected(sessionId: "s1", visualId: "V", reason: "failed", requestId: "r-1")
        #expect(try roundTrip(rejected) == rejected)

        let plain = try JSONEncoder().encode(RemoteServerMessage.visualAidRejected(sessionId: "s1", visualId: "V", reason: "failed"))
        #expect(!String(decoding: plain, as: UTF8.self).contains("requestId"))
        let old = #"{"type":"visualAidRejected","sessionId":"s1","visualId":"V","reason":"failed"}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(RemoteServerMessage.self, from: old)
            == .visualAidRejected(sessionId: "s1", visualId: "V", reason: "failed", requestId: nil))
    }

    @Test func visualAidResponseDecodesWithOptionalFieldsAbsent() throws {
        let json = #"{"type":"visualAidResponse","sessionId":"s1","visualId":"V","action":"dismiss"}"#.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        #expect(msg == .visualAidResponse(sessionId: "s1", visualId: "V", action: "dismiss", selectedOptionIds: [], note: nil))
    }

    @Test func visualAidRejectedRoundTrips() throws {
        let rejected = RemoteServerMessage.visualAidRejected(sessionId: "s1", visualId: "V", reason: "notWriter")
        #expect(try roundTrip(rejected) == rejected)
    }

    @Test(arguments: [nil, "Codex needs sign-in before it can continue."] as [String?])
    func promptRejectedRoundTrips(reason: String?) throws {
        let rejected = RemoteServerMessage.promptRejected(sessionId: "s1", reason: reason)
        #expect(try roundTrip(rejected) == rejected)
    }

    @Test func questionRequestRoundTrips() throws {
        let req = RemoteServerMessage.questionRequest(
            sessionId: "s1",
            payload: RemoteQuestionPayload(
                requestId: 4,
                title: "Pick one",
                questions: [
                    RemoteQuestion(
                        id: "q1",
                        prompt: "Which approach?",
                        options: [
                            RemoteQuestionOption(id: "o1", label: "A"),
                            RemoteQuestionOption(id: "o2", label: "B"),
                        ],
                        allowMultiple: false)
                ]))
        #expect(try roundTrip(req) == req)
    }

    @Test func questionResolvedRoundTrips() throws {
        let resolved = RemoteServerMessage.questionResolved(sessionId: "s1", requestId: 4)
        #expect(try roundTrip(resolved) == resolved)
    }

    @Test func clientMessageDecodesQuestionAnswer() throws {
        let json = #"{"type":"questionAnswer","sessionId":"s1","requestId":4,"answers":[{"questionId":"q1","selectedOptionIds":["o1","o2"]}]}"#.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        #expect(msg == .questionAnswer(
            sessionId: "s1",
            requestId: 4,
            answers: [RemoteQuestionAnswer(questionId: "q1", selectedOptionIds: ["o1", "o2"])]))
    }

    @Test func questionAnswerRoundTrips() throws {
        let msg = RemoteClientMessage.questionAnswer(
            sessionId: "s1",
            requestId: 4,
            answers: [RemoteQuestionAnswer(questionId: "q1", selectedOptionIds: ["o1"])])
        #expect(try roundTrip(msg) == msg)
    }

    @Test func elicitationMessagesRoundTrip() throws {
        let payload = RemoteElicitationPayload(
            requestId: UUID().uuidString,
            title: "Configure",
            message: "Choose a strategy",
            mode: "form",
            fields: [
                .init(
                    key: "strategy",
                    type: "string",
                    title: "Strategy",
                    description: nil,
                    required: true,
                    minLength: nil,
                    maxLength: nil,
                    minimum: nil,
                    maximum: nil,
                    minItems: nil,
                    maxItems: nil,
                    format: nil,
                    pattern: nil,
                    isSecret: true,
                    options: [.init(value: "safe", title: "Safe", description: nil)],
                    defaultValue: .string("safe")
                )
            ],
            elicitationId: nil,
            url: nil
        )
        let request = RemoteServerMessage.elicitationRequest(sessionId: "s1", payload: payload)
        #expect(try roundTrip(request) == request)
        #expect(try roundTrip(RemoteServerMessage.elicitationResolved(
            sessionId: "s1",
            requestId: payload.requestId
        )) == .elicitationResolved(sessionId: "s1", requestId: payload.requestId))

        let response = RemoteClientMessage.elicitationResponse(
            sessionId: "s1",
            requestId: payload.requestId,
            action: "accept",
            content: ["strategy": .string("safe")]
        )
        #expect(try roundTrip(response) == response)
    }

    @Test func elicitationFieldWithoutSecretFlagDecodesForOlderPeers() throws {
        let json = #"{"key":"name","type":"string","title":"Name","required":true,"options":[]}"#.data(using: .utf8)!
        let field = try JSONDecoder().decode(RemoteElicitationField.self, from: json)

        #expect(!field.isSecret)
    }

    @Test func clientMessageDecodesSendPrompt() throws {
        let json = #"{"type":"sendPrompt","sessionId":"s1","text":"hello"}"#.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        #expect(msg == .sendPrompt(sessionId: "s1", text: "hello", attachments: [], intent: "auto"))
    }

    @Test func clientMessageDecodesTakeOverAndStop() throws {
        let t = try JSONDecoder().decode(RemoteClientMessage.self, from: #"{"type":"takeOver","sessionId":"s1"}"#.data(using: .utf8)!)
        #expect(t == .takeOver(sessionId: "s1"))
        let s = try JSONDecoder().decode(RemoteClientMessage.self, from: #"{"type":"stop","sessionId":"s1"}"#.data(using: .utf8)!)
        #expect(s == .stop(sessionId: "s1"))
    }

    @Test func sessionSummaryCarriesCanDrive() throws {
        let list = RemoteServerMessage.sessionList(sessions: [
            RemoteSessionSummary(id: "s1", title: "T", agentId: "claude", status: "idle", canDrive: true)
        ])
        let data = try JSONEncoder().encode(list)
        #expect(try JSONDecoder().decode(RemoteServerMessage.self, from: data) == list)
    }

    @Test func snapshotCarriesCanDrive() throws {
        let snap = RemoteServerMessage.transcriptSnapshot(
            sessionId: "s1", streamingState: "idle", canDrive: true, messages: [],
            firstIndex: 0, totalCount: 0, epoch: 0, revision: 0)
        let data = try JSONEncoder().encode(snap)
        #expect(try JSONDecoder().decode(RemoteServerMessage.self, from: data) == snap)
    }

    @Test func clientDriveVerbsRoundTrip() throws {
        #expect(try roundTrip(RemoteClientMessage.takeOver(sessionId: "s1")) == .takeOver(sessionId: "s1"))
        #expect(try roundTrip(RemoteClientMessage.sendPrompt(sessionId: "s1", text: "hello", attachments: [], intent: "auto")) == .sendPrompt(sessionId: "s1", text: "hello", attachments: [], intent: "auto"))
        #expect(try roundTrip(RemoteClientMessage.stop(sessionId: "s1")) == .stop(sessionId: "s1"))
    }

    @Test func sessionConfigRoundTrips() throws {
        let cfg = RemoteServerMessage.sessionConfig(.init(
            sessionId: "s1",
            models: [.init(id: "opus", name: "Opus"), .init(id: "sonnet", name: "Sonnet")],
            modes: [.init(id: "ask", name: "Ask")],
            currentModel: "opus", currentMode: "ask",
            autoRunEnabled: true, acceptsImages: true))
        #expect(try roundTrip(cfg) == cfg)
    }

    @Test func sessionConfigWithChipsRoundTrips() throws {
        let chip = RemoteChip(source: "config", configId: "effort",
                              options: [.init(id: "high", name: "High", description: nil, kind: nil)],
                              currentId: "high")
        var config = RemoteSessionConfig(sessionId: "s1", models: [], modes: [], currentModel: nil,
                                         currentMode: nil, autoRunEnabled: false, acceptsImages: true)
        config.chips = RemoteChipState(
            model: RemoteChip(source: "model", configId: nil,
                              options: [.init(id: "opus", name: "Opus", description: "Big", kind: nil)],
                              currentId: "opus"),
            thinking: chip,
            mode: RemoteChip(source: "mode", configId: nil,
                             options: [.init(id: "yolo", name: "YOLO", description: nil, kind: "full_access")],
                             currentId: "yolo"),
            parameters: [.init(id: "fast", label: "Fast", presentation: "fastMode", chip: chip)],
            booleans: [.init(id: "web", name: "Web search", value: true)],
            autoRun: "supported")
        config.supportsSteering = true
        config.availableCommands = [.init(command: "/review", description: "Review the diff", hint: "branch")]
        config.usage = RemoteUsage(
            modelName: "Opus", context: .init(used: 1_000, size: 200_000, costAmount: 0.25, costCurrency: "USD"),
            lastTurn: [.init(label: "opus", tokens: 900)], cumulative: [.init(label: "Total", tokens: 4_000)])
        config.supportsQueueReorder = true
        config.agentIssue = RemoteAgentIssue(kind: "needsAuth", message: "Codex needs sign-in before it can continue.")
        let message = RemoteServerMessage.sessionConfig(config)
        #expect(try roundTrip(message) == message)
    }

    @Test func sessionConfigFromOlderHostDecodesWithoutChips() throws {
        let json = #"{"type":"sessionConfig","sessionId":"s1","models":[],"modes":[],"autoRunEnabled":false,"acceptsImages":false}"#
        guard case .sessionConfig(let config) = try JSONDecoder().decode(RemoteServerMessage.self, from: Data(json.utf8))
        else { Issue.record("not a sessionConfig")
        return }
        #expect(config.chips == nil)
        #expect(config.supportsSteering == nil)
    }

    /// A future-shaped optional field degrades to nil instead of dropping
    /// the whole frame, which would take the chips down with it.
    @Test(arguments: [
        #""chips":{"model":"nonsense"}"#,
        #""availableCommands":"nonsense""#,
        #""usage":{"context":"nonsense"}"#,
        #""supportsQueueReorder":"yes""#,
        #""agentIssue":{"kind":1}"#,
    ])
    func sessionConfigWithAMalformedOptionalFieldStillDecodes(field: String) throws {
        let json = #"{"type":"sessionConfig","sessionId":"s1","models":[],"modes":[],"autoRunEnabled":false,"acceptsImages":false,"#
            + field + "}"
        guard case .sessionConfig(let config) = try JSONDecoder().decode(RemoteServerMessage.self, from: Data(json.utf8))
        else { Issue.record("not a sessionConfig")
        return }
        #expect(config.chips == nil)
        #expect(config.availableCommands == nil)
        #expect(config.usage == nil)
        #expect(config.supportsQueueReorder == nil)
        #expect(config.agentIssue == nil)
    }

    @Test(arguments: [("\"high\"", ACPConfigValue.string("high")), ("false", .boolean(false))])
    func setConfigOptionDecodesBareJSONValue(literal: String, expected: ACPConfigValue) throws {
        let json = #"{"type":"setConfigOption","sessionId":"s1","configId":"web","value":"# + literal + "}"
        #expect(try JSONDecoder().decode(RemoteClientMessage.self, from: Data(json.utf8))
            == .setConfigOption(sessionId: "s1", configId: "web", value: expected))
    }

    @Test func clientConfigVerbsDecode() throws {
        let setModel = try JSONDecoder().decode(RemoteClientMessage.self,
            from: Data(#"{"type":"setModel","sessionId":"s1","modelId":"opus"}"#.utf8))
        #expect(setModel == .setModel(sessionId: "s1", modelId: "opus"))
        let setMode = try JSONDecoder().decode(RemoteClientMessage.self,
            from: Data(#"{"type":"setMode","sessionId":"s1","modeId":"ask"}"#.utf8))
        #expect(setMode == .setMode(sessionId: "s1", modeId: "ask"))
        let setAuto = try JSONDecoder().decode(RemoteClientMessage.self,
            from: Data(#"{"type":"setAutoRun","sessionId":"s1","enabled":true}"#.utf8))
        #expect(setAuto == .setAutoRun(sessionId: "s1", enabled: true))
    }

    @Test func clientConfigVerbsRoundTrip() throws {
        // Guards against an encoder-side modelId/modeId key mixup.
        #expect(try roundTrip(RemoteClientMessage.setModel(sessionId: "s1", modelId: "opus")) == .setModel(sessionId: "s1", modelId: "opus"))
        #expect(try roundTrip(RemoteClientMessage.setMode(sessionId: "s1", modeId: "ask")) == .setMode(sessionId: "s1", modeId: "ask"))
        #expect(try roundTrip(RemoteClientMessage.setAutoRun(sessionId: "s1", enabled: true)) == .setAutoRun(sessionId: "s1", enabled: true))
        #expect(try roundTrip(RemoteClientMessage.setConfigOption(sessionId: "s1", configId: "effort", value: .string("high")))
            == .setConfigOption(sessionId: "s1", configId: "effort", value: .string("high")))
    }

    @Test func clientRenameSessionRoundTrips() throws {
        let msg = RemoteClientMessage.renameSession(sessionId: "s1", title: "Build feature")
        #expect(try roundTrip(msg) == msg)
    }

    @Test func clientRenameSessionDecodes() throws {
        let json = #"{"type":"renameSession","sessionId":"s1","title":"Build feature"}"#
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: Data(json.utf8))
        #expect(msg == .renameSession(sessionId: "s1", title: "Build feature"))
    }

    @Test func sessionRenamedRoundTrips() throws {
        let msg = RemoteServerMessage.sessionRenamed(sessionId: "s1", title: "Build feature")
        #expect(try roundTrip(msg) == msg)
    }

    @Test func sessionConfigRoundTripsWithNilCurrent() throws {
        // currentModel/currentMode nil → encodeIfPresent omits the keys; decode must still round-trip.
        let cfg = RemoteServerMessage.sessionConfig(.init(
            sessionId: "s1", models: [], modes: [],
            currentModel: nil, currentMode: nil,
            autoRunEnabled: false, acceptsImages: false))
        #expect(try roundTrip(cfg) == cfg)
    }

    @Test func sendPromptWithAttachmentsRoundTrips() throws {
        let msg = RemoteClientMessage.sendPrompt(
            sessionId: "s1",
            text: "look",
            attachments: [RemoteAttachment(name: "a.png", mimeType: "image/png", dataBase64: "AAAA")],
            intent: "auto")
        #expect(try roundTrip(msg) == msg)
    }

    @Test func mentionVerbsRoundTrip() throws {
        let mention = RemoteMention(kind: RemoteMention.file, value: "Alas/", name: "Alas", detail: nil)
        let prompt = RemoteClientMessage.sendPrompt(
            sessionId: "s1", text: "see @Alas", attachments: [], intent: "auto", mentions: [mention])
        #expect(try roundTrip(prompt) == prompt)
        #expect(try roundTrip(RemoteClientMessage.searchMentions(sessionId: "s1", query: "Al")) == .searchMentions(sessionId: "s1", query: "Al"))
        let reply = RemoteServerMessage.mentionCandidates(sessionId: "s1", query: "Al", candidates: [
            RemoteMention(kind: RemoteMention.session, value: "s2", name: "Refactor", detail: "Codex · main"),
        ])
        #expect(try JSONDecoder().decode(RemoteServerMessage.self, from: JSONEncoder().encode(reply)) == reply)
    }

    @Test func fetchOlderRoundTrips() throws {
        let msg = RemoteClientMessage.fetchOlder(sessionId: "s1", beforeIndex: 120, limit: 90)
        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(RemoteClientMessage.self, from: data)
        #expect(decoded == msg)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""type":"fetchOlder""#))
    }

    @Test func windowedSnapshotRoundTrips() throws {
        let wire = [RemoteWireMessage(stableId: "m110", kind: "agent", text: "hi", json: nil, index: 110)]
        let msg = RemoteServerMessage.transcriptSnapshot(
            sessionId: "s1", streamingState: "idle", canDrive: true,
            messages: wire, firstIndex: 110, totalCount: 200, epoch: 3, revision: 0)
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: JSONEncoder().encode(msg))
        #expect(decoded == msg)
    }

    @Test func deltaCarriesEpochAndRevision() throws {
        let msg = RemoteServerMessage.transcriptDelta(
            sessionId: "s1", streamingState: "streaming", canDrive: false,
            upserts: [], epoch: 3, revision: 7)
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: JSONEncoder().encode(msg))
        #expect(decoded == msg)
    }

    @Test func transcriptPageRoundTrips() throws {
        let wire = [RemoteWireMessage(stableId: "m20", kind: "user", text: "old", json: nil, index: 20)]
        let msg = RemoteServerMessage.transcriptPage(sessionId: "s1", epoch: 3, firstIndex: 20, messages: wire)
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: JSONEncoder().encode(msg))
        #expect(decoded == msg)
    }

    @Test func stopPendingRoundTrips() throws {
        let msg = RemoteServerMessage.stopPending(sessionId: "s1")
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: JSONEncoder().encode(msg))
        #expect(decoded == msg)
    }

    @Test(arguments: [(nil, nil), ("opus", nil), (nil, "high"), ("opus", "high")] as [(String?, String?)])
    func createSessionCarriesAnOptionalModelAndEffort(modelId: String?, effortId: String?) throws {
        let message = RemoteClientMessage.createSession(
            worktreeId: "wt1", agentId: "claude", modelId: modelId, effortId: effortId)
        #expect(try roundTrip(message) == message)
        let json = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
        #expect(json.contains("modelId") == (modelId != nil))
        #expect(json.contains("effortId") == (effortId != nil))
    }

    @Test func creationOptionsCarryOptionalMetadataAndDecodeWithoutIt() throws {
        let agent = RemoteAgentOption(id: "claude", name: "Claude", isDefault: true,
                                      models: [RemoteModelOption(id: "opus", name: "Opus")],
                                      efforts: [RemoteEffortOption(id: "high", name: "High")],
                                      unavailableProjectIds: ["ssh-project"])
        #expect(try roundTrip(agent) == agent)
        #expect(!agent.isAvailable(inProjectId: "ssh-project"))
        #expect(agent.isAvailable(inProjectId: "local-project"))
        let legacyAgent = try JSONDecoder().decode(
            RemoteAgentOption.self, from: Data(#"{"id":"claude","name":"Claude","isDefault":true}"#.utf8))
        #expect(legacyAgent.models == nil)
        #expect(legacyAgent.efforts == nil)
        #expect(legacyAgent.isAvailable(inProjectId: "ssh-project"))
        let legacyJSON = String(decoding: try JSONEncoder().encode(legacyAgent), as: UTF8.self)
        #expect(!legacyJSON.contains("models") && !legacyJSON.contains("efforts")
            && !legacyJSON.contains("unavailableProjectIds"))

        let legacyWorktree = try JSONDecoder().decode(RemoteWorktreeOption.self, from: Data(#"""
        {"id":"wt1","projectName":"alas","worktreeName":"a","branch":"b","path":"/p","metricsAvailable":false,
         "commitCount":0,"changedFileCount":0,"addedLines":0,"deletedLines":0,"conflictCount":0}
        """#.utf8))
        #expect(legacyWorktree.projectId == nil)
    }

    @Test func onlyStopIsControl() {
        #expect(RemoteClientMessage.stop(sessionId: "s").isControl)
        #expect(!RemoteClientMessage.subscribe(sessionId: "s").isControl)
        #expect(!RemoteClientMessage.takeOver(sessionId: "s").isControl)
        #expect(!RemoteClientMessage.fetchOlder(sessionId: "s", beforeIndex: 0, limit: 1).isControl)
    }

    @Test(arguments: [
        (RemoteClientMessage.queueForceSend(sessionId: "s1", itemId: "i1"),
         #"{"type":"queueForceSend","sessionId":"s1","itemId":"i1"}"#),
        (.queueRemove(sessionId: "s1", itemId: "i2"), #"{"type":"queueRemove","sessionId":"s1","itemId":"i2"}"#),
        (.queueRetry(sessionId: "s1", itemId: "i3"), #"{"type":"queueRetry","sessionId":"s1","itemId":"i3"}"#),
        (.queueEdit(sessionId: "s1", itemId: "i4"), #"{"type":"queueEdit","sessionId":"s1","itemId":"i4"}"#),
        (.queueClear(sessionId: "s1"), #"{"type":"queueClear","sessionId":"s1"}"#),
        (.queueMove(sessionId: "s1", itemId: "i5", targetItemId: "i6"),
         #"{"type":"queueMove","sessionId":"s1","itemId":"i5","targetItemId":"i6"}"#),
        (.queuePromote(sessionId: "s1", itemId: "i7"), #"{"type":"queuePromote","sessionId":"s1","itemId":"i7"}"#),
    ])
    func queueVerbsDecodeRoundTripAndAreDriveOrdering(message: RemoteClientMessage, json: String) throws {
        #expect(try JSONDecoder().decode(RemoteClientMessage.self, from: Data(json.utf8)) == message)
        #expect(try roundTrip(message) == message)
        #expect(message.isDriveOrdering)
    }

    @Test func sendPromptWithoutIntentDecodesAsAuto() throws {
        let json = #"{"type":"sendPrompt","sessionId":"s1","text":"hi"}"#.data(using: .utf8)!
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: json)
        #expect(msg == .sendPrompt(sessionId: "s1", text: "hi", attachments: [], intent: "auto"))
    }

    @Test(arguments: [
        (#"{"type":"sendPrompt","sessionId":"s1","text":"hi","intent":"steer"}"#, nil as Date?),
        (#"{"type":"sendPrompt","sessionId":"s1","text":"hi","intent":"steer","scheduledAt":1800000000000}"#,
         Date(timeIntervalSince1970: 1_800_000_000)),
    ])
    func sendPromptCarriesItsIntentAndSchedule(json: String, scheduledAt: Date?) throws {
        let msg = try JSONDecoder().decode(RemoteClientMessage.self, from: Data(json.utf8))
        #expect(msg == .sendPrompt(sessionId: "s1", text: "hi", attachments: [], intent: "steer", scheduledAt: scheduledAt))
        #expect(try roundTrip(msg) == msg)
    }

    @Test func queueStateRoundTrips() throws {
        let state = RemoteServerMessage.queueState(
            sessionId: "s1",
            items: [
                RemoteQueuedPrompt(id: "i1", text: "first", imageCount: 0, resourceCount: 0, status: "sending", lastError: nil, scheduledAt: nil),
                RemoteQueuedPrompt(id: "i2", text: "second", imageCount: 2, resourceCount: 1, status: "pending", lastError: "boom", scheduledAt: 1_800_000_000_000),
            ])
        #expect(try roundTrip(state) == state)
    }

    @Test func queueEditRestoredRoundTrips() throws {
        let restored = RemoteServerMessage.queueEditRestored(sessionId: "s1", itemId: "i1", text: "edit me")
        #expect(try roundTrip(restored) == restored)
    }

    @Test func onlySendPromptAndTakeOverAreDriveOrdering() {
        #expect(RemoteClientMessage.sendPrompt(sessionId: "s", text: "hi", attachments: [], intent: "auto").isDriveOrdering)
        #expect(RemoteClientMessage.takeOver(sessionId: "s").isDriveOrdering)
        for (action, ordering) in [("answer", true), ("dismiss", false), ("wave", false)] {
            #expect(RemoteClientMessage.visualAidResponse(
                sessionId: "s", visualId: "V", action: action, selectedOptionIds: [], note: nil).isDriveOrdering == ordering, "\(action)")
        }
        #expect(!RemoteClientMessage.subscribe(sessionId: "s").isDriveOrdering)
        #expect(!RemoteClientMessage.fetchOlder(sessionId: "s", beforeIndex: 0, limit: 1).isDriveOrdering)
        #expect(!RemoteClientMessage.stop(sessionId: "s").isDriveOrdering)
        #expect(!RemoteClientMessage.setModel(sessionId: "s", modelId: "m").isDriveOrdering)
        #expect(!RemoteClientMessage.listSessions.isDriveOrdering)
    }

    @Test func fileRequestDedupKeyCoversOnlyTheFourFileVerbs() {
        #expect(RemoteClientMessage.listChanges(sessionId: "s1").fileRequestDedupKey == "listChanges\u{0}s1")
        #expect(RemoteClientMessage.fileDiff(sessionId: "s1", path: "a.txt", stage: nil).fileRequestDedupKey == "fileDiff\u{0}s1\u{0}a.txt\u{0}")
        #expect(RemoteClientMessage.listFiles(sessionId: "s1", path: "src").fileRequestDedupKey == "listFiles\u{0}s1\u{0}src")
        #expect(RemoteClientMessage.listFiles(sessionId: "s1", path: nil).fileRequestDedupKey == "listFiles\u{0}s1\u{0}")
        #expect(RemoteClientMessage.readFile(sessionId: "s1", path: "a.txt").fileRequestDedupKey == "readFile\u{0}s1\u{0}a.txt")
        #expect(RemoteClientMessage.listSessions.fileRequestDedupKey == nil)
        #expect(RemoteClientMessage.stop(sessionId: "s1").fileRequestDedupKey == nil)
        #expect(RemoteClientMessage.sendPrompt(sessionId: "s1", text: "hi", attachments: [], intent: "auto").fileRequestDedupKey == nil)
    }

    /// Two different sessions (or two different paths within the same
    /// session) must never collide on the same key — the `\u{0}` separator
    /// is what makes "s1" + path "2/x" distinguishable from "s12" + path "x".
    @Test func fileRequestDedupKeyDoesNotCollideAcrossSessionsOrPaths() {
        #expect(
            RemoteClientMessage.fileDiff(sessionId: "s1", path: "a.txt", stage: nil).fileRequestDedupKey
                != RemoteClientMessage.fileDiff(sessionId: "s2", path: "a.txt", stage: nil).fileRequestDedupKey
        )
        #expect(
            RemoteClientMessage.listFiles(sessionId: "s1", path: "a").fileRequestDedupKey
                != RemoteClientMessage.listFiles(sessionId: "s1", path: "b").fileRequestDedupKey
        )
    }

    @Test func changesAndFilesClientMessagesRoundTripAndEncodeRequiredFields() throws {
        let listChanges = RemoteClientMessage.listChanges(sessionId: "s1")
        #expect(try roundTrip(listChanges) == listChanges)

        let fileDiff = RemoteClientMessage.fileDiff(sessionId: "s1", path: "src/main.swift", stage: nil)
        #expect(try roundTrip(fileDiff) == fileDiff)

        let listRoot = RemoteClientMessage.listFiles(sessionId: "s1", path: nil)
        #expect(try roundTrip(listRoot) == listRoot)

        let listDir = RemoteClientMessage.listFiles(sessionId: "s1", path: "src")
        #expect(try roundTrip(listDir) == listDir)

        let readFile = RemoteClientMessage.readFile(sessionId: "s1", path: "README.md")
        #expect(try roundTrip(readFile) == readFile)
        let image = RemoteClientMessage.readTranscriptImage(sessionId: "s1", path: "/tmp/shot.png")
        #expect(try roundTrip(image) == image)
        #expect(image.fileRequestDedupKey == "readTranscriptImage\u{0}s1\u{0}/tmp/shot.png")

        let object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(fileDiff)) as? [String: Any])
        #expect(object["type"] as? String == "fileDiff")
        #expect(object["sessionId"] as? String == "s1")
        #expect(object["path"] as? String == "src/main.swift")
    }

    @Test func changesAndFilesServerMessagesRoundTripAndEncodeRequiredFields() throws {
        let file = RemoteChangedFile(
            path: "src/main.swift", status: "M", add: 12, del: 3,
            conflict: nil, renameFrom: nil)
        let changeList = RemoteServerMessage.changeList(
            sessionId: "s1", comparisonRef: "origin/main", metricsAvailable: true,
            files: [file], staged: [file], unstaged: [],
            commits: [RemoteCommit(shortSha: "abc1234", subject: "Add remote changes", author: "Nacho", add: 12, del: 3)],
            truncated: true, workingTreeTruncated: false)
        #expect(try roundTrip(changeList) == changeList)

        let changeFailure = RemoteServerMessage.changeListFailed(
            sessionId: "s1", reason: .worktreeUnavailable, message: nil)
        #expect(try roundTrip(changeFailure) == changeFailure)
        for data in [nil, Data([137, 80, 78, 71])] as [Data?] {
            let image = RemoteServerMessage.transcriptImage(sessionId: "s1", path: "/tmp/shot.png", data: data)
            #expect(try roundTrip(image) == image)
        }

        let hunk = RemoteDiffHunk(
            header: "@@ -1,2 +1,3 @@", oldStart: 1, newStart: 1,
            lines: [
                RemoteDiffLine(kind: "context", text: "import Foundation", oldNumber: 1, newNumber: 1),
                RemoteDiffLine(kind: "add", text: "import Testing", oldNumber: nil, newNumber: 2),
                RemoteDiffLine(kind: "delete", text: "old", oldNumber: 3, newNumber: nil, noTrailingNewline: true)
            ])
        let diff = RemoteServerMessage.fileDiffResult(
            sessionId: "s1", path: "src/main.swift", stage: "staged", hunks: [hunk], truncated: true)
        #expect(try roundTrip(diff) == diff)
        #expect(try roundTrip(hunk) == hunk)
        #expect(try roundTrip(hunk).lines.last?.noTrailingNewline == true)
        let diffObject = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(diff)) as? [String: Any])
        #expect(diffObject["stage"] as? String == "staged")

        // Decoded leniently when the field is absent entirely (an older
        // host that hasn't been rebuilt yet), defaulting to `false` rather
        // than failing to decode.
        let legacyJSON = Data("""
        {"kind": "context", "text": "hi", "oldNumber": 1, "newNumber": 1}
        """.utf8)
        let legacyLine = try JSONDecoder().decode(RemoteDiffLine.self, from: legacyJSON)
        #expect(legacyLine.noTrailingNewline == false)

        let metadataOnlyDiff = RemoteServerMessage.fileDiffResult(
            sessionId: "s1", path: "old.swift", hunks: [], truncated: false,
            metadataNote: "Renamed from old.swift to new.swift — no content changes.")
        #expect(try roundTrip(metadataOnlyDiff) == metadataOnlyDiff)

        // Lenient decoding: an older paired host wouldn't send `metadataNote`
        // at all — must default to nil rather than failing to decode.
        let legacyDiffJSON = Data("""
        {"type": "fileDiffResult", "sessionId": "s1", "path": "a.txt", "hunks": [], "truncated": false}
        """.utf8)
        let legacyDiff = try JSONDecoder().decode(RemoteServerMessage.self, from: legacyDiffJSON)
        #expect(legacyDiff == .fileDiffResult(sessionId: "s1", path: "a.txt", hunks: [], truncated: false))

        let diffFailure = RemoteServerMessage.fileDiffFailed(
            sessionId: "s1", path: "logo.png", reason: .binary, message: nil)
        #expect(try roundTrip(diffFailure) == diffFailure)

        let node = RemoteFileNode(
            name: "src", path: "src", kind: "dir", badge: nil,
            childrenState: "notLoaded", isSubmodule: false)
        let tree = RemoteServerMessage.fileTree(sessionId: "s1", path: nil, nodes: [node], truncated: false)
        #expect(try roundTrip(tree) == tree)

        // Lenient decoding: an older paired host might not send `truncated`
        // at all — must default to `false` rather than failing to decode.
        let legacyTreeJSON = Data("""
        {"type": "fileTree", "sessionId": "s1", "nodes": []}
        """.utf8)
        let legacyTree = try JSONDecoder().decode(RemoteServerMessage.self, from: legacyTreeJSON)
        #expect(legacyTree == .fileTree(sessionId: "s1", path: nil, nodes: [], truncated: false))

        let treeFailure = RemoteServerMessage.fileTreeFailed(
            sessionId: "s1", path: "../etc", reason: .pathRejected, message: nil)
        #expect(try roundTrip(treeFailure) == treeFailure)

        let contents = RemoteServerMessage.fileContents(
            sessionId: "s1", path: "README.md", text: "# Alas\n", truncated: false)
        #expect(try roundTrip(contents) == contents)

        let unavailable = RemoteServerMessage.fileUnavailable(
            sessionId: "s1", path: "big.bin", reason: .tooLarge, byteSize: 1_500_000, message: nil)
        #expect(try roundTrip(unavailable) == unavailable)

        let object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(changeList)) as? [String: Any])
        #expect(object["type"] as? String == "changeList")
        #expect(object["comparisonRef"] as? String == "origin/main")
        #expect(object["metricsAvailable"] as? Bool == true)
        #expect(object["truncated"] as? Bool == true)
        #expect(object["workingTreeTruncated"] as? Bool == false)
    }

    @Test func unknownFileAccessReasonDecodesAsUnknown() throws {
        let json = #"{"type":"fileDiffFailed","sessionId":"s1","path":"a.txt","reason":"someFutureReason"}"#
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: Data(json.utf8))
        #expect(decoded == .fileDiffFailed(sessionId: "s1", path: "a.txt", reason: .unknown, message: nil))
    }

    @Test func readArtifactRoundTripsAndEncodesItsFields() throws {
        let request = RemoteClientMessage.readArtifact(sessionId: "s1", path: "notes/plan.md", version: 3)
        #expect(try roundTrip(request) == request)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(object["type"] as? String == "readArtifact")
        #expect(object["sessionId"] as? String == "s1")
        #expect(object["path"] as? String == "notes/plan.md")
        #expect(object["version"] as? Int == 3)
        #expect(request.fileRequestDedupKey == "readArtifact\u{0}s1\u{0}notes/plan.md\u{0}3")
    }

    @Test func artifactContentsCarryTheirBytesAsBase64() throws {
        let bytes = Data([0x3C, 0x68, 0x31, 0x3E, 0x00, 0xFF])
        let contents = RemoteServerMessage.artifactContents(
            sessionId: "s1", path: "report.html", version: 2, kind: .html, data: bytes)
        #expect(try roundTrip(contents) == contents)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(contents)) as? [String: Any])
        #expect(object["type"] as? String == "artifactContents")
        #expect(object["version"] as? Int == 2)
        #expect(object["kind"] as? String == "html")
        #expect(object["data"] as? String == bytes.base64EncodedString())
    }

    @Test(arguments: [
        (RemoteArtifactUnavailableReason.notFound, nil as Int?),
        (.tooLarge, 10_485_760),
        (.unreadable, nil),
    ])
    func artifactUnavailableRoundTripsEachReason(reason: RemoteArtifactUnavailableReason, byteSize: Int?) throws {
        let message = RemoteServerMessage.artifactUnavailable(
            sessionId: "s1", path: "big.png", version: 1, reason: reason, byteSize: byteSize)
        #expect(try roundTrip(message) == message)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        #expect(object["type"] as? String == "artifactUnavailable")
        #expect(object["reason"] as? String == reason.rawValue)
        #expect(object["byteSize"] as? Int == byteSize)
    }

    @Test func unknownArtifactUnavailableReasonDecodesAsUnreadable() throws {
        let json = #"{"type":"artifactUnavailable","sessionId":"s1","path":"a.md","version":1,"reason":"someFutureReason"}"#
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: Data(json.utf8))
        #expect(decoded == .artifactUnavailable(sessionId: "s1", path: "a.md", version: 1, reason: .unreadable, byteSize: nil))
    }

    /// The app and the headless host both serve `readArtifact`.
    @Test func everyHostAdvertisesArtifacts() {
        #expect(HostProtocolCapability.served.contains("host.artifacts.v1"))
    }

    @Test func helloRoundTripsAndEncodesIdentityFields() throws {
        let hello = RemoteServerMessage.hello(RemoteServerIdentity(serverId: "srv-1", name: "Nacho's Mac"))
        #expect(try roundTrip(hello) == hello)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any])
        #expect(object["type"] as? String == "hello")
        #expect(object["protocolVersion"] as? Int == RemoteProtocolVersion.current)
        #expect(object["serverId"] as? String == "srv-1")
        #expect(object["name"] as? String == "Nacho's Mac")
        #expect(object["hubEnabled"] as? Bool == true)
    }

    @Test func helloIgnoresLegacyHubFlag() throws {
        let data = Data(#"{"type":"hello","protocolVersion":1,"serverId":"s","name":"n","hubEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: data)
        #expect(decoded == .hello(protocolVersion: 1, serverId: "s", name: "n"))
    }

    @Test func diagnosticsSnapshotDecodesWithoutIdentityFields() throws {
        let data = Data(#"{"appName":"Alas","port":8765,"addresses":[],"usesPlainHTTP":true,"pairedDeviceCount":0}"#.utf8)
        let snapshot = try JSONDecoder().decode(RemoteDiagnosticsSnapshot.self, from: data)
        #expect(snapshot.serverId == nil)
        #expect(snapshot.name == nil)
    }

    @Test func helloAlwaysAdvertisesFederationAndDecodesLegacyAsOff() throws {
        let on = RemoteServerMessage.hello(RemoteServerIdentity(serverId: "s", name: "n"))
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(on)) as? [String: Any])
        #expect(object["federationEnabled"] as? Bool == true)

        let legacy = Data(#"{"type":"hello","protocolVersion":1,"serverId":"s","name":"n","hubEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: legacy)
        #expect(decoded == .hello(protocolVersion: 1, serverId: "s", name: "n", federationEnabled: false))
    }

    @Test func helloCarriesPeersOnlyWhenThereAreAny() throws {
        let none = RemoteServerMessage.hello(RemoteServerIdentity(serverId: "s", name: "n"))
        let noneObject = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(none)) as? [String: Any])
        #expect(noneObject["peers"] == nil)

        let peers = [RemoteHelloPeer(serverId: "srv-b", name: "Mac B", state: "online"),
                     RemoteHelloPeer(serverId: "srv-c", name: "Mac C", state: "offline")]
        let some = RemoteServerMessage.hello(RemoteServerIdentity(serverId: "s", name: "n", peers: peers))
        #expect(try roundTrip(some) == some)
        let someObject = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(some)) as? [String: Any])
        let encodedPeers = try #require(someObject["peers"] as? [[String: Any]])
        #expect(encodedPeers.map { $0["serverId"] as? String } == ["srv-b", "srv-c"])
        #expect(encodedPeers.map { $0["state"] as? String } == ["online", "offline"])

        let legacy = Data(#"{"type":"hello","protocolVersion":1,"serverId":"s","name":"n"}"#.utf8)
        #expect(try JSONDecoder().decode(RemoteServerMessage.self, from: legacy)
                == .hello(protocolVersion: 1, serverId: "s", name: "n"))
    }

    @Test func helloCarriesTheIconBesideTheName() throws {
        let peers = [RemoteHelloPeer(serverId: "srv-b", name: "Mac B", state: "online", icon: .cloud)]
        let hello = RemoteServerMessage.hello(RemoteServerIdentity(serverId: "s", name: "n", icon: .server, peers: peers))
        #expect(try roundTrip(hello) == hello)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any])
        #expect(object["icon"] as? String == "server")
        #expect((object["peers"] as? [[String: Any]])?.first?["icon"] as? String == "cloud")
    }

    /// An older Mac sends no icon and a newer one may send an id this build
    /// lacks; neither may fail the hello.
    @Test(arguments: ["", #","icon":"toaster""#])
    func helloWithoutAKnownIconDecodesNoIcon(_ icon: String) throws {
        let json = #"{"type":"hello","protocolVersion":1,"serverId":"s","name":"n""# + icon
            + #","peers":[{"serverId":"b","name":"B","state":"online""# + icon + "}]}"
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: Data(json.utf8))
        #expect(decoded == .hello(protocolVersion: 1, serverId: "s", name: "n",
                                  peers: [RemoteHelloPeer(serverId: "b", name: "B", state: "online")]))
    }

    @Test func sessionSummaryOmitsServerFieldsWhenLocal() throws {
        let local = RemoteSessionSummary(id: "s1", title: "T", agentId: "claude", status: "idle", canDrive: true)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(local)) as? [String: Any])
        #expect(object["serverId"] == nil)
        #expect(object["serverName"] == nil)
        #expect(try roundTrip(local) == local)
    }

    @Test func sessionSummaryRoundTripsServerFieldsWhenFederated() throws {
        let federated = RemoteSessionSummary(id: "srv-b:s1", title: "T", agentId: "claude", status: "idle",
                                             canDrive: false, serverId: "srv-b", serverName: "Mac B")
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(federated)) as? [String: Any])
        #expect(object["serverId"] as? String == "srv-b")
        #expect(object["serverName"] as? String == "Mac B")
        #expect(try roundTrip(federated) == federated)
    }

    @Test func sessionSummaryDecodesWithoutServerFields() throws {
        let legacy = Data(#"{"id":"s1","title":"T","agentId":"claude","status":"idle","canDrive":true}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteSessionSummary.self, from: legacy)
        #expect(decoded.serverId == nil)
        #expect(decoded.serverName == nil)
    }

    @Test func errorOmitsSessionIdWhenUnscoped() throws {
        let unscoped = RemoteServerMessage.error(message: "m")
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(unscoped)) as? [String: Any])
        #expect(object["sessionId"] == nil)
        #expect(try roundTrip(unscoped) == unscoped)

        let legacy = Data(#"{"type":"error","message":"m"}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteServerMessage.self, from: legacy)
        #expect(decoded == .error(message: "m"))
    }

    @Test func errorRoundTripsSessionIdWhenScoped() throws {
        let scoped = RemoteServerMessage.error(message: "m", sessionId: "s1")
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(scoped)) as? [String: Any])
        #expect(object["sessionId"] as? String == "s1")
        #expect(try roundTrip(scoped) == scoped)
    }
}
