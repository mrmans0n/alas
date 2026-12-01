import Testing
import Foundation
@testable import Alas

@MainActor
struct FederatedSessionsProviderTests {
    @MainActor
    final class FakeLinks: FederatedPeerLinks {
        var sessionCarryingPeers: [FederatedPeerInfo] = []
        var onFederationEvent: (@MainActor (FederatedPeerLinkEvent) -> Void)?
        var sent: [(serverId: String, message: RemoteClientMessage)] = []
        func sendToPeer(_ message: RemoteClientMessage, serverId: String) {
            guard sessionCarryingPeers.contains(where: { $0.serverId == serverId }) else { return }
            sent.append((serverId, message))
        }
        func goOnline(_ serverId: String, name: String) {
            sessionCarryingPeers.append(FederatedPeerInfo(serverId: serverId, name: name))
            onFederationEvent?(.availabilityChanged(serverId: serverId))
        }
        func goOffline(_ serverId: String) {
            sessionCarryingPeers.removeAll { $0.serverId == serverId }
            onFederationEvent?(.availabilityChanged(serverId: serverId))
        }
        func receive(_ message: RemoteServerMessage, from serverId: String) {
            onFederationEvent?(.message(serverId: serverId, message))
        }
        func sent(to serverId: String) -> [RemoteClientMessage] { sent.filter { $0.serverId == serverId }.map(\.message) }
        var olderPeers: Set<String> = []
        func peerSupports(_ capability: String, serverId: String) -> Bool { !olderPeers.contains(serverId) }
    }

    @MainActor
    final class Client {
        var received: [RemoteServerMessage] = []
        var listRefreshes = 0
        private(set) var downstream: FederatedDownstream!
        init() {
            downstream = FederatedDownstream(
                send: { [weak self] in self?.received.append($0) },
                sessionListChanged: { [weak self] in self?.listRefreshes += 1 })
        }
        /// Drops the downstream without detaching it, the way a connection
        /// torn down by `RemoteServer.stop()` can. The client itself stays
        /// around so the test can still see what it did or did not receive.
        func loseDownstream() { downstream = nil }
    }

    private func row(_ id: String, serverId: String? = nil, detail: RemoteSessionDetail? = nil) -> RemoteSessionSummary {
        RemoteSessionSummary(id: id, title: "T \(id)", agentId: "claude", status: "idle", canDrive: false,
                             serverId: serverId, serverName: serverId.map { "Name \($0)" }, detail: detail)
    }

