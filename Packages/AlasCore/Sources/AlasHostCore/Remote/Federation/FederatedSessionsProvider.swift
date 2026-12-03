import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents

/// One gateway's view into federation: where forwarded frames go, and how
/// to tell it the merged session list changed. A gateway creates one in its
/// init, attaches it, and detaches it in `close()`.
@MainActor
public final class FederatedDownstream {
    nonisolated public let id = UUID()
    nonisolated public let send: @MainActor (RemoteServerMessage) -> Void
    nonisolated public let sessionListChanged: @MainActor () -> Void

    public init(send: @escaping @MainActor (RemoteServerMessage) -> Void,
         sessionListChanged: @escaping @MainActor () -> Void) {
        self.send = send
        self.sessionListChanged = sessionListChanged
    }
}

/// Composes this Mac's peers' sessions into what its own remote clients see.
///
/// Sits beside the host, not in front of it: the host serves gateways its
/// own sessions, while a peer's session only ever exists here as wire frames. Each `RemoteSessionGateway` asks
/// `route(_:from:)` first; a message naming a peer session is rewritten to
/// the peer's own id and sent over that peer's link, and everything the peer
/// answers for a subscribed session comes back re-prefixed to every gateway
/// subscribed to it. The peer's own `sessionList` is cached per peer, tagged
/// with its `serverId` and name, and appended to the local list by the
/// gateway.
///
/// The id scheme (`RemoteFederatedSessionID`) never leaves this type. A
/// prefix is only honoured while that peer carries sessions, so an id for a
/// peer that is offline, unverified or forgotten falls through to local
/// handling — where the gateway reports it as closed or refuses the prompt,
/// which is the right answer for a session this Mac cannot reach.
///
/// Every session has one home Mac: writer leases, `canDrive` and permission
/// policy are evaluated there, and this Mac forwards without re-evaluating.
/// This Mac holds one device credential per peer, so its clients share that
/// one lease on the peer; the design accepts that a gateway is a trusted
/// controller.
@MainActor
public final class FederatedSessionsProvider {
    public nonisolated static let peerUnavailableMessage = "Peer is unavailable."

    /// Several phones asking at once must not turn into a burst upstream.
    public static let listRequestThrottle: TimeInterval = 2
    /// Unanswered queue edits remembered across all sessions. The peer never
    /// answers an edit it refuses, so the oldest are dropped past this.
    public static let queueEditRequesterLimit = 32

    /// Fired whenever any peer's link state or advertised record may have
    /// changed, so the server can push a fresh `hello` (its `peers` list —
    /// `RemotePeerManager.helloPeers` reports every peer's state, not only
    /// the ones carrying sessions) to connected clients. Every call is
    /// already a genuine transition: `reconcilePeers()` only runs in
    /// response to a `RemotePeerManager` signal that itself never repeats
    /// an unchanged state, so this can fire unconditionally rather than
    /// re-deriving a narrower "did the carrying set change" condition that
    /// would miss transitions among peers that were never carrying, and
    /// miss `forget` on one that never was.
    public var onPeerAvailabilityChanged: (@MainActor () -> Void)?
    /// Fired whenever `peerRows` may have changed.
    public var onPeerRowsChanged: (@MainActor () -> Void)?

    /// Holds a `FederatedDownstream` weakly. This provider does not own
    /// downstream lifetime — the `RemoteSessionGateway` that created one does,
    /// through its own strong `downstream` property — and it outlives every
    /// gateway: it hangs off `AppState.remoteFederation`, which survives each
    /// server start/stop cycle. A connection torn down without a clean
    /// `detach(_:)` must therefore not pin its downstream or its
    /// subscriptions here forever. Entries whose value has gone are pruned
    /// on the next read.
    private struct WeakDownstream {
        weak var value: FederatedDownstream?

        public init(value: FederatedDownstream? = nil) {
            self.value = value
        }
    }

    private struct PendingPeerRequests {
        var plan: RemotePlanPayload?
        var elicitation: RemoteElicitationPayload?

        var isEmpty: Bool { plan == nil && elicitation == nil }

        func messages(sessionId: String) -> [RemoteServerMessage] {
            var messages: [RemoteServerMessage] = []
            if let plan { messages.append(.planRequest(sessionId: sessionId, payload: plan)) }
            if let elicitation { messages.append(.elicitationRequest(sessionId: sessionId, payload: elicitation)) }
            return messages
        }

        public init(plan: RemotePlanPayload? = nil, elicitation: RemoteElicitationPayload? = nil) {
            self.plan = plan
            self.elicitation = elicitation
        }
    }
    private enum ComparisonRequestKey: Hashable {
        case changes(sessionId: String)
        case diff(sessionId: String, path: String, stage: String?)
        case commitFiles(sessionId: String, sha: String)
        case commitDiff(sessionId: String, sha: String, path: String)
        case files(sessionId: String, path: String?)

        var sessionId: String {
            switch self {
            case .changes(let sessionId),
                 .diff(let sessionId, _, _),
                 .commitFiles(let sessionId, _),
                 .commitDiff(let sessionId, _, _),
                 .files(let sessionId, _):
                sessionId
            }
        }
    }

    private struct PendingComparisonRequest {
        var downstreamId: UUID?
        let serverId: String
        let message: RemoteClientMessage

        public init(downstreamId: UUID? = nil, serverId: String, message: RemoteClientMessage) {
            self.downstreamId = downstreamId
            self.serverId = serverId
            self.message = message
        }
    }

    /// The unscoped requests a client can aim at one peer. Their replies carry
    /// no request id, so each kind is answered in the order it was asked.
    private enum PeerRequestKind: Hashable {
        case agents, worktrees, branches, create, createWorktree

        init?(request: RemoteClientMessage) {
            switch request {
            case .listAgents: self = .agents
            case .listWorktrees: self = .worktrees
            case .listBranches: self = .branches
            case .createSession: self = .create
            case .createWorktreeSession: self = .createWorktree
            default: return nil
            }
        }

        init?(reply: RemoteServerMessage) {
            switch reply {
            case .agentList: self = .agents
            case .worktreeList: self = .worktrees
            case .branchList, .branchListFailed: self = .branches
            case .sessionCreated, .createSessionFailed: self = .create
            case .worktreeSessionCreated, .worktreeSessionCreationFailed, .worktreeSessionNeedsRepoHookApproval:
                self = .createWorktree
            default: return nil
            }
        }
    }

    private struct PeerRequestKey: Hashable {
        let serverId: String
        let kind: PeerRequestKind

        public init(serverId: String, kind: PeerRequestKind) {
            self.serverId = serverId
            self.kind = kind
        }
    }

    private struct PendingPeerRequest {
        let downstreamId: UUID
        let message: RemoteClientMessage
        /// Nil once the requester detached; the reply is still consumed so
        /// the next requester gets its own answer.
        var reply: (@MainActor (RemoteServerMessage) -> Void)?

        public init(downstreamId: UUID, message: RemoteClientMessage, reply: (@MainActor (RemoteServerMessage) -> Void)? = nil) {
            self.downstreamId = downstreamId
            self.message = message
            self.reply = reply
        }
    }