    @Test func aPeerComingOnlineIsAskedForItsSessionsAndItsRowsAreTaggedAndNamespaced() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        #expect(links.sent(to: "srv-b") == [.listSessions, .listProjects])
        let detail = RemoteSessionDetail(model: "Opus", contextPercent: 40, preview: "hi", previewKind: .reply)
        links.receive(.sessionList(sessions: [row("s1", detail: detail), row("s2")]), from: "srv-b")
        let rows = provider.peerSessionSummaries
        #expect(rows.map(\.id) == ["srv-b:s1", "srv-b:s2"])
        #expect(rows.first?.detail == detail)
        #expect(rows.allSatisfy { $0.serverId == "srv-b" && $0.serverName == "Mac B" })
        #expect(rows.first?.title == "T s1")
        #expect(client.listRefreshes == 1)
    }

    @Test func rowsAPeerItselfForwardedAreNeverReExported() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        links.goOnline("srv-b", name: "Mac B")
        links.receive(.sessionList(sessions: [row("s1"), row("srv-c:s9", serverId: "srv-c")]), from: "srv-b")
        #expect(provider.peerSessionSummaries.map(\.id) == ["srv-b:s1"])
    }

    @Test func anUnchangedPeerListDoesNotRefreshDownstreams() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.receive(.sessionList(sessions: [row("s1")]), from: "srv-b")
        links.receive(.sessionList(sessions: [row("s1")]), from: "srv-b")
        #expect(client.listRefreshes == 1)
    }
    @Test func listSessionsFromAClientIsForwardedToEveryPeerAndStillHandledLocally() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.goOnline("srv-c", name: "Mac C")
        links.sent.removeAll()
        #expect(provider.route(.listSessions, from: client.downstream) == false)
        #expect(links.sent(to: "srv-b") == [.listSessions, .listProjects])
        #expect(links.sent(to: "srv-c") == [.listSessions, .listProjects])
    }

    @Test func subscribeIsForwardedWithTheLocalIdAndRepliesComeBackNamespaced() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        #expect(provider.route(.subscribe(sessionId: "srv-b:s1"), from: client.downstream))
        #expect(links.sent(to: "srv-b").contains(.subscribe(sessionId: "s1")))
        links.receive(.transcriptDelta(sessionId: "s1", streamingState: "idle", canDrive: true, upserts: [], epoch: 0, revision: 1),
                      from: "srv-b")
        #expect(client.received == [
            .transcriptDelta(sessionId: "srv-b:s1", streamingState: "idle", canDrive: true, upserts: [], epoch: 0, revision: 1)
        ])
    }

    @Test func framesForASessionNobodySubscribedToAreDropped() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.receive(.stopPending(sessionId: "s1"), from: "srv-b")
        links.receive(.worktreeList(worktrees: []), from: "srv-b")
        #expect(client.received.isEmpty)
    }

    @Test func localAndUnknownIdsAreNotRouted() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        #expect(provider.route(.subscribe(sessionId: "s1"), from: client.downstream) == false)
        #expect(provider.route(.subscribe(sessionId: "srv-z:s1"), from: client.downstream) == false)
        #expect(provider.route(.createSession(worktreeId: "w", agentId: "a"), from: client.downstream) == false)
        #expect(links.sent(to: "srv-b") == [.listSessions, .listProjects])
    }

    @Test func driveVerbsAreForwardedVerbatimApartFromTheId() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.sent.removeAll()
        let prompt = RemoteClientMessage.sendPrompt(sessionId: "srv-b:s1", text: "go", attachments: [], intent: "steer")
        #expect(provider.route(prompt, from: client.downstream))
        #expect(provider.route(.stop(sessionId: "srv-b:s1"), from: client.downstream))
        #expect(provider.route(.fetchOlder(sessionId: "srv-b:s1", beforeIndex: 4, limit: 20), from: client.downstream))
        #expect(links.sent(to: "srv-b") == [
            .sendPrompt(sessionId: "s1", text: "go", attachments: [], intent: "steer"),
            .stop(sessionId: "s1"),
            .fetchOlder(sessionId: "s1", beforeIndex: 4, limit: 20),
        ])
    }

    @Test func aVisualAidAnswerReachesThePeerAndItsRejectionComesBack() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: client.downstream)
        links.sent.removeAll()
        let answer = RemoteClientMessage.visualAidResponse(
            sessionId: "srv-b:s1", visualId: "V", action: "answer", selectedOptionIds: ["a"], note: nil, requestId: "r-1")
        #expect(provider.route(answer, from: client.downstream))
        #expect(links.sent(to: "srv-b") == [
            .visualAidResponse(sessionId: "s1", visualId: "V", action: "answer", selectedOptionIds: ["a"], note: nil, requestId: "r-1")
        ])
        links.receive(.visualAidRejected(sessionId: "s1", visualId: "V", reason: "notWriter", requestId: "r-1"), from: "srv-b")
        #expect(client.received == [.visualAidRejected(sessionId: "srv-b:s1", visualId: "V", reason: "notWriter", requestId: "r-1")])
    }

    /// The client subscribes to the side session by the id it's given, so
    /// that id carries the peer's namespace, and Keep names it without.
    @Test func aSideQuestionsSideSessionComesBackUnderThePeersNamespace() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: client.downstream)
        links.sent.removeAll()
        #expect(provider.route(.askSideQuestion(sessionId: "srv-b:s1", question: "why?", requestId: "r"), from: client.downstream))
        links.receive(.sideQuestionStarted(sessionId: "s1", requestId: "r", sideSessionId: "side"), from: "srv-b")
        #expect(provider.route(.keepSideQuestion(sessionId: "srv-b:s1", requestId: "r", sideSessionId: "srv-b:side"),
                               from: client.downstream))
        links.receive(.sideQuestionKept(sessionId: "s1", requestId: "r", sideSessionId: "side"), from: "srv-b")
        #expect(links.sent(to: "srv-b") == [
            .askSideQuestion(sessionId: "s1", question: "why?", requestId: "r"),
            .keepSideQuestion(sessionId: "s1", requestId: "r", sideSessionId: "side"),
        ])
        #expect(client.received == [
            .sideQuestionStarted(sessionId: "srv-b:s1", requestId: "r", sideSessionId: "srv-b:side"),
            .sideQuestionKept(sessionId: "srv-b:s1", requestId: "r", sideSessionId: "srv-b:side"),
        ])
    }

    @Test func tabActionRepliesReachEachUnsubscribedRequesterInOrder() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let second = Client()
        provider.attach(first.downstream)
        provider.attach(second.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.sent.removeAll()
        #expect(provider.route(.openSessionTab(sessionId: "srv-b:s1"), from: first.downstream))
        #expect(provider.route(.closeSessionTab(sessionId: "srv-b:s1"), from: second.downstream))
        #expect(links.sent(to: "srv-b") == [.openSessionTab(sessionId: "s1"), .closeSessionTab(sessionId: "s1")])
        links.receive(.sessionTabActionSucceeded(sessionId: "s1"), from: "srv-b")
        links.receive(.sessionTabActionFailed(sessionId: "s1", message: "gone"), from: "srv-b")
        links.receive(.sessionTabActionFailed(sessionId: "s1", message: "unasked"), from: "srv-b")
        #expect(first.received == [.sessionTabActionSucceeded(sessionId: "srv-b:s1")])
        #expect(second.received == [.sessionTabActionFailed(sessionId: "srv-b:s1", message: "gone")])
    }

    @Test func aRestoredQueueEditReachesEveryUnsubscribedAskerOnlyOnce() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let second = Client()
        provider.attach(first.downstream)
        provider.attach(second.downstream)
        links.goOnline("srv-b", name: "Mac B")
        // The peer answers one of these and silently refuses the other,
        // without saying which.
        _ = provider.route(.queueEdit(sessionId: "srv-b:s1", itemId: "i"), from: first.downstream)
        _ = provider.route(.queueEdit(sessionId: "srv-b:s1", itemId: "i"), from: second.downstream)
        let restored = RemoteServerMessage.queueEditRestored(sessionId: "s1", itemId: "i", text: "edit me")
        links.receive(restored, from: "srv-b")
        links.receive(restored, from: "srv-b")
        let routed = RemoteServerMessage.queueEditRestored(sessionId: "srv-b:s1", itemId: "i", text: "edit me")
        #expect(first.received == [routed])
        #expect(second.received == [routed])
    }

    @Test func unansweredQueueEditsAreForgottenPastTheLimit() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        // The peer never answers an edit it refuses, so these stay unanswered.
        // Spread over sessions: the bound must not be per session.
        for n in 0...FederatedSessionsProvider.queueEditRequesterLimit {
            _ = provider.route(.queueEdit(sessionId: "srv-b:s\(n)", itemId: "i"), from: client.downstream)
        }
        links.receive(.queueEditRestored(sessionId: "s0", itemId: "i", text: "oldest"), from: "srv-b")
        links.receive(.queueEditRestored(sessionId: "s1", itemId: "i", text: "kept"), from: "srv-b")
        #expect(client.received == [.queueEditRestored(sessionId: "srv-b:s1", itemId: "i", text: "kept")])
    }

    /// An adapter install reaches a peer that serves it, with the peer's
    /// own session id; an older peer, which can't decode it, gets nothing.
    @Test(arguments: [false, true])
    func anAdapterInstallReachesOnlyAPeerThatServesIt(olderPeer: Bool) {
        let links = FakeLinks()
        if olderPeer { links.olderPeers = ["srv-b"] }
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.sent.removeAll()
        #expect(provider.route(.installAdapter(sessionId: "srv-b:s1"), from: client.downstream))
        #expect(links.sent(to: "srv-b") == (olderPeer ? [] : [.installAdapter(sessionId: "s1")]))
    }

    /// An artifact read reaches a peer that serves it, with the peer's own
    /// session id; an older peer, which would drop it, is answered here.
    @Test(arguments: [false, true])
    func anArtifactReadReachesOnlyAPeerThatServesIt(olderPeer: Bool) {
        let links = FakeLinks()
        if olderPeer { links.olderPeers = ["srv-b"] }
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.sent.removeAll()
        #expect(provider.route(.readArtifact(sessionId: "srv-b:s1", path: "a.md", version: 2), from: client.downstream))
        #expect(links.sent(to: "srv-b") == (olderPeer ? [] : [.readArtifact(sessionId: "s1", path: "a.md", version: 2)]))
        #expect(client.received == (olderPeer ? [.artifactUnavailable(
            sessionId: "srv-b:s1", path: "a.md", version: 2, reason: .unreadable, byteSize: nil)] : []))
    }

    @Test func tabActionsForAPeerWithoutTheCapabilityFailWithoutBeingSent() {
        let links = FakeLinks()
        links.olderPeers = ["srv-b"]
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.sent.removeAll()
        #expect(provider.route(.openSessionTab(sessionId: "srv-b:s1"), from: client.downstream))
        #expect(links.sent(to: "srv-b").isEmpty)
        guard case .sessionTabActionFailed(let id, _) = client.received.first else {
            Issue.record("expected sessionTabActionFailed, got \(client.received)")
            return
        }
        #expect(id == "srv-b:s1")
    }

    @Test func twoClientsShareOneUpstreamSubscriptionAndBothGetFrames() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let one = Client()
        let two = Client()
        provider.attach(one.downstream)
        provider.attach(two.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.sent.removeAll()
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: one.downstream)
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: two.downstream)
        // Each downstream subscribe re-asks upstream so the newcomer gets a
        // fresh snapshot; the peer answers a re-subscribe with one.
        #expect(links.sent(to: "srv-b") == [.subscribe(sessionId: "s1"), .subscribe(sessionId: "s1")])
        links.receive(.stopPending(sessionId: "s1"), from: "srv-b")
        #expect(one.received == [.stopPending(sessionId: "srv-b:s1")])
        #expect(two.received == [.stopPending(sessionId: "srv-b:s1")])
        // The first to leave does not unsubscribe upstream; the last does.
        _ = provider.route(.unsubscribe(sessionId: "srv-b:s1"), from: one.downstream)
        #expect(!links.sent(to: "srv-b").contains(.unsubscribe(sessionId: "s1")))
        links.receive(.stopPending(sessionId: "s1"), from: "srv-b")
        #expect(one.received.count == 1)
        #expect(two.received.count == 2)
        provider.detach(two.downstream)
        #expect(links.sent(to: "srv-b").contains(.unsubscribe(sessionId: "s1")))
    }

    @Test(arguments: [
        (
            RemoteClientMessage.listChanges(sessionId: "srv-b:s1", comparisonMode: .auto),
            RemoteClientMessage.listChanges(sessionId: "srv-b:s1", comparisonMode: .branchUpstream),
            RemoteServerMessage.changeList(sessionId: "s1", comparisonRef: "main", metricsAvailable: true,
                files: [], staged: [], unstaged: [], commits: [], truncated: false)
        ),
        (
            RemoteClientMessage.listCommitFiles(sessionId: "srv-b:s1", sha: "abc1234"),
            RemoteClientMessage.listCommitFiles(sessionId: "srv-b:s1", sha: "abc1234"),
            RemoteServerMessage.commitFiles(sessionId: "s1", sha: "abc1234", files: [], truncated: false)
        ),
        (
            RemoteClientMessage.commitFileDiff(sessionId: "srv-b:s1", sha: "abc1234", path: "a.txt"),
            RemoteClientMessage.commitFileDiff(sessionId: "srv-b:s1", sha: "abc1234", path: "a.txt"),
            RemoteServerMessage.commitDiffFailed(sessionId: "s1", sha: "abc1234", path: "a.txt",
                reason: .binary, message: nil)
        ),
    ])
    func fileRepliesReturnOnlyToTheirRequestingDownstream(
        firstRequest: RemoteClientMessage, secondRequest: RemoteClientMessage, reply: RemoteServerMessage
    ) {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let second = Client()
        provider.attach(first.downstream)
        provider.attach(second.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: first.downstream)
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: second.downstream)
        links.sent.removeAll()
        _ = provider.route(firstRequest, from: first.downstream)
        _ = provider.route(secondRequest, from: second.downstream)
        #expect(links.sent(to: "srv-b") == [firstRequest.replacingSessionId("s1")])
        links.receive(reply, from: "srv-b")
        #expect(first.received == [reply.replacingSessionId("srv-b:s1")])
        #expect(second.received.isEmpty)
        #expect(links.sent(to: "srv-b") == [
            firstRequest.replacingSessionId("s1"), secondRequest.replacingSessionId("s1"),
        ])
        links.receive(reply, from: "srv-b")
        #expect(first.received.count == 1)
        #expect(second.received == [reply.replacingSessionId("srv-b:s1")])
    }

    @Test func aNewSubscriberReceivesActivePlanAndElicitationRequestsWithoutDuplicatingThem() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let newcomer = Client()
        provider.attach(first.downstream)
        provider.attach(newcomer.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: first.downstream)

        let plan = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "Overview",
            plan: "Do the work", todos: [], isProject: false, phases: [])
        let elicitation = RemoteElicitationPayload(
            requestId: "elicitation-1", title: "Input", message: "Provide input", mode: "form",
            fields: [], elicitationId: nil, url: nil)
        links.receive(.planRequest(sessionId: "s1", payload: plan), from: "srv-b")
        links.receive(.elicitationRequest(sessionId: "s1", payload: elicitation), from: "srv-b")

        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: newcomer.downstream)

        #expect(newcomer.received == [
            .planRequest(sessionId: "srv-b:s1", payload: plan),
            .elicitationRequest(sessionId: "srv-b:s1", payload: elicitation),
        ])
        #expect(first.received == [
            .planRequest(sessionId: "srv-b:s1", payload: plan),
            .elicitationRequest(sessionId: "srv-b:s1", payload: elicitation),
        ])
    }

    @Test func resolvedRequestsAreNotReplayedToLaterSubscribers() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let newcomer = Client()
        provider.attach(first.downstream)
        provider.attach(newcomer.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: first.downstream)
        let plan = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "Overview",
            plan: "Do the work", todos: [], isProject: false, phases: [])
        let elicitation = RemoteElicitationPayload(
            requestId: "elicitation-1", title: "Input", message: "Provide input", mode: "form",
            fields: [], elicitationId: nil, url: nil)
        links.receive(.planRequest(sessionId: "s1", payload: plan), from: "srv-b")
        links.receive(.elicitationRequest(sessionId: "s1", payload: elicitation), from: "srv-b")
        links.receive(.planResolved(sessionId: "s1", requestId: .string("plan-1")), from: "srv-b")
        links.receive(.elicitationResolved(sessionId: "s1", requestId: "elicitation-1"), from: "srv-b")

        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: newcomer.downstream)

        #expect(newcomer.received.isEmpty)
    }

    @Test func aClosedSessionDoesNotReplayItsPendingRequests() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let newcomer = Client()
        provider.attach(first.downstream)
        provider.attach(newcomer.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: first.downstream)
        let plan = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "Overview",
            plan: "Do the work", todos: [], isProject: false, phases: [])
        links.receive(.planRequest(sessionId: "s1", payload: plan), from: "srv-b")
        links.receive(.sessionClosed(sessionId: "s1"), from: "srv-b")

        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: newcomer.downstream)

        #expect(newcomer.received.isEmpty)
    }

    @Test func aPeerGoingOfflineDoesNotReplayItsOldPendingRequestsAfterReturning() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let newcomer = Client()
        provider.attach(first.downstream)
        provider.attach(newcomer.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: first.downstream)
        let plan = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "Overview",
            plan: "Do the work", todos: [], isProject: false, phases: [])
        links.receive(.planRequest(sessionId: "s1", payload: plan), from: "srv-b")
        links.goOffline("srv-b")
        links.goOnline("srv-b", name: "Mac B")

        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: newcomer.downstream)

        #expect(newcomer.received.isEmpty)
    }

    @Test func aLastUnsubscribeClearsPendingRequestsUntilThePeerReemitsThem() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let first = Client()
        let newcomer = Client()
        provider.attach(first.downstream)
        provider.attach(newcomer.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: first.downstream)
        let plan = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "Overview",
            plan: "Do the work", todos: [], isProject: false, phases: [])
        let request = RemoteServerMessage.planRequest(sessionId: "srv-b:s1", payload: plan)
        links.receive(.planRequest(sessionId: "s1", payload: plan), from: "srv-b")
        _ = provider.route(.unsubscribe(sessionId: "srv-b:s1"), from: first.downstream)

        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: newcomer.downstream)
        #expect(newcomer.received.isEmpty)
        links.receive(.planRequest(sessionId: "s1", payload: plan), from: "srv-b")

        #expect(newcomer.received == [request])
    }

    @Test func aPeerGoingOfflineClosesItsSessionsAndDropsItsRows() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.receive(.sessionList(sessions: [row("s1")]), from: "srv-b")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: client.downstream)
        let refreshesBefore = client.listRefreshes
        links.goOffline("srv-b")
        #expect(client.received.contains(.sessionClosed(sessionId: "srv-b:s1")))
        #expect(provider.peerSessionSummaries.isEmpty)
        #expect(client.listRefreshes == refreshesBefore + 1)
        // Nothing further is forwarded for a peer that is gone, and its id
        // no longer parses as federated.
        links.receive(.stopPending(sessionId: "s1"), from: "srv-b")
        #expect(!client.received.contains(.stopPending(sessionId: "srv-b:s1")))
        #expect(provider.route(.subscribe(sessionId: "srv-b:s1"), from: client.downstream) == false)
    }

    @Test func sessionClosedFromThePeerForgetsTheSubscription() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: client.downstream)
        links.receive(.sessionClosed(sessionId: "s1"), from: "srv-b")
        #expect(client.received == [.sessionClosed(sessionId: "srv-b:s1")])
        links.sent.removeAll()
        provider.detach(client.downstream)
        #expect(links.sent.isEmpty)   // nothing left to unsubscribe
    }

    @Test func aDownstreamThatGoesAwayWithoutDetachingIsForgottenOnTheNextFrame() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: client.downstream)
        links.sent.removeAll()
        client.loseDownstream()
        links.receive(.stopPending(sessionId: "s1"), from: "srv-b")
        // Nothing is delivered for a client that is gone, and its
        // subscription is released upstream.
        #expect(client.received.isEmpty)
        #expect(links.sent(to: "srv-b") == [.unsubscribe(sessionId: "s1")])
    }

    @Test func aDownstreamThatGoesAwayWithoutDetachingLeavesSurvivingSubscriptionsAlone() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let survivor = Client()
        let lost = Client()
        provider.attach(survivor.downstream)
        provider.attach(lost.downstream)
        links.goOnline("srv-b", name: "Mac B")
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: survivor.downstream)
        _ = provider.route(.subscribe(sessionId: "srv-b:s1"), from: lost.downstream)
        links.sent.removeAll()
        lost.loseDownstream()
        links.receive(.stopPending(sessionId: "s1"), from: "srv-b")
        #expect(survivor.received == [.stopPending(sessionId: "srv-b:s1")])
        #expect(!links.sent(to: "srv-b").contains(.unsubscribe(sessionId: "s1")))
        // The survivor leaving is still what ends the upstream subscription:
        // the lost downstream no longer holds the set open.
        provider.detach(survivor.downstream)
        #expect(links.sent(to: "srv-b").contains(.unsubscribe(sessionId: "s1")))
    }

    @Test func downstreamsLostAcrossServerRestartsDoNotAccumulate() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        links.goOnline("srv-b", name: "Mac B")
        // One leaked downstream per restart; the provider outlives them all.
        var clients: [Client] = []
        for index in 0..<5 {
            let client = Client()
            provider.attach(client.downstream)
            _ = provider.route(.subscribe(sessionId: "srv-b:s\(index)"), from: client.downstream)
            clients.append(client)
        }
        links.sent.removeAll()
        for client in clients { client.loseDownstream() }
        // A single read clears all of them, releasing each subscription once.
        links.receive(.stopPending(sessionId: "s0"), from: "srv-b")
        #expect(clients.allSatisfy { $0.received.isEmpty })
        let sent = links.sent(to: "srv-b")
        #expect(sent.count == 5)
        for index in 0..<5 { #expect(sent.contains(.unsubscribe(sessionId: "s\(index)"))) }
    }

    @Test func availabilityCallbackFiresOnEveryReconciliationIncludingNonCarryingTransitions() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        var fired = 0
        provider.onPeerAvailabilityChanged = { fired += 1 }
        links.goOnline("srv-b", name: "Mac B")
        #expect(fired == 1)
        links.goOffline("srv-b")
        #expect(fired == 2)
        // A peer that never carries sessions (e.g. mid-handshake, or a
        // record that failed verification) still has a place in `hello`'s
        // `peers` list, so a transition among its own non-carrying states
        // — invisible to `sessionCarryingPeers`, which only ever reports
        // "srv-c" once it's online AND verified — must still refresh it.
        // `RemotePeerManager` itself never re-signals an unchanged state
        // (`RemotePeerConnection.setState` guards on it), so this is a
        // realistic, non-redundant sequence of distinct transitions, not a
        // repeat of the same one.
        links.onFederationEvent?(.availabilityChanged(serverId: "srv-c"))
        #expect(fired == 3)
        links.onFederationEvent?(.availabilityChanged(serverId: "srv-c"))
        #expect(fired == 4)
    }

    @Test func unscopedRequestsAreAnsweredInOrderToTheirOwnRequester() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let a = Client(), b = Client()
        provider.attach(a.downstream)
        provider.attach(b.downstream)
        links.goOnline("srv-b", name: "Mac B")
        links.sent.removeAll()
        var aReplies: [RemoteServerMessage] = [], bReplies: [RemoteServerMessage] = []
        #expect(provider.request(.listAgents, toPeer: "srv-b", from: a.downstream) { aReplies.append($0) })
        #expect(provider.request(.listAgents, toPeer: "srv-b", from: b.downstream) { bReplies.append($0) })
        #expect(links.sent(to: "srv-b") == [.listAgents])

        let first = [RemoteAgentOption(id: "claude", name: "Claude", isDefault: true)]
        links.receive(.agentList(agents: first), from: "srv-b")
        #expect(aReplies == [.agentList(agents: first)])
        #expect(bReplies.isEmpty)
        #expect(links.sent(to: "srv-b") == [.listAgents, .listAgents])

        links.receive(.agentList(agents: []), from: "srv-b")
        #expect(bReplies == [.agentList(agents: [])])
        #expect(a.received.isEmpty && b.received.isEmpty)
    }

    @Test func aCreatedSessionComesBackNamespacedUnderItsPeer() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        var replies: [RemoteServerMessage] = []
        #expect(provider.request(.createSession(worktreeId: "w1", agentId: "claude", modelId: "opus"),
                                 toPeer: "srv-b", from: client.downstream) { replies.append($0) })
        #expect(links.sent(to: "srv-b").last == .createSession(worktreeId: "w1", agentId: "claude", modelId: "opus"))

        links.receive(.sessionCreated(session: row("s9")), from: "srv-b")

        guard case .sessionCreated(let summary) = replies.first else {
            Issue.record("expected sessionCreated, got \(replies)")
            return
        }
        #expect(summary.id == "srv-b:s9")
        #expect(summary.serverId == "srv-b")
        #expect(summary.serverName == "Mac B")
    }

    @Test func aPeerGoingOfflineFailsPendingCreatesAndRefusesNewRequests() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let client = Client()
        provider.attach(client.downstream)
        links.goOnline("srv-b", name: "Mac B")
        var created: [RemoteServerMessage] = [], listed: [RemoteServerMessage] = []
        _ = provider.request(.createSession(worktreeId: "w1", agentId: "claude"),
                             toPeer: "srv-b", from: client.downstream) { created.append($0) }
        _ = provider.request(.createWorktreeSession(projectId: "p", base: "main", branch: "b", agentId: "claude"),
                             toPeer: "srv-b", from: client.downstream) { created.append($0) }
        _ = provider.request(.listWorktrees, toPeer: "srv-b", from: client.downstream) { listed.append($0) }

        links.goOffline("srv-b")

        // Each kind queues separately, so the two fail in either order.
        #expect(created.count == 2)
        #expect(created.contains(.createSessionFailed(message: "Peer is unavailable.")))
        #expect(created.contains(
            .worktreeSessionCreationFailed(stage: .worktree, message: "Peer is unavailable.", worktreeId: nil)))
        #expect(listed.isEmpty)
        #expect(!provider.request(.listAgents, toPeer: "srv-b", from: client.downstream) { _ in })
        // A late reply after reconnecting has no requester left.
        links.goOnline("srv-b", name: "Mac B")
        links.receive(.worktreeList(worktrees: []), from: "srv-b")
        #expect(listed.isEmpty)
    }

    @Test func aDetachedRequesterDoesNotStealTheNextReply() {
        let links = FakeLinks()
        let provider = FederatedSessionsProvider(links: links)
        let a = Client(), b = Client()
        provider.attach(a.downstream)
        provider.attach(b.downstream)
        links.goOnline("srv-b", name: "Mac B")
        var aReplies: [RemoteServerMessage] = [], bReplies: [RemoteServerMessage] = []
        _ = provider.request(.listWorktrees, toPeer: "srv-b", from: a.downstream) { aReplies.append($0) }
        _ = provider.request(.listWorktrees, toPeer: "srv-b", from: b.downstream) { bReplies.append($0) }

        provider.detach(a.downstream)
        links.receive(.worktreeList(worktrees: []), from: "srv-b")   // answers a's in-flight request
        #expect(aReplies.isEmpty && bReplies.isEmpty)
        links.receive(.worktreeList(worktrees: []), from: "srv-b")
        #expect(bReplies == [.worktreeList(worktrees: [])])
    }
}