    private let links: FederatedPeerLinks
    private var downstreams: [UUID: WeakDownstream] = [:]
    /// Peers that carry sessions right now, by `serverId`.
    private var activePeers: [String: FederatedPeerInfo] = [:]
    /// Each active peer's last list, already loop-guarded, tagged and namespaced.
    /// A peer is absent until its first list arrives, and once it goes away.
    public private(set) var peerRows: [String: [RemoteSessionSummary]] = [:]
    /// The peer's complete project inventory, independent of session activity.
    public private(set) var peerProjects: [String: [RemoteProjectOption]] = [:]
    /// Namespaced session id → downstreams that asked for it.
    private var subscribers: [String: Set<UUID>] = [:]
    /// Active prompt requests received while at least one downstream was subscribed.
    /// A new downstream needs these independently of the upstream gateway's
    /// per-connection request de-duplication.
    private var pendingRequests: [String: PendingPeerRequests] = [:]
    /// Namespaced session id → downstreams waiting on a tab action, oldest
    /// first. The peer answers each action exactly once, in order, so each
    /// reply goes to the head; the asker need not be subscribed. A detached
    /// requester stays as nil so the next reply still lines up.
    private var tabActionRequesters: [String: [UUID?]] = [:]
    /// Downstreams that asked to edit a queue item, oldest first. The
    /// restored text goes back to the asker even after it unsubscribed, or
    /// the dequeued prompt would be lost. The peer stays silent for an item
    /// it no longer has, so replies are matched by session and item: an
    /// unanswered request can never misroute a later reply.
    private var queueEditRequesters: [(sessionId: String, itemId: String, downstreamId: UUID)] = []
    /// Comparison-sensitive replies do not carry a request id. Serialize
    /// equivalent requests and return each reply only to its requester.
    private var comparisonRequests: [ComparisonRequestKey: [PendingComparisonRequest]] = [:]
    /// One queue per peer and kind; only the head is outstanding upstream.
    private var peerRequests: [PeerRequestKey: [PendingPeerRequest]] = [:]
    private var lastListRequestAt: Date?
    private let now: () -> Date

    public init(links: FederatedPeerLinks, now: @escaping () -> Date = { Date() }) {
        self.links = links
        self.now = now
        links.onFederationEvent = { [weak self] event in self?.handle(event) }
        reconcilePeers()
    }

    // MARK: - Downstreams

    public func attach(_ downstream: FederatedDownstream) {
        downstreams[downstream.id] = WeakDownstream(value: downstream)
        pruneDeadDownstreams()
    }

    public func detach(_ downstream: FederatedDownstream) {
        forget(downstream.id)
        pruneDeadDownstreams()
    }

    /// Forgets one downstream and everything it had asked for. The clean
    /// `detach(_:)` path and the prune path are deliberately the same code:
    /// a downstream that deallocated is a downstream that left.
    ///
    /// `removeSubscriber` only tells the peer to stop once the session has no
    /// subscriber left, so releasing a gone downstream's interest can never
    /// cancel a surviving downstream's subscription.
    private func forget(_ id: UUID) {
        downstreams[id] = nil
        for (namespaced, ids) in subscribers where ids.contains(id) {
            removeSubscriber(id, from: namespaced)
        }
        removeComparisonRequests(for: id)
        removePeerRequests(for: id)
        for (namespaced, queue) in tabActionRequesters where queue.contains(id) {
            tabActionRequesters[namespaced] = queue.map { $0 == id ? nil : $0 }
        }
        // Without its asker, a restore falls back to the session's subscribers.
        queueEditRequesters.removeAll { $0.downstreamId == id }
    }

    /// Drops entries whose downstream deallocated without detaching. Called
    /// from every site that reads
    /// `downstreams`, so a leaked entry cannot outlive one round of traffic
    /// and the map cannot grow across server restarts.
    private func pruneDeadDownstreams() {
        for (id, box) in downstreams where box.value == nil { forget(id) }
    }

    public func peerSupports(_ capability: String, serverId: String) -> Bool {
        links.peerSupports(capability, serverId: serverId)
    }

    /// Peer rows for the merged `sessionList`, grouped by peer name.
    public var peerSessionSummaries: [RemoteSessionSummary] {
        activePeers.values
            .sorted { ($0.name, $0.serverId) < ($1.name, $1.serverId) }
            .flatMap { peerRows[$0.serverId] ?? [] }
    }

    /// Routes a client message. Returns true when it was consumed here.
    public func route(_ message: RemoteClientMessage, from downstream: FederatedDownstream) -> Bool {
        if case .listSessions = message {
            // The gateway still answers from the local list plus the cache;
            // this only refreshes the cache for next time.
            requestPeerSessionLists()
            return false
        }
        guard let namespaced = message.sessionId,
              let target = RemoteFederatedSessionID.parse(namespaced, peers: Set(activePeers.keys)) else {
            return false
        }
        switch message {
        case .subscribe:
            subscribers[namespaced, default: []].insert(downstream.id)
            for pending in pendingRequests[namespaced]?.messages(sessionId: namespaced) ?? [] {
                downstream.send(pending)
            }
            // Re-asked on every downstream subscribe, even when the session
            // is already subscribed upstream: the peer answers a repeated
            // subscribe with a fresh snapshot, which is exactly what the
            // newcomer needs, and the others apply a snapshot harmlessly.
            links.sendToPeer(.subscribe(sessionId: target.sessionId), serverId: target.serverId)
        case .unsubscribe:
            removeSubscriber(downstream.id, from: namespaced)
        default:
            switch message {
            case .openSessionTab, .closeSessionTab:
                // An older peer would drop the request without a reply.
                guard links.peerSupports(PeerSessionTabsCapability.v1, serverId: target.serverId) else {
                    downstream.send(.sessionTabActionFailed(
                        sessionId: namespaced,
                        message: "\(activePeers[target.serverId]?.name ?? "This Mac") needs a newer Alas to open or close tabs."))
                    return true
                }
                tabActionRequesters[namespaced, default: []].append(downstream.id)
            case .askSideQuestion(_, _, let requestId), .keepSideQuestion(_, let requestId, _):
                // An older peer would drop the request without a reply.
                guard links.peerSupports(PeerSideQuestionCapability.v1, serverId: target.serverId) else {
                    downstream.send(.sideQuestionFailed(
                        sessionId: namespaced, requestId: requestId,
                        message: "\(activePeers[target.serverId]?.name ?? "This Mac") needs a newer Alas for side questions."))
                    return true
                }
            case .dismissSideQuestion:
                guard links.peerSupports(PeerSideQuestionCapability.v1, serverId: target.serverId) else { return true }
            case .installAdapter:
                // An older peer can't decode it; its client offers no Install.
                guard links.peerSupports(PeerAdapterInstallCapability.v1, serverId: target.serverId) else { return true }
            case .readToolTerminal(_, let terminalId):
                // An older peer can't decode it: answer as for a terminal it no longer has.
                guard links.peerSupports(PeerToolTerminalCapability.v1, serverId: target.serverId) else {
                    downstream.send(.toolTerminal(sessionId: namespaced, terminalId: terminalId, text: "", truncated: false,
                                                  exitCode: nil, signal: nil, retained: false))
                    return true
                }
            case .readSubagent(_, let subagentId):
                // An older peer can't decode it: answer as for a child it does not have.
                guard links.peerSupports(PeerSubagentCapability.v1, serverId: target.serverId) else {
                    downstream.send(.subagentTranscript(sessionId: namespaced, subagentId: subagentId, found: false, state: nil, messages: []))
                    return true
                }
            case .suggestNextPrompt:
                // An older peer, or one that runs no suggestions, can't answer it.
                guard links.peerSupports(HostProtocolCapability.sessionsNextPromptV1, serverId: target.serverId) else {
                    downstream.send(.nextPromptSuggestion(sessionId: namespaced, text: nil))
                    return true
                }
            case .readArtifact(_, let path, let version):
                // An older peer can't decode it: answer that the artifact can't be read here.
                guard links.peerSupports(HostProtocolCapability.artifacts, serverId: target.serverId) else {
                    downstream.send(.artifactUnavailable(
                        sessionId: namespaced, path: path, version: version, reason: .unreadable, byteSize: nil))
                    return true
                }
            case .queueEdit(_, let itemId):
                queueEditRequesters.append((namespaced, itemId, downstream.id))
                if queueEditRequesters.count > Self.queueEditRequesterLimit {
                    queueEditRequesters.removeFirst()
                }
            default:
                break
            }
            var forwarded = message.replacingSessionId(target.sessionId)
            if case .keepSideQuestion(_, let requestId, let side) = message {
                // The client names the side session in this host's namespace; the peer knows it by its own id.
                let peerSide = RemoteFederatedSessionID.parse(side, peers: [target.serverId])?.sessionId ?? side
                forwarded = .keepSideQuestion(sessionId: target.sessionId, requestId: requestId, sideSessionId: peerSide)
            }
            if let key = comparisonRequestKey(for: message, namespacedSessionId: namespaced) {
                var queue = comparisonRequests[key, default: []]
                queue.append(PendingComparisonRequest(
                    downstreamId: downstream.id,
                    serverId: target.serverId,
                    message: forwarded
                ))
                comparisonRequests[key] = queue
                if queue.count == 1 {
                    links.sendToPeer(forwarded, serverId: target.serverId)
                }
            } else {
                links.sendToPeer(forwarded, serverId: target.serverId)
            }
        }
        return true
    }

    /// Sends an unscoped request to one peer and hands its reply to `reply`
    /// only. Returns false when the message is not one of `listAgents`,
    /// `listWorktrees`, `listBranches`, `createSession`,
    /// `createWorktreeSession`, or the peer does not carry sessions.
    public func request(_ message: RemoteClientMessage, toPeer serverId: String,
                 from downstream: FederatedDownstream,
                 reply: @escaping @MainActor (RemoteServerMessage) -> Void) -> Bool {
        guard activePeers[serverId] != nil, let kind = PeerRequestKind(request: message) else { return false }
        let key = PeerRequestKey(serverId: serverId, kind: kind)
        var queue = peerRequests[key, default: []]
        queue.append(PendingPeerRequest(downstreamId: downstream.id, message: message, reply: reply))
        peerRequests[key] = queue
        if queue.count == 1 { links.sendToPeer(message, serverId: serverId) }
        return true
    }

    // MARK: - Upstream

    private func handle(_ event: FederatedPeerLinkEvent) {
        switch event {
        case .availabilityChanged:
            reconcilePeers()
        case .message(let serverId, let message):
            guard let peer = activePeers[serverId] else { return }
            switch message {
            case .sessionList(let rows):
                // Loop guard: a row the peer itself forwarded from one of
                // ITS peers already carries a serverId. Only the peer's own
                // rows are re-exported, so A↔B↔C cannot echo sessions
                // around the ring or duplicate them.
                let tagged = rows.filter { $0.serverId == nil }.map { $0.namespaced(under: peer) }
                guard peerRows[serverId] != tagged else { return }
                peerRows[serverId] = tagged
                notifySessionListChanged()
            case .projectList(let projects):
                guard peerProjects[serverId] != projects else { return }
                peerProjects[serverId] = projects
                notifySessionListChanged()
            case .sessionClosed(let sessionId):
                let namespaced = RemoteFederatedSessionID.compose(serverId: serverId, sessionId: sessionId)
                pendingRequests[namespaced] = nil
                queueEditRequesters.removeAll { $0.sessionId == namespaced }
                comparisonRequests = comparisonRequests.filter { $0.key.sessionId != namespaced }
                fanOut(.sessionClosed(sessionId: namespaced), to: namespaced)
                subscribers[namespaced] = nil
            default:
                if let kind = PeerRequestKind(reply: message) {
                    deliverPeerReply(message, kind: kind, from: peer)
                    return
                }
                guard let sessionId = message.sessionId else { return }
                let namespaced = RemoteFederatedSessionID.compose(serverId: serverId, sessionId: sessionId)
                switch message {
                case .planRequest(_, let payload):
                    pendingRequests[namespaced, default: PendingPeerRequests()].plan = payload
                case .planResolved(_, let requestId):
                    clearPendingPlan(requestId, for: namespaced)
                case .elicitationRequest(_, let payload):
                    pendingRequests[namespaced, default: PendingPeerRequests()].elicitation = payload
                case .elicitationResolved(_, let requestId):
                    clearPendingElicitation(requestId, for: namespaced)
                default:
                    break
                }
                var routed = message.replacingSessionId(namespaced)
                switch message {
                case .sideQuestionStarted(_, let requestId, let side, let start):
                    routed = .sideQuestionStarted(
                        sessionId: namespaced, requestId: requestId,
                        sideSessionId: RemoteFederatedSessionID.compose(serverId: serverId, sessionId: side),
                        answerStart: start)
                case .sideQuestionKept(_, let requestId, let side):
                    routed = .sideQuestionKept(
                        sessionId: namespaced, requestId: requestId,
                        sideSessionId: RemoteFederatedSessionID.compose(serverId: serverId, sessionId: side))
                default:
                    break
                }
                switch message {
                case .sessionTabActionSucceeded, .sessionTabActionFailed:
                    guard var queue = tabActionRequesters[namespaced], !queue.isEmpty else { return }
                    let requester = queue.removeFirst()
                    tabActionRequesters[namespaced] = queue.isEmpty ? nil : queue
                    requester.flatMap { downstreams[$0]?.value }?.send(routed)
                    return
                case .queueEditRestored(_, let itemId, _):
                    let askers = takeQueueEditRequesters(itemId: itemId, for: namespaced)
                    if !askers.isEmpty {
                        for asker in askers { asker.send(routed) }
                        return
                    }
                default:
                    break
                }
                if let key = comparisonResponseKey(for: message, namespacedSessionId: namespaced),
                   deliverComparisonReply(routed, for: key) {
                    return
                }
                fanOut(routed, to: namespaced)
            }
        }
    }

    private func reconcilePeers() {
        let current = Dictionary(links.sessionCarryingPeers.map { ($0.serverId, $0) }, uniquingKeysWith: { $1 })
        let previous = activePeers
        activePeers = current
        var listChanged = false
        for serverId in previous.keys where current[serverId] == nil {
            // Everything this peer was carrying is unreachable now. Its
            // rows leave the list, and every client watching one of its
            // sessions is told it closed — the same thing the peer's own
            // gateway says when a session goes away.
            if peerRows.removeValue(forKey: serverId) != nil { listChanged = true }
            if peerProjects.removeValue(forKey: serverId) != nil { listChanged = true }
            let prefix = RemoteFederatedSessionID.compose(serverId: serverId, sessionId: "")
            for namespaced in subscribers.keys where namespaced.hasPrefix(prefix) {
                fanOut(.sessionClosed(sessionId: namespaced), to: namespaced)
                subscribers[namespaced] = nil
            }
            for namespaced in Array(pendingRequests.keys) where namespaced.hasPrefix(prefix) {
                pendingRequests[namespaced] = nil
            }
            queueEditRequesters.removeAll { $0.sessionId.hasPrefix(prefix) }
            for namespaced in Array(tabActionRequesters.keys) where namespaced.hasPrefix(prefix) {
                let failure = RemoteServerMessage.sessionTabActionFailed(
                    sessionId: namespaced, message: Self.peerUnavailableMessage)
                for id in tabActionRequesters.removeValue(forKey: namespaced) ?? [] {
                    id.flatMap { downstreams[$0]?.value }?.send(failure)
                }
            }
            comparisonRequests = comparisonRequests.filter { !$0.key.sessionId.hasPrefix(prefix) }
            for key in Array(peerRequests.keys) where key.serverId == serverId {
                let pending = peerRequests.removeValue(forKey: key) ?? []
                let failure: RemoteServerMessage
                switch key.kind {
                case .create:
                    failure = .createSessionFailed(message: Self.peerUnavailableMessage)
                case .createWorktree:
                    failure = .worktreeSessionCreationFailed(
                        stage: .worktree, message: Self.peerUnavailableMessage, worktreeId: nil)
                case .agents, .worktrees, .branches:
                    continue
                }
                for request in pending { request.reply?(failure) }
            }
        }
        for serverId in current.keys where previous[serverId] == nil {
            links.sendToPeer(.listSessions, serverId: serverId)
            links.sendToPeer(.listProjects, serverId: serverId)
        }
        // A rename reaches here as a changed `name` on the same id.
        for (serverId, peer) in current where previous[serverId] != nil && previous[serverId] != peer {
            if let rows = peerRows[serverId] {
                peerRows[serverId] = rows.map { $0.retagged(under: peer) }
                listChanged = true
            }
        }
        if listChanged { notifySessionListChanged() }
        onPeerAvailabilityChanged?()
        pruneDeadDownstreams()
    }

    /// Peers push their lists when they change; a client asking for its
    /// list asks them again, which also covers peers that predate pushing.
    private func requestPeerSessionLists() {
        let at = now()
        if let last = lastListRequestAt, at.timeIntervalSince(last) < Self.listRequestThrottle { return }
        lastListRequestAt = at
        for serverId in activePeers.keys {
            links.sendToPeer(.listSessions, serverId: serverId)
            links.sendToPeer(.listProjects, serverId: serverId)
        }
    }

    private func comparisonRequestKey(
        for message: RemoteClientMessage,
        namespacedSessionId: String
    ) -> ComparisonRequestKey? {
        switch message {
        case .listChanges:
            .changes(sessionId: namespacedSessionId)
        case .fileDiff(_, let path, let stage, _, _):
            .diff(sessionId: namespacedSessionId, path: path, stage: stage)
        case .listCommitFiles(_, let sha):
            .commitFiles(sessionId: namespacedSessionId, sha: sha)
        case .commitFileDiff(_, let sha, let path):
            .commitDiff(sessionId: namespacedSessionId, sha: sha, path: path)
        case .listFiles(_, let path, _, _, _):
            .files(sessionId: namespacedSessionId, path: path)
        default:
            nil
        }
    }

    private func comparisonResponseKey(
        for message: RemoteServerMessage,
        namespacedSessionId: String
    ) -> ComparisonRequestKey? {
        switch message {
        case .changeList, .changeListFailed:
            .changes(sessionId: namespacedSessionId)
        case .fileDiffResult(_, let path, let stage, _, _, _),
             .fileDiffFailed(_, let path, let stage, _, _):
            .diff(sessionId: namespacedSessionId, path: path, stage: stage)
        case .commitFiles(_, let sha, _, _), .commitFilesFailed(_, let sha, _, _):
            .commitFiles(sessionId: namespacedSessionId, sha: sha)
        case .commitDiffResult(_, let sha, let path, _, _, _), .commitDiffFailed(_, let sha, let path, _, _):
            .commitDiff(sessionId: namespacedSessionId, sha: sha, path: path)
        case .fileTree(_, let path, _, _),
             .fileTreeFailed(_, let path, _, _):
            .files(sessionId: namespacedSessionId, path: path)
        default:
            nil
        }
    }

    private func deliverComparisonReply(
        _ message: RemoteServerMessage,
        for key: ComparisonRequestKey
    ) -> Bool {
        guard var queue = comparisonRequests[key], !queue.isEmpty else { return false }
        let completed = queue.removeFirst()
        if let next = queue.first {
            comparisonRequests[key] = queue
            links.sendToPeer(next.message, serverId: next.serverId)
        } else {
            comparisonRequests[key] = nil
        }
        completed.downstreamId.flatMap { downstreams[$0]?.value }?.send(message)
        return true
    }

    private func deliverPeerReply(_ message: RemoteServerMessage, kind: PeerRequestKind, from peer: FederatedPeerInfo) {
        let key = PeerRequestKey(serverId: peer.serverId, kind: kind)
        guard var queue = peerRequests[key], !queue.isEmpty else { return }
        let completed = queue.removeFirst()
        if let next = queue.first {
            peerRequests[key] = queue
            links.sendToPeer(next.message, serverId: peer.serverId)
        } else {
            peerRequests[key] = nil
        }
        switch message {
        case .sessionCreated(let summary):
            completed.reply?(.sessionCreated(session: summary.namespaced(under: peer)))
        case .worktreeSessionCreated(let summary):
            completed.reply?(.worktreeSessionCreated(session: summary.namespaced(under: peer)))
        default:
            completed.reply?(message)
        }
    }

    /// Every live asker for this item's edit. The peer answers at most once
    /// per item (a restore removes it) and silently refuses the others, and
    /// the reply does not say which ask it answers, so all of them get the
    /// text: a duplicated draft beats a lost prompt.
    private func takeQueueEditRequesters(itemId: String, for namespaced: String) -> [FederatedDownstream] {
        pruneDeadDownstreams()
        var askers: [UUID] = []
        queueEditRequesters.removeAll { request in
            guard request.sessionId == namespaced, request.itemId == itemId else { return false }
            if !askers.contains(request.downstreamId) { askers.append(request.downstreamId) }
            return true
        }
        return askers.compactMap { downstreams[$0]?.value }
    }

    private func removePeerRequests(for downstreamId: UUID) {
        for key in Array(peerRequests.keys) {
            guard var queue = peerRequests[key], !queue.isEmpty else { continue }
            if queue[0].downstreamId == downstreamId { queue[0].reply = nil }
            queue = [queue[0]] + queue.dropFirst().filter { $0.downstreamId != downstreamId }
            peerRequests[key] = queue
        }
    }

    private func removeComparisonRequests(for downstreamId: UUID) {
        for key in Array(comparisonRequests.keys) {
            guard var queue = comparisonRequests[key], !queue.isEmpty else { continue }
            if queue[0].downstreamId == downstreamId {
                queue[0].downstreamId = nil
            }
            queue = [queue[0]] + queue.dropFirst().filter { $0.downstreamId != downstreamId }
            comparisonRequests[key] = queue
        }
    }

    // MARK: - Fan-out

    private func fanOut(_ message: RemoteServerMessage, to namespaced: String) {
        // Prune first: pruning releases the gone downstreams' subscriptions,
        // so the set read below is the one that still has listeners.
        pruneDeadDownstreams()
        for id in subscribers[namespaced] ?? [] {
            downstreams[id]?.value?.send(message)
        }
    }

    private func removeSubscriber(_ id: UUID, from namespaced: String) {
        guard var ids = subscribers[namespaced], ids.remove(id) != nil else { return }
        if ids.isEmpty {
            subscribers[namespaced] = nil
            // The upstream gateway clears its request de-duplication state on
            // unsubscribe and will re-emit any still-active requests on the
            // next subscribe. Dropping our copy here also avoids replaying a
            // request that resolved while nobody was listening.
            pendingRequests[namespaced] = nil
            if let target = RemoteFederatedSessionID.parse(namespaced, peers: Set(activePeers.keys)) {
                links.sendToPeer(.unsubscribe(sessionId: target.sessionId), serverId: target.serverId)
            }
        } else {
            subscribers[namespaced] = ids
        }
    }

    private func clearPendingPlan(_ requestId: JSONRPCID, for namespaced: String) {
        guard var pending = pendingRequests[namespaced], pending.plan?.requestId == requestId else { return }
        pending.plan = nil
        pendingRequests[namespaced] = pending.isEmpty ? nil : pending
    }

    private func clearPendingElicitation(_ requestId: String, for namespaced: String) {
        guard var pending = pendingRequests[namespaced], pending.elicitation?.requestId == requestId else { return }
        pending.elicitation = nil
        pendingRequests[namespaced] = pending.isEmpty ? nil : pending
    }

    private func notifySessionListChanged() {
        onPeerRowsChanged?()
        pruneDeadDownstreams()
        for box in downstreams.values { box.value?.sessionListChanged() }
    }
}

private extension RemoteSessionSummary {
    /// The same row under the peer's namespace, tagged with its owner.
    func namespaced(under peer: FederatedPeerInfo) -> RemoteSessionSummary {
        RemoteSessionSummary(
            id: RemoteFederatedSessionID.compose(serverId: peer.serverId, sessionId: id),
            title: title, agentId: agentId, status: status, canDrive: canDrive, isActive: isActive,
            tabIndex: tabIndex, projectId: projectId, worktreeId: worktreeId, updatedAt: updatedAt, worktree: worktree,
            serverId: peer.serverId, serverName: peer.name,
            parentSessionId: parentSessionId.map { RemoteFederatedSessionID.compose(serverId: peer.serverId, sessionId: $0) },
            detail: detail, checkout: checkout)
    }

    /// An already-namespaced row with a refreshed owner name.
    func retagged(under peer: FederatedPeerInfo) -> RemoteSessionSummary {
        RemoteSessionSummary(
            id: id, title: title, agentId: agentId, status: status, canDrive: canDrive, isActive: isActive,
            tabIndex: tabIndex, projectId: projectId, worktreeId: worktreeId, updatedAt: updatedAt, worktree: worktree,
            serverId: peer.serverId, serverName: peer.name, parentSessionId: parentSessionId, detail: detail,
            checkout: checkout)
    }
}
