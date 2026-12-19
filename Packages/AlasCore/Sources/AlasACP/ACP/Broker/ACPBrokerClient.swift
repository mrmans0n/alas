import Foundation
import Synchronization
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode

public protocol ACPBrokerServicing: Sendable {
    func open(_ params: ACPBrokerOpenParams) async throws -> ACPBrokerOpenResult
    func open(_ params: ACPBrokerOpenParams, authorizeBeforeSend: @escaping @Sendable () async throws -> Void) async throws -> ACPBrokerOpenResult
    func attach(_ params: ACPBrokerAttachParams) async throws -> ACPBrokerAttachResult
    func send(_ params: ACPBrokerSendParams) async throws -> ACPBrokerSendResult
    func notify(_ params: ACPBrokerNotifyParams) async throws -> ACPBrokerSimpleOK
    func respondExact(_ params: ACPBrokerRespondExactParams) async throws -> ACPBrokerRawReplyResult
    func respond(_ params: ACPBrokerRespondParams) async throws -> ACPBrokerSimpleOK
    func ack(_ params: ACPBrokerAckParams) async throws -> ACPBrokerSimpleOK
    func detach(_ params: ACPBrokerDetachParams) async throws -> ACPBrokerSimpleOK
    func close(_ params: ACPBrokerCloseParams) async throws -> ACPBrokerSimpleOK
}

extension ACPBrokerServicing {
    public func open(_ params: ACPBrokerOpenParams, authorizeBeforeSend: @escaping @Sendable () async throws -> Void) async throws -> ACPBrokerOpenResult {
        throw ACPClientError.notRunning
    }

    public func respondExact(_ params: ACPBrokerRespondExactParams) async throws -> ACPBrokerRawReplyResult {
        throw ACPBrokerRawReplyError.rejected(.unavailable)
    }
}

extension LocalACPBrokerService: ACPBrokerServicing {}

public struct ACPBrokerDurableState: Equatable, Sendable {
    public let brokerId: ACPBrokerID
    public let generation: ACPBrokerGeneration
    public let acknowledgedCursor: ACPBrokerEventCursor
    public let wireContext: ACPBrokerWireContext

    public init(brokerId: ACPBrokerID, generation: ACPBrokerGeneration, acknowledgedCursor: ACPBrokerEventCursor, wireContext: ACPBrokerWireContext = .legacyV1) {
        self.brokerId = brokerId
        self.generation = generation
        self.acknowledgedCursor = acknowledgedCursor
        self.wireContext = wireContext
    }
}

public struct ACPBrokerDurableCompletionReplayError: LocalizedError, Sendable {
    public let outcome: ACPBrokerRPCOutcome
    public let underlying: any Error

    public var errorDescription: String? {
        outcome.error?.message ?? underlying.localizedDescription
    }

    public init(outcome: ACPBrokerRPCOutcome, underlying: any Error) {
        self.outcome = outcome
        self.underlying = underlying
    }
}

/// A legacy broker's best-effort close (see `start()`) can fail before ever
/// reaching the supervisor — a transient connect/write failure, say — which
/// leaves that broker alive and unchanged. The reopen that follows then just
/// re-adopts the same still-legacy broker, snapshot and all. Silently
/// proceeding from there would replay this pull-only broker's backlog with
/// no todo merge history: exactly the data loss this restart exists to
/// prevent, just reached by a different path than the one it already
/// guards against.
public struct ACPBrokerLegacyRestartFailedError: LocalizedError, Sendable {
    public var errorDescription: String? {
        "Restarting a legacy ACP broker did not produce a broker with a todo snapshot."
    }

    public init() {
    }
}

public struct ACPBrokerReplayedOperationCompletion: Sendable {
    public let outcome: ACPBrokerRPCOutcome
    private let acknowledgement: @Sendable () -> Void

    public init(
        outcome: ACPBrokerRPCOutcome,
        acknowledgement: @escaping @Sendable () -> Void
    ) {
        self.outcome = outcome
        self.acknowledgement = acknowledgement
    }

    public func acknowledgeDurableConsumption() {
        acknowledgement()
    }
}

public final class ACPBrokerClient: ACPRequestHandoffPreparing, ACPV2PromptSending, @unchecked Sendable {
    private enum TerminationRequest {
        case detach
        case close
    }

    public let providesDurableOperationKeyDeduplication = true

    private let rawTransport: ACPRawBrokerTransport?
    /// Immutable raw attachment identity, available before its first update.
    public var updateConnectionID: UUID? { rawTransport?.connectionID }
    public let sessionUpdateProtocolVersion: ACPProtocolVersion
    public let incomingV2Updates: AsyncStream<ACPV2SessionUpdateDelivery>
    public let incomingRawFrames: AsyncStream<ACPBrokerRawFrameDelivery>

    public func claimV2OrderedIntake() async throws -> ACPV2OrderedIntake {
        guard let rawTransport else { throw ACPClientError.notRunning }
        return try await rawTransport.claimOrderedIntake()
    }

    public func authorizeV2PreviewOpen(_ authorize: @escaping @Sendable () async throws -> Void) async throws {
        guard let rawTransport else { throw ACPClientError.notRunning }
        try await rawTransport.authorizeOpen(authorize)
    }

    public func validateV2OrderedIntake(_ intake: ACPV2OrderedIntake?) throws {
        guard let rawTransport else { throw ACPClientError.notRunning }
        try rawTransport.validateOrderedIntake(intake)
    }

    /// Pulls a fresh replay page even when an older poll is in flight; consumption remains caller-owned.
    public func replayRawBrokerEvents() async throws { try await rawTransport?.replay(requireFresh: true) }

    public func currentRawPendingRequests() async throws -> ACPBrokerPendingView {
        guard let rawTransport else { throw ACPClientError.notRunning }
        return try await rawTransport.currentPendingRequests()
    }

    public func respondToRawRequest(id: ACPBrokerJSONValue, result: ACPBrokerJSONValue? = nil, error: JSONRPCError? = nil) async throws {
        throw ACPBrokerRawReplyError.rejected(.unavailable)
    }

    public func respondToRawRequestExact(expectedConnectionID: UUID, params: ACPBrokerRespondExactParams) async throws -> ACPBrokerRawReplyResult {
        guard let rawTransport else { throw ACPBrokerRawReplyError.rejected(.unavailable) }
        return try await rawTransport.respondExact(expectedConnectionID: expectedConnectionID, params: params)
    }

    private let service: ACPBrokerServicing
    private let brokerId: ACPBrokerID
    private let sessionId: String
    private let command: String
    private let args: [String]
    private let cwd: String
    private let env: [String: String]
    private let operationKeyPrefix: String
    private let initialBrokerGeneration: ACPBrokerGeneration?
    private let onDurableStateChanged: (@Sendable (ACPBrokerDurableState) -> Void)?
    private let onTurnStateChanged: (@Sendable (ACPBrokerTurnState) -> Void)?
    /// Invoked (outside `stateLock`) the instant `dispatch(_:)` has published
    /// an event as dispatched — the exact instant from which a concurrent
    /// replay of the same cursor starts skipping it. Lets a test act in that
    /// window and prove the cursor's durable protection is already in place
    /// by then; unused in production.
    private let onEventDispatchedForTesting: (@Sendable (ACPBrokerEventCursor) -> Void)?

    private let updatesCont: AsyncStream<ACPSessionUpdateParams>.Continuation
    private let permsCont: AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)>.Continuation
    private let cancelRequestsCont: AsyncStream<JSONRPCID>.Continuation
    private let questionsCont: AsyncStream<ACPQuestionRequest>.Continuation
    private let plansCont: AsyncStream<ACPCursorPlanRequest>.Continuation
    private let elicitationsCont: AsyncStream<ACPElicitationRequest>.Continuation
    private let elicitationCompletionsCont: AsyncStream<ACPElicitationCompleteParams>.Continuation
    private let filesCont: AsyncStream<ACPFileRequest>.Continuation
    private let terminalsCont: AsyncStream<ACPTerminalRequest>.Continuation
    private let mcpMessagesCont: AsyncStream<ACPMCPMessageRequest>.Continuation
    private let authStatusCont: AsyncStream<ACPAuthStatusEvent>.Continuation
    private let quotaStatusCont: AsyncStream<ACPQuotaStatusUpdate>.Continuation
    /// The cursor of the last quota snapshot yielded. Guarded by `stateLock`.
    private var latestQuotaStatusCursor: ACPBrokerEventCursor?

    public let incomingUpdates: AsyncStream<ACPSessionUpdateParams>
    public let permissionRequests: AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)>
    public let cancelRequests: AsyncStream<JSONRPCID>
    public let questionRequests: AsyncStream<ACPQuestionRequest>
    public let planRequests: AsyncStream<ACPCursorPlanRequest>
    public let elicitationRequests: AsyncStream<ACPElicitationRequest>
    public let elicitationCompletions: AsyncStream<ACPElicitationCompleteParams>
    public let fileRequests: AsyncStream<ACPFileRequest>
    public let terminalRequests: AsyncStream<ACPTerminalRequest>
    public let mcpMessageRequests: AsyncStream<ACPMCPMessageRequest>
    public let authStatusUpdates: AsyncStream<ACPAuthStatusEvent>
    public let quotaStatusUpdates: AsyncStream<ACPQuotaStatusUpdate>

    private let stateLock = NSLock()
    private var generation: ACPBrokerGeneration?
    private var acknowledgedCursor = ACPBrokerEventCursor(rawValue: 0)
    // Delivery can advance while consumers retain earlier durable events.
    // Only acknowledgedCursor is persisted or sent to acp/ack.
    private var replayCursor = ACPBrokerEventCursor(rawValue: 0)
    private var initializeResult: ACPBrokerJSONValue?
    private var remoteSessionResult: ACPBrokerJSONValue?
    private var nextOperationIndex = 0
    private var _yieldedUpdateCount = 0
    private var cursorTodosByToolCallId: [String: [ACPCursorTodo]] = [:]
    private var pendingInboundCursors: [JSONRPCID: ACPBrokerEventCursor] = [:]
    private var pendingOutboundRequestIds: Set<JSONRPCID> = []
    private var operationCompletionCursors: [ACPBrokerOperationKey: ACPBrokerEventCursor] = [:]
    /// `_yieldedUpdateCount` when an operation's latest successful completion
    /// was dispatched, which places its response among the updates (see
    /// `ACPResponse.updatesYieldedBefore`). A hook-review rejection is skipped:
    /// the operation is retried under the same key and its answer comes later.
    private var operationCompletionUpdateCounts: [ACPBrokerOperationKey: (cursor: ACPBrokerEventCursor, count: Int)] = [:]
    private var preRegisteredOperationKeyRefCounts: [ACPBrokerOperationKey: Int] = [:]
    private var preRegisteredOperationCompletions:
        [ACPBrokerOperationKey: (outcome: ACPBrokerRPCOutcome, cursor: ACPBrokerEventCursor)] = [:]
    // Operation snapshots carry terminal outcomes but not their journal
    // cursors. Retain matching pre-registered outcomes separately so a
    // failed startup replay can still classify the durable operation; a
    // later client will replay the cursor before consuming the result.
    private var preRegisteredOperationTerminalOutcomes:
        [ACPBrokerOperationKey: ACPBrokerRPCOutcome] = [:]
    // A rejection settles its journal event, but only the final replay snapshot
    // can tell whether the stable key already belongs to a newer retry.
    private var reviewRejectionsAwaitingSnapshot: [ACPBrokerOperationKey: ACPBrokerEventCursor] = [:]
    /// Ref-counted (not a plain `Set`) so two calls that happen to share an
    /// explicit `brokerOperationKey` — unlikely, but the type permits it —
    /// don't have one call's exit clear the flag out from under the other.
    private var awaitedOperationKeyRefCounts: [ACPBrokerOperationKey: Int] = [:]
    private var unacknowledgedDurableEventCursors: Set<ACPBrokerEventCursor> = []
    private var deferredOrderedAckCursors: Set<ACPBrokerEventCursor> = []
    private var dispatchedEventCursors: Set<ACPBrokerEventCursor> = []
    private var turnState: ACPBrokerTurnState = .idle
    /// `session/prompt` operations the broker reported without a terminal
    /// outcome. Unlike `turnState`, which older brokers also set to awaiting
    /// input for a request outside any turn, this only names a running turn.
    private var inFlightPromptOperationKeys: Set<ACPBrokerOperationKey> = []
    private var isTerminated = false
    private var _adoptedRunningAgent = false
    private var terminationRequest: TerminationRequest?
    private var backgroundPollingTask: Task<Void, Never>?
    private let backgroundPollActiveIntervalNanoseconds: UInt64
    private let backgroundPollIdleIntervalNanoseconds: UInt64
    private var lastQueuedDurableState: ACPBrokerDurableState?
    private var pendingDurableStates: [ACPBrokerDurableState] = []
    private var isDrainingDurableStates = false

    public var currentBrokerGeneration: ACPBrokerGeneration? {
        if let raw = rawTransport { return raw.summary.withLock { $0.generation } }
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation
    }

    /// Interval used while `turnState` needs active polling (sending,
    /// streaming, awaiting input, cancelling).
    public static let defaultBackgroundPollActiveIntervalNanoseconds: UInt64 = 50_000_000
    /// Interval used otherwise. The broker is pull-only: `attachAndReplay`
    /// only runs from `start()`, from `send()`/`notify()`, and from this
    /// background loop. A turn the agent resumes on its own — an SDK-queued
    /// follow-up message, a stop-hook continuation, a `/loop`-style wakeup —
    /// produces events with nobody pulling them, because nothing in Alas
    /// issued the RPC that would trigger a pull. Without this idle-rate
    /// poll, those events sit in the broker's durable log until the next
    /// user prompt replays the whole backlog at once — the transcript
    /// looks frozen for however long the agent kept going on its own.
    public static let defaultBackgroundPollIdleIntervalNanoseconds: UInt64 = 2_000_000_000

    public var yieldedUpdateCount: Int {
        if let raw = rawTransport { return raw.summary.withLock { $0.count } }
        stateLock.lock()
        defer { stateLock.unlock() }
        return _yieldedUpdateCount
    }

    public var currentTurnState: ACPBrokerTurnState {
        if let raw = rawTransport { return .unknown("unknown") }
        stateLock.lock()
        defer { stateLock.unlock() }
        return turnState
    }

    /// Whether the broker holds a `session/prompt` it has not answered,
    /// including one a previous app instance sent before this reattach.
    public var hasPromptInFlight: Bool {
        if rawTransport != nil { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        return !inFlightPromptOperationKeys.isEmpty
    }

    /// True when `start()` adopted a broker whose agent process was already
    /// running (e.g. it survived an app restart) rather than spawning one.
    /// Child processes the agent started before — such as a stdio `alas mcp`
    /// server — are still the original ones and won't announce themselves
    /// again.
    public var adoptedRunningAgent: Bool {
        if let raw = rawTransport { return raw.summary.withLock { $0.adopted } }
        stateLock.lock()
        defer { stateLock.unlock() }
        return _adoptedRunningAgent
    }

    /// True when the broker already holds the remote session, so
    /// `session/new|load|resume` are answered from its snapshot and never
    /// reach the adapter — nor does the MCP configuration they carry.
    public var servesRemoteSessionFromSnapshot: Bool {
        if let raw = rawTransport { return raw.summary.withLock { $0.sessionCached } }
        stateLock.lock()
        defer { stateLock.unlock() }
        return remoteSessionResult != nil
    }

    public init(
        service: ACPBrokerServicing,
        brokerId: ACPBrokerID,
        sessionId: String,
        command: String,
        args: [String],
        cwd: String,
        env: [String: String],
        operationKeyPrefix: String,
        initialBrokerGeneration: ACPBrokerGeneration? = nil,
        initialAcknowledgedCursor: ACPBrokerEventCursor = ACPBrokerEventCursor(rawValue: 0),
        backgroundPollActiveIntervalNanoseconds: UInt64 = ACPBrokerClient.defaultBackgroundPollActiveIntervalNanoseconds,
        backgroundPollIdleIntervalNanoseconds: UInt64 = ACPBrokerClient.defaultBackgroundPollIdleIntervalNanoseconds,
        onDurableStateChanged: (@Sendable (ACPBrokerDurableState) -> Void)? = nil,
        onTurnStateChanged: (@Sendable (ACPBrokerTurnState) -> Void)? = nil,
        onEventDispatchedForTesting: (@Sendable (ACPBrokerEventCursor) -> Void)? = nil,
        onReplayJoinedForTesting: (@Sendable () -> Void)? = nil,
        wireContext: ACPBrokerWireContext = .legacyV1
    ) {
        sessionUpdateProtocolVersion = wireContext == .rawV2 ? .v2 : .v1
        if wireContext == .rawV2 {
            var params = ACPBrokerOpenParams(brokerId: brokerId, sessionId: sessionId, command: command, args: args, cwd: cwd, env: env)
            params.wireContext = .rawV2
            params.expectedGeneration = initialBrokerGeneration
            let raw = ACPRawBrokerTransport(service: service, params: params, prefix: operationKeyPrefix,
                acknowledged: initialAcknowledgedCursor, pollInterval: backgroundPollIdleIntervalNanoseconds, durable: onDurableStateChanged,
                onReplayJoinedForTesting: onReplayJoinedForTesting)
            rawTransport = raw
            incomingV2Updates = raw.updates
            incomingRawFrames = raw.frames
        } else {
            rawTransport = nil
            incomingV2Updates = AsyncStream { $0.finish() }
            incomingRawFrames = AsyncStream { $0.finish() }
        }
        self.service = service
        self.brokerId = brokerId
        self.sessionId = sessionId
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.operationKeyPrefix = operationKeyPrefix
        self.initialBrokerGeneration = initialBrokerGeneration
        self.acknowledgedCursor = initialAcknowledgedCursor
        self.backgroundPollActiveIntervalNanoseconds = backgroundPollActiveIntervalNanoseconds
        self.backgroundPollIdleIntervalNanoseconds = backgroundPollIdleIntervalNanoseconds
        self.onDurableStateChanged = onDurableStateChanged
        self.onTurnStateChanged = onTurnStateChanged
        self.onEventDispatchedForTesting = onEventDispatchedForTesting

        var u: AsyncStream<ACPSessionUpdateParams>.Continuation!
        incomingUpdates = AsyncStream { u = $0 }
        updatesCont = u

        var p: AsyncStream<(id: JSONRPCID, params: ACPPermissionRequestParams)>.Continuation!
        permissionRequests = AsyncStream { p = $0 }
        permsCont = p

        var cr: AsyncStream<JSONRPCID>.Continuation!
        cancelRequests = AsyncStream { cr = $0 }
        cancelRequestsCont = cr

        var q: AsyncStream<ACPQuestionRequest>.Continuation!
        questionRequests = AsyncStream { q = $0 }
        questionsCont = q

        var plan: AsyncStream<ACPCursorPlanRequest>.Continuation!
        planRequests = AsyncStream { plan = $0 }
        plansCont = plan

        var e: AsyncStream<ACPElicitationRequest>.Continuation!
        elicitationRequests = AsyncStream { e = $0 }
        elicitationsCont = e

        var ec: AsyncStream<ACPElicitationCompleteParams>.Continuation!
        elicitationCompletions = AsyncStream { ec = $0 }
        elicitationCompletionsCont = ec

        var f: AsyncStream<ACPFileRequest>.Continuation!
        fileRequests = AsyncStream { f = $0 }
        filesCont = f

        var t: AsyncStream<ACPTerminalRequest>.Continuation!
        terminalRequests = AsyncStream { t = $0 }
        terminalsCont = t

        var mcp: AsyncStream<ACPMCPMessageRequest>.Continuation!
        mcpMessageRequests = AsyncStream { mcp = $0 }
        mcpMessagesCont = mcp

        var a: AsyncStream<ACPAuthStatusEvent>.Continuation!
        authStatusUpdates = AsyncStream { a = $0 }
        authStatusCont = a
        (quotaStatusUpdates, quotaStatusCont) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        if wireContext == .rawV2 { finishStreams() }
    }

    /// Pre-registers operationKeys the caller still expects a result for,
    /// so `start()`'s own initial replay protects their completion cursors
    /// even though no live `send()` call has happened yet in this process.
    /// Must be called before `start()`.
    ///
    /// Needed for a queued prompt that was `.sending` when the app last
    /// quit: restoring the queue resets it to `.pending`, but reuses the
    /// same `brokerOperationKey` (see `QueuedPrompt.normalizedAfterRestore()`
    /// / `brokerOperationKey`), and the broker may have already completed
    /// it before the crash. The app's queue flusher is guard-enforced to
    /// only retry it after `start()` returns and the runner registers —
    /// but `start()`'s own replay can reveal that completion first, and
    /// without this, nothing protects its cursor in the gap: a later
    /// durable event could be acked past it before the flusher's retry
    /// ever calls `send()` for it. Callers pass every `brokerOperationKey`
    /// in the session's restored queue (not just `.pending` ones);
    /// pre-registering a key the broker never actually completed an
    /// operation for is inert — `dispatch()` only consults this set when it
    /// sees a matching `.operationCompleted` event.
    public func preRegisterAwaitedOperationKeys(_ operationKeys: some Sequence<String>) {
        if let raw = rawTransport {
            let keys = operationKeys.map(ACPBrokerOperationKey.init(rawValue:))
            raw.summary.withLock { $0.registered.formUnion(keys) }
            return
        }
        stateLock.lock()
        for key in operationKeys {
            let operationKey = ACPBrokerOperationKey(rawValue: key)
            awaitedOperationKeyRefCounts[operationKey, default: 0] += 1
            preRegisteredOperationKeyRefCounts[operationKey, default: 0] += 1
        }
        stateLock.unlock()
    }

    public func replayedCompletion(
        forPreRegisteredOperationKey operationKey: String
    ) -> ACPBrokerReplayedOperationCompletion? {
        let key = ACPBrokerOperationKey(rawValue: operationKey)
        if let raw = rawTransport {
            guard let (outcome, cursor) = raw.summary.withLock({ state in
                state.registered.contains(key) ? state.outcomes[key] : nil
            }), let cursor, outcome.error.flatMap({ ACPCodexHookReviewError.classify($0) }) == nil else { return nil }
            return ACPBrokerReplayedOperationCompletion(outcome: outcome, acknowledgement: {
                raw.summary.withLock { ACPRawBrokerTransport.consume(cursor, state: &$0) }
                Task { try? await raw.replay() }
            })
        }
        stateLock.lock()
        guard let completion = preRegisteredOperationCompletions[key] else {
            stateLock.unlock()
            return nil
        }
        stateLock.unlock()
        return ACPBrokerReplayedOperationCompletion(
            outcome: completion.outcome,
            acknowledgement: { [weak self] in
                self?.ackOperationCompletion(operationKey: key, cursor: completion.cursor)
            }
        )
    }

    public func terminalOutcome(
        forPreRegisteredOperationKey operationKey: String
    ) -> ACPBrokerRPCOutcome? {
        if let raw = rawTransport {
            return raw.summary.withLock { state in
                let key = ACPBrokerOperationKey(rawValue: operationKey)
                guard state.registered.contains(key), let (outcome, _) = state.outcomes[key],
                      outcome.error.flatMap({ ACPCodexHookReviewError.classify($0) }) == nil else { return nil }
                return outcome
            }
        }
        let key = ACPBrokerOperationKey(rawValue: operationKey)
        stateLock.lock()
        defer { stateLock.unlock() }
        return preRegisteredOperationCompletions[key]?.outcome
            ?? preRegisteredOperationTerminalOutcomes[key]
    }

    @discardableResult
    public func start() async throws -> ACPBrokerOpenResult {
        if let raw = rawTransport { return try await raw.start() }
        let openParams = ACPBrokerOpenParams(
            brokerId: brokerId,
            sessionId: sessionId,
            command: command,
            args: args,
            cwd: cwd,
            env: env
        )
        var opened = try await service.open(openParams)
        try validateLegacyContext(opened.snapshot)
        try await checkTermination(afterOpening: opened)
        if opened.adopted, opened.snapshot.cursorTodosByToolCallId == nil {
            // Best-effort, like the close in shutdown() below: closing a
            // legacy broker so it can be replaced is inherently racy against
            // any other client doing the same thing concurrently, and this
            // call's actual goal isn't "personally close the old broker" —
            // it's "make sure a current-build broker ends up running".
            // Whatever this close's outcome (it wins; it loses to a
            // generation mismatch; its connection never even gets accepted
            // before the old supervisor's listener drops), the response is
            // identical: reopen and adopt whatever is running now. A
            // genuinely broken helper still surfaces there instead — this
            // isn't hiding failures, just refusing to guess which of an
            // unbounded set of transport-level shapes a raced close's
            // failure might take.
            _ = try? await service.close(ACPBrokerCloseParams(
                brokerId: brokerId,
                generation: opened.snapshot.metadata.generation
            ))
            try await checkTermination(afterOpening: opened)
            resetAcknowledgedCursor()
            opened = try await service.open(openParams)
            try validateLegacyContext(opened.snapshot)
            try await checkTermination(afterOpening: opened)
            if opened.adopted, opened.snapshot.cursorTodosByToolCallId == nil {
                // The close above may never have reached the broker at all,
                // leaving it alive and unchanged — the reopen just adopted
                // that same still-legacy broker again. Fail loudly instead
                // of replaying without todo history; the caller's normal
                // retry/reconnect path gets another chance, and a
                // concurrent racing client's own close (which this
                // call's best-effort attempt doesn't depend on) may well
                // have already fixed it by then.
                throw ACPBrokerLegacyRestartFailedError()
            }
        }
        if let initialBrokerGeneration,
           initialBrokerGeneration != opened.snapshot.metadata.generation {
            resetAcknowledgedCursor()
        }
        guard setSnapshot(opened.snapshot) else {
            await cleanUpLateOpen(generation: opened.snapshot.metadata.generation)
            throw CancellationError()
        }
        stateLock.withLock { _adoptedRunningAgent = opened.adopted }
        _ = try await attachAndReplay()
        startBackgroundPolling()
        return opened
    }

    public var v2PromptEndpoint: ACPV2PromptEndpoint? {
        guard let connection = updateConnectionID, let generation = currentBrokerGeneration,
              sessionUpdateProtocolVersion == .v2 else { return nil }
        return .broker(connectionID: connection, id: brokerId, generation: generation)
    }

    public func sendV2Prompt(_ params: ACPSessionPromptParams, operationKey: ACPBrokerOperationKey?,
        gate: ACPV2PromptHandoffGate,
        prepare: @escaping @Sendable (ACPV2PreparedPrompt) async throws -> Void) async throws -> ACPResponse {
        guard let raw = rawTransport else { throw ACPV2PromptDispatchError.unsupported }
        guard let operationKey, !operationKey.rawValue.isEmpty else { throw ACPV2PromptDispatchError.missingOperationKey }
        return try await withTaskCancellationHandler {
            try await raw.sendPreparedPrompt(params, operationKey: operationKey, gate: gate, prepare: prepare)
        } onCancel: { gate.invalidate() }
    }

    public func claimV2Bootstrap(opened: ACPBrokerOpenResult) async throws -> ACPV2BootstrapClaim {
        guard let raw = rawTransport else { throw ACPV2BootstrapClaimError.unavailable }
        return try await raw.claimBootstrap(opened: opened)
    }

    /// Release the fresh ordered setup prefix after both durable owners are installed.
    public func completeV2BootstrapInstallation(claim: ACPV2BootstrapClaim) async throws {
        guard let raw = rawTransport else { throw ACPV2BootstrapClaimError.unavailable }
        try await raw.completeBootstrapInstallation(claim)
    }

    public func sendV2Bootstrap(_ value: ACPV2BootstrapRequest, claim: ACPV2BootstrapClaim,
        operationKey: String?, authorize: @escaping @Sendable () -> Bool) async throws -> ACPResponse {
        guard let raw = rawTransport, let operationKey, !operationKey.isEmpty else { throw ACPV2BootstrapClaimError.unavailable }
        let request = value.request(operationKey: operationKey)
        return try await raw.send(method: request.method, params: ACPBrokerJSONValue(encodable: request.params), operationKey: operationKey,
            bootstrapClaim: claim, before: { _ in
                try Task.checkCancellation()
                try claim.check()
                guard authorize() else { throw ACPV2BootstrapClaimError.invalidated }
                try claim.check()
            }, handoff: {
                try Task.checkCancellation()
                try claim.check()
                guard authorize() else { throw ACPV2BootstrapClaimError.invalidated }
                try claim.check()
            })
    }

    public func send(_ request: ACPRequest) async throws -> ACPResponse {
        try await send(request, onRequestHandoff: {})
    }

    public func send(
        _ request: ACPRequest,
        onRequestHandoff: @Sendable () -> Void
    ) async throws -> ACPResponse {
        try await send(
            request,
            beforeRequestHandoff: { _ in },
            onRequestHandoff: onRequestHandoff
        )
    }

    public func send(
        _ request: ACPRequest,
        beforeRequestHandoff: @Sendable (ACPBrokerGeneration?) async throws -> Void,
        onRequestHandoff: @Sendable () throws -> Void
    ) async throws -> ACPResponse {
        if let raw = rawTransport {
            return try await raw.send(method: request.method, params: ACPBrokerJSONValue(encodable: request.params),
                operationKey: request.brokerOperationKey, before: beforeRequestHandoff, handoff: onRequestHandoff)
        }
        if let replayed = cachedResponse(for: request.method) {
            try await beforeRequestHandoff(currentBrokerGeneration)
            try onRequestHandoff()
            return ACPResponse(body: try replayed.data)
        }
        let generation = try currentGeneration()
        let operationKey = request.brokerOperationKey.map(ACPBrokerOperationKey.init(rawValue:))
            ?? nextOperationKey(method: request.method)
        let params = try ACPBrokerJSONValue(encodable: request.params)
        // Registering here, before the first `service.send()`, tells
        // `dispatch()`'s `.operationCompleted` handler that a live call is
        // waiting on this operationKey, so it protects the completion's
        // cursor from `ackAfterEarlierDurableEvents` the moment ANY caller
        // observes it (including the background poller, independently of
        // this call) — closing the race where a later durable event could
        // otherwise be acked past a completion this call hasn't caught up
        // to yet. Only registered operationKeys get that protection: an
        // adopted broker's replay can include a completion for an
        // operationKey nothing here will ever call `send()` for again
        // (`initialize`/`session/new` served from `cachedResponse` above, or
        // a queued retry the caller abandoned) — protecting those
        // unconditionally would leave them "unacknowledged" forever with no
        // call left to release them, permanently blocking every later ack.
        //
        // This defer only ever releases the registration above, never the
        // cursor itself. An earlier version also force-acked the cursor
        // here whenever this call exited without handing a response to its
        // caller — but the operation can have genuinely SUCCEEDED at the
        // broker while THIS call still fails for an unrelated reason (e.g.
        // the `attachAndReplay()` right after a successful/replayed
        // `service.send()` throws on its own transient RPC hiccup). Acking
        // in that case tells the broker it may prune the completed
        // operation (the helper only retains completions above the acked
        // cursor) even though the caller never received the result — and
        // the queued-send retry path reuses the same operationKey on
        // non-JSONRPC failures, expecting the broker to still have it
        // cached. Two paths actually ack a cursor now: the success return
        // below, via `durableConsumptionAcknowledgement`, once the caller
        // consumes it; and the terminal-JSON-RPC-error branch below, which
        // acks immediately — unlike an incidental local failure, a
        // `result.error` IS this operationKey's final outcome, so no
        // retry with the same key is coming to ack it later.
        beginAwaitingOperationCompletion(operationKey)
        defer {
            endAwaitingOperationCompletion(operationKey)
        }
        try await beforeRequestHandoff(generation)
        guard !isConnectionTerminated(), currentBrokerGeneration == generation else {
            throw CancellationError()
        }
        try onRequestHandoff()
        while true {
            let result = try await service.send(ACPBrokerSendParams(
                brokerId: brokerId,
                generation: generation,
                operationKey: operationKey,
                method: request.method,
                params: params
            ))
            markPendingOutboundRequest(id: result.requestId.jsonRPCID)
            do {
                try await attachAndReplay()
            } catch {
                // `service.send` has already returned a final outcome. The
                // operation is therefore durable at the broker even though
                // this client could not replay its completion cursor.
                // Preserve both successful results (which callers using
                // stable keys may retry) and terminal JSON-RPC errors (which
                // fallback paths must eventually consume). Failures thrown
                // by `service.send` itself never receive this classification.
                if result.error != nil
                    || result.pending != true
                    || result.result != nil {
                    throw ACPBrokerDurableCompletionReplayError(
                        outcome: ACPBrokerRPCOutcome(
                            result: result.result,
                            error: result.error
                        ),
                        underlying: error
                    )
                }
                throw error
            }
            if let error = result.error {
                clearPendingOutboundRequest(id: result.requestId.jsonRPCID)
                // Ordinary terminal errors settle this key. Review rejection
                // events are consumed individually by dispatch: their response
                // can arrive after a newer same-key success, whose cursor and
                // preregistration still belong to its successful consumer.
                if ACPCodexHookReviewError.classify(error) == nil,
                   let cursor = currentOperationCompletionCursor(for: operationKey) {
                    ackOperationCompletion(operationKey: operationKey, cursor: cursor)
                }
                throw ACPClientError.jsonrpc(error)
            }
            if result.pending == true && result.result == nil {
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            clearPendingOutboundRequest(id: result.requestId.jsonRPCID)
            let cursor = currentOperationCompletionCursor(for: operationKey)
            var response = ACPResponse(
                body: try (result.result ?? .null).data,
                durableConsumptionAcknowledgement: { [weak self] in
                    if let cursor {
                        self?.ackOperationCompletion(operationKey: operationKey, cursor: cursor)
                    }
                }
            )
            response.updatesYieldedBefore = stateLock.withLock { operationCompletionUpdateCounts[operationKey]?.count }
            return response
        }
    }

    public func notify(_ request: ACPRequest) async throws {
        if let raw = rawTransport {
            try await raw.notify(method: request.method, params: ACPBrokerJSONValue(encodable: request.params))
            return
        }
        let generation = try currentGeneration()
        _ = try await service.notify(ACPBrokerNotifyParams(
            brokerId: brokerId,
            generation: generation,
            method: request.method,
            params: try ACPBrokerJSONValue(encodable: request.params)
        ))
        try await attachAndReplay()
    }

    public func respondToPermission(id: JSONRPCID, response: ACPPermissionResponse) {
        respond(id: id, value: response)
    }

    public func respondToQuestion(id: JSONRPCID, response: ACPQuestionResponse) {
        respond(id: id, value: response)
    }

    public func respondToPlan(id: JSONRPCID, response: ACPCursorPlanResponse) {
        respond(id: id, value: response)
    }

    public func respondToElicitation(
        id: JSONRPCID,
        result: Result<ACPElicitationResponse, JSONRPCError>
    ) {
        switch result {
        case .success(let response):
            respond(id: id, value: response)
        case .failure(let error):
            respond(id: id, error: error)
        }
    }

    public func respondToFileRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {
        respondToRawResult(id: id, result: result)
    }

    public func respondToTerminalRequest(id: JSONRPCID, result: Result<Data, JSONRPCError>) {
        respondToRawResult(id: id, result: result)
    }

    @discardableResult
    public func respondToMCPMessage(id: JSONRPCID, result: Result<Data, JSONRPCError>) async -> Bool {
        do {
            switch result {
            case .success(let data):
                try await respond(id: id, result: ACPBrokerJSONValue(data: data), error: nil)
            case .failure(let error):
                try await respond(id: id, result: nil, error: error)
            }
            return true
        } catch {
            return false
        }
    }

    public func hasPendingOutboundRequest(id: JSONRPCID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingOutboundRequestIds.contains(id)
    }

    /// Checks immutable constructor inputs before a preview can open its adapter.
    public func validateV2PreviewLaunch(sessionId: String, agentId: String, approvalMode: String) throws {
        guard rawTransport != nil, self.sessionId.utf8.elementsEqual(sessionId.utf8), args.isEmpty else {
            throw ACPClientError.decoding("Preview requires a fresh raw-v2 launch")
        }
        switch agentId {
        case "codex":
            guard approvalMode == "read-only", env["INITIAL_AGENT_MODE"] == approvalMode else {
                throw ACPClientError.decoding("Preview requires the qualified Codex approval mode")
            }
        case "claude":
            guard approvalMode == "default" else { throw ACPClientError.decoding("Preview requires the qualified Claude approval mode") }
        default: throw ACPClientError.decoding("Preview adapter has not been qualified")
        }
    }

    /// Closes only a source this raw client freshly opened and still owns.
    /// Returns false when cleanup detaches or cannot establish current authority.
    public func endFreshV2Preview(authorize: @escaping @Sendable () async -> Bool,
        handoffAuthorized: @escaping @Sendable () -> Bool) async -> Bool {
        guard let rawTransport else { return false }
        return await rawTransport.stopFreshPreview(authorize: authorize, handoffAuthorized: handoffAuthorized)
    }

    public func shutdown() async {
        if let raw = rawTransport { await raw.stop(close: true)
        return }
        // Mark terminated BEFORE anything else, not after: the background
        // poller's `service.attach()` call goes through `RemoteHelperClient`,
        // which waits on the helper's stdio pipe with no read timeout. If
        // the helper or broker is wedged, awaiting that poller here would
        // hang shutdown() forever and the close RPC below would never even
        // be attempted. `attachAndReplay()`'s `isConnectionTerminated()`
        // guard (see there) already makes any such in-flight response safe
        // to ignore whenever it eventually resolves, so there's nothing to
        // gain from waiting for it — only cancel and move on.
        markTerminated(request: .close)
        cancelBackgroundPolling()
        if let generation = try? currentGeneration() {
            _ = try? await service.close(ACPBrokerCloseParams(brokerId: brokerId, generation: generation))
        }
        finishStreams()
    }

    public func detach() async {
        if let raw = rawTransport { await raw.stop(close: false)
        return }
        markTerminated(request: .detach)
        cancelBackgroundPolling()
        if let generation = try? currentGeneration() {
            _ = try? await service.detach(ACPBrokerDetachParams(brokerId: brokerId, generation: generation))
        }
        finishStreams()
    }

    /// Marks the connection as permanently done. Every path that ends
    /// streaming (explicit shutdown/detach, an `adapter/exit` replayed
    /// mid-`attachAndReplay`, or the poll loop's own error handler) sets
    /// this, so it's the one flag that reliably reflects whether the
    /// connection is dead — including the startup-exit ordering where
    /// `attachAndReplay()` inside `start()` replays `adapter/exit` and
    /// marks termination *before* `start()` reaches `startBackgroundPolling()`.
    /// Without this flag, `startBackgroundPolling()` would still create a
    /// fresh poller for the already-dead connection, since the exit
    /// handler's own `cancelBackgroundPolling()` call has nothing to cancel
    /// yet at that point. Idempotent — safe to call more than once.
    private func markTerminated(request: TerminationRequest? = nil) {
        stateLock.lock()
        isTerminated = true
        if request == .close || terminationRequest == nil {
            terminationRequest = request
        }
        pendingDurableStates.removeAll()
        stateLock.unlock()
    }

    private func checkTermination(afterOpening opened: ACPBrokerOpenResult) async throws {
        guard isConnectionTerminated() else { return }
        await cleanUpLateOpen(generation: opened.snapshot.metadata.generation)
        throw CancellationError()
    }

    private func cleanUpLateOpen(generation: ACPBrokerGeneration) async {
        let request = currentTerminationRequest()
        switch request {
        case .close:
            _ = try? await service.close(ACPBrokerCloseParams(brokerId: brokerId, generation: generation))
        case .detach, nil:
            _ = try? await service.detach(ACPBrokerDetachParams(brokerId: brokerId, generation: generation))
        }
    }

    private func currentTerminationRequest() -> TerminationRequest? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return terminationRequest
    }

    private func finishStreams() {
        markTerminated()
        updatesCont.finish()
        permsCont.finish()
        cancelRequestsCont.finish()
        questionsCont.finish()
        plansCont.finish()
        elicitationsCont.finish()
        elicitationCompletionsCont.finish()
        filesCont.finish()
        terminalsCont.finish()
        mcpMessagesCont.finish()
        authStatusCont.finish()
        quotaStatusCont.finish()
    }

    @discardableResult
    private func validateLegacyContext(_ snapshot: ACPBrokerSnapshot) throws {
        guard snapshot.metadata.wireContext == nil || snapshot.metadata.wireContext == .legacyV1 else {
            throw ACPClientError.decoding("Legacy broker received a raw wire context")
        }
    }

    private func attachAndReplay() async throws -> ACPBrokerSnapshot {
        let generation = try currentGeneration()
        while true {
            let cursors = stateLock.withLock {
                (acknowledgedCursor, max(acknowledgedCursor, replayCursor))
            }
            guard !isConnectionTerminated() else { throw CancellationError() }
            let attached = try await service.attach(ACPBrokerAttachParams(
                brokerId: brokerId,
                generation: generation,
                acknowledgedCursor: cursors.0,
                replayAfterCursor: cursors.1,
                maxReplayBytes: 1024 * 1024,
                snapshotOnLastPageOnly: true
            ))
            // An in-flight helper call can finish after shutdown. Never let
            // its snapshot or replay revive a terminated connection.
            if isConnectionTerminated() {
                if let snapshot = attached.snapshot { return snapshot }
                throw CancellationError()
            }
            if let snapshot = attached.snapshot { try validateLegacyContext(snapshot) }
            if let snapshot = attached.snapshot, !setSnapshot(snapshot) { return snapshot }
            // Each page supplies lightweight IDs, so resolved requests can
            // be filtered without repeating the full pending payloads.
            let pendingRequestIds = attached.pendingRequestIds.map(Set.init)
                ?? attached.snapshot.map { Set($0.pendingRequests.map(\.requestId)) }
            for event in attached.events {
                dispatch(event, pendingRequestIds: pendingRequestIds)
            }
            // Publish the delivery cursor only after the entire page has
            // been dispatched, so overlapping replay calls cannot skip it.
            if let last = attached.events.last?.cursor {
                stateLock.withLock { replayCursor = max(replayCursor, last) }
            }
            if attached.hasMoreEvents == true,
               let last = attached.events.last?.cursor, last > cursors.1 {
                await Task.yield()
                continue
            }
            guard let snapshot = attached.snapshot else {
                throw ACPClientError.decoding("broker replay ended without a snapshot")
            }
            for request in snapshot.pendingRequests {
                dispatchPendingRequest(request, cursor: snapshot.acknowledgedCursor)
            }
            releaseRejectedRegistrations(after: snapshot)
            return snapshot
        }
    }

    private func isConnectionTerminated() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isTerminated
    }

    /// Runs for the whole connection lifetime (`start()` through
    /// `shutdown()`/`detach()`), not just while a turn is active — see the
    /// doc comment on `defaultBackgroundPollIdleIntervalNanoseconds` for why
    /// a poll-only-while-active loop isn't enough. Idempotent: a second call
    /// while a loop is already running is a no-op.
    private func startBackgroundPolling() {
        stateLock.lock()
        if isTerminated || backgroundPollingTask != nil {
            stateLock.unlock()
            return
        }
        backgroundPollingTask = Task { [weak self] in
            await self?.runBackgroundPolling()
        }
        stateLock.unlock()
    }

    private func runBackgroundPolling() async {
        defer { clearBackgroundPollingTask() }
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: currentBackgroundPollIntervalNanoseconds())
                _ = try await attachAndReplay()
            } catch is CancellationError {
                return
            } catch {
                finishStreams()
                return
            }
        }
    }

    private func currentBackgroundPollIntervalNanoseconds() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return turnState.needsActiveTurnPolling
            ? backgroundPollActiveIntervalNanoseconds
            : backgroundPollIdleIntervalNanoseconds
    }

    /// Requests cancellation without waiting for the current iteration to
    /// unwind — `Task.cancel()` can't interrupt an in-flight, non-
    /// cancellation-aware `attachAndReplay()` anyway (see
    /// `isConnectionTerminated()`'s doc comment in `attachAndReplay()`), so
    /// there's nothing to gain from awaiting it, and awaiting a helper RPC
    /// with no read timeout would risk hanging the caller forever. Safe to
    /// call from *inside* the poller's own task too (the `adapter/exit`
    /// handler runs synchronously as part of `runBackgroundPolling()`'s own
    /// `attachAndReplay()` call) since it never awaits the task it cancels.
    private func cancelBackgroundPolling() {
        stateLock.lock()
        let task = backgroundPollingTask
        backgroundPollingTask = nil
        stateLock.unlock()
        task?.cancel()
    }

    private func clearBackgroundPollingTask() {
        stateLock.lock()
        backgroundPollingTask = nil
        stateLock.unlock()
    }

    /// Adapter notifications whose dispatch can hand a
    /// `durableConsumptionAcknowledgement` to a consumer, i.e. the ones whose
    /// cursor has to be protected from premature acknowledgement. Keep in
    /// sync with `dispatchAdapterNotification(method:params:cursor:sessionUpdates:)`: a
    /// durable method missing here loses its durability guarantee, while a
    /// non-durable method listed here would never be released and would
    /// block every later ack forever.
    private static let durableAdapterNotificationMethods: Set<String> = [
        "session/update",
        ACPOpenCodeChildUpdate.method,
        "_auth/status_update",
        "auth/status_update"
    ]

    /// Marks the event as dispatched AND claims its durable-cursor
    /// protection in one `stateLock` critical section — deliberately, not
    /// incidentally.
    ///
    /// Splitting the two (mark here, protect down in the per-kind handler)
    /// leaves a window where the cursor is already visible as "dispatched"
    /// but not yet protected. The background poller and a foreground broker
    /// RPC routinely replay overlapping event ranges, so the other call can
    /// land in exactly that window: it sees the cursor as dispatched, skips
    /// it, moves on to a later event, and a consumer's acknowledgement of
    /// that later cursor advances the broker's acknowledged cursor past this
    /// one while nothing has consumed it yet — the durability loss the
    /// durable-ack design exists to prevent.
    ///
    /// Protection is therefore claimed optimistically for every kind that
    /// *can* hand out an acknowledgement, and released again (see
    /// `releaseUnconsumedDurableCursor`) by the handlers that turn out to
    /// have nothing to deliver.
    private func dispatch(_ event: ACPBrokerEvent, pendingRequestIds: Set<String>? = nil) {
        // Decoded before the lock so that the updates are counted in the same
        // critical section that claims the cursor (see below).
        let sessionUpdates: [ACPSessionUpdateParams]? = if case .adapterNotification(let method, let params) = event.kind {
            Self.sessionUpdates(method: method, params: params)
        } else {
            nil
        }
        let quotaStatus: ACPQuotaStatus? = if case .adapterNotification(ACPQuotaStatus.updateMethod, let params) = event.kind {
            try? JSONDecoder().decode(ACPQuotaStatus.self, from: params.data)
        } else {
            nil
        }
        stateLock.lock()
        guard !isTerminated else {
            stateLock.unlock()
            return
        }
        if dispatchedEventCursors.contains(event.cursor) {
            stateLock.unlock()
            return
        }
        dispatchedEventCursors.insert(event.cursor)
        // Counted and yielded as the cursor is claimed, in one critical
        // section: a concurrent replay that skips this cursor and records a
        // later completion (`ACPResponse.updatesYieldedBefore`) then finds
        // these updates both counted and ahead of any later update on the
        // stream, whose position is what the runner classifies them by.
        // Yielding never runs the consumer inline, so it is safe under the lock.
        if let sessionUpdates, !sessionUpdates.isEmpty {
            _yieldedUpdateCount += sessionUpdates.count
            let cursor = event.cursor
            let ack: ACPDurableConsumptionAcknowledgement = { [weak self] in
                self?.ackDurableEvent(cursor: cursor)
            }
            // The last update of a frame acks its cursor.
            for (offset, update) in sessionUpdates.enumerated() {
                updatesCont.yield(.init(
                    sessionId: update.sessionId,
                    update: update.update,
                    durableConsumptionAcknowledgement: offset == sessionUpdates.count - 1 ? ack : nil
                ))
            }
        }
        // Each snapshot replaces the last, so the poller and a replay racing
        // on overlapping pages must not let an older cursor publish last.
        if let quotaStatus, latestQuotaStatusCursor.map({ $0 < event.cursor }) ?? true {
            latestQuotaStatusCursor = event.cursor
            quotaStatusCont.yield(ACPQuotaStatusUpdate(quotaStatus))
        }
        switch event.kind {
        case .adapterNotification(let method, _):
            if Self.durableAdapterNotificationMethods.contains(method) {
                unacknowledgedDurableEventCursors.insert(event.cursor)
            }
        case .operationCompleted(let operationKey, let outcome):
            inFlightPromptOperationKeys.remove(operationKey)
            operationCompletionCursors[operationKey] = max(operationCompletionCursors[operationKey] ?? event.cursor, event.cursor)
            if let error = outcome.error, ACPCodexHookReviewError.classify(error) != nil {
                if preRegisteredOperationKeyRefCounts[operationKey] != nil {
                    reviewRejectionsAwaitingSnapshot[operationKey] = max(reviewRejectionsAwaitingSnapshot[operationKey] ?? event.cursor, event.cursor)
                }
                break
            }
            if operationCompletionUpdateCounts[operationKey].map({ $0.cursor < event.cursor }) ?? true {
                operationCompletionUpdateCounts[operationKey] = (event.cursor, _yieldedUpdateCount)
            }
            // Protect this cursor from `ackAfterEarlierDurableEvents`
            // immediately, at the moment ANY caller observes it — not only
            // once `send()`'s own retry loop gets around to noticing it.
            // With the background poller now running continuously
            // (previously it only ran during an adopted session's active
            // turn), it can dispatch this same event on a call completely
            // independent of the `send()` call that's actually waiting on
            // it. In the window before that `send()` call catches up, a
            // later durable event (e.g. the next streamed chunk) could
            // otherwise be acked immediately — `ackAfterEarlierDurableEvents`
            // only defers when it already knows an earlier cursor is
            // unconsumed — advancing `acknowledgedCursor` past this one
            // before its response was ever handed back.
            //
            // Only do this when `send()` actually registered interest in
            // this operationKey (see `beginAwaitingOperationCompletion`):
            // an adopted broker's replay can include a completion for an
            // operationKey nothing here will ever call `send()` for again,
            // and protecting that unconditionally would leave it
            // "unacknowledged" forever with no call left to release it,
            // permanently blocking every later ack.
            if awaitedOperationKeyRefCounts[operationKey] != nil {
                unacknowledgedDurableEventCursors.insert(event.cursor)
            }
            if preRegisteredOperationKeyRefCounts[operationKey] != nil,
               preRegisteredOperationCompletions[operationKey].map({ $0.cursor < event.cursor }) ?? true {
                preRegisteredOperationCompletions[operationKey] = (outcome, event.cursor)
                preRegisteredOperationTerminalOutcomes[operationKey] = outcome
            }
        default:
            break
        }
        stateLock.unlock()
        if case .operationCompleted(_, let outcome) = event.kind,
           let error = outcome.error, ACPCodexHookReviewError.classify(error) != nil {
            // Retain any replacement authority and its registration. Only this
            // no-execution event was consumed; earlier durable events still gate ACK.
            ackDurableEvent(cursor: event.cursor)
        }
        onEventDispatchedForTesting?(event.cursor)

        switch event.kind {
        case .adapterNotification(let method, let params):
            dispatchAdapterNotification(method: method, params: params, cursor: event.cursor, sessionUpdates: sessionUpdates)
        case .pendingRequest(let request):
            if let pendingRequestIds, !pendingRequestIds.contains(request.requestId) {
                return
            }
            dispatchPendingRequest(request, cursor: event.cursor)
        case .turnStateChanged(let state):
            setTurnState(state)
        default:
            // `.operationCompleted` is fully handled above, under the same
            // lock that claimed its protection.
            break
        }
    }

    /// Drops the durable protection `dispatch(_:)` claimed up front for a
    /// notification that turned out to carry nothing to deliver — a payload
    /// that fails to decode, or an OpenCode child update that normalizes to
    /// zero updates. No consumer ever receives an acknowledgement for those,
    /// so leaving the cursor protected would defer every later ack forever.
    /// Flushes whatever already deferred behind it.
    private func releaseUnconsumedDurableCursor(_ cursor: ACPBrokerEventCursor) {
        stateLock.lock()
        let wasProtected = unacknowledgedDurableEventCursors.remove(cursor) != nil
        stateLock.unlock()
        guard wasProtected else { return }
        flushDeferredOrderedAcks()
    }

    /// The session updates a notification carries: `session/update`, and an
    /// OpenCode child update normalized to the standard shapes. Nil for other
    /// methods; empty when the payload carries none.
    private static func sessionUpdates(method: String, params: ACPBrokerJSONValue) -> [ACPSessionUpdateParams]? {
        switch method {
        case "session/update":
            return (try? JSONDecoder().decode(ACPSessionUpdateFrame.self, from: params.data))?.updates ?? []
        case ACPOpenCodeChildUpdate.method:
            return (try? params.data).map { ACPOpenCodeChildUpdate.normalize(params: $0) } ?? []
        default:
            return nil
        }
    }

    /// `sessionUpdates` are the notification's updates, which `dispatch(_:)`
    /// already counted and yielded when it claimed the cursor.
    private func dispatchAdapterNotification(
        method: String,
        params: ACPBrokerJSONValue,
        cursor: ACPBrokerEventCursor,
        sessionUpdates: [ACPSessionUpdateParams]?
    ) {
        switch method {
        case "session/update", ACPOpenCodeChildUpdate.method:
            // A frame that carried no update has nothing to ack it.
            if sessionUpdates?.isEmpty ?? true { releaseUnconsumedDurableCursor(cursor) }
        case "elicitation/complete":
            if let decoded = try? JSONDecoder().decode(ACPElicitationCompleteParams.self, from: params.data) {
                elicitationCompletionsCont.yield(decoded)
            }
        case "$/cancel_request":
            if let decoded = try? JSONDecoder().decode(ACPCancelRequestParams.self, from: params.data) {
                cancelRequestsCont.yield(decoded.id)
            }
        case "_auth/status_update":
            guard let decoded = try? JSONDecoder().decode(ACPAuthStatusUpdateParams.self, from: params.data) else {
                releaseUnconsumedDurableCursor(cursor)
                return
            }
            authStatusCont.yield(.init(
                status: decoded.authStatus,
                durableConsumptionAcknowledgement: { [weak self] in
                    self?.ackDurableEvent(cursor: cursor)
                }
            ))
        case "auth/status_update":
            guard let status = (try? JSONDecoder().decode(ACPAuthState.self, from: params.data))?.status else {
                releaseUnconsumedDurableCursor(cursor)
                return
            }
            authStatusCont.yield(.init(
                status: status,
                isStandard: true,
                durableConsumptionAcknowledgement: { [weak self] in
                    self?.ackDurableEvent(cursor: cursor)
                }
            ))
        case "adapter/exit":
            cancelBackgroundPolling()
            finishStreams()
        default:
            break
        }
    }

    private func dispatchPendingRequest(_ request: ACPBrokerPendingRequest, cursor: ACPBrokerEventCursor) {
        guard let id = request.adapterRequestId.jsonRPCID else { return }
        stateLock.lock()
        guard !isTerminated else {
            stateLock.unlock()
            return
        }
        if pendingInboundCursors[id] != nil {
            stateLock.unlock()
            return
        }
        pendingInboundCursors[id] = cursor
        stateLock.unlock()

        // A broker files `mcp/message` under whatever kind its name suggests,
        // so it is recognized by method rather than kind.
        if case .object(let object) = request.payload, object["method"] == .string("mcp/message") {
            let payload = pendingRequestParamsPayload(request.payload)
            if let params = try? JSONDecoder().decode(ACPMCPMessageParams.self, from: payload.data) {
                mcpMessagesCont.yield(.init(id: id, params: params))
            } else {
                respond(id: id, error: .init(code: -32602, message: "Invalid params", data: nil))
            }
            return
        }

        switch request.kind {
        case .permission:
            let payload = pendingRequestParamsPayload(request.payload)
            if let params = try? JSONDecoder().decode(ACPPermissionRequestParams.self, from: payload.data) {
                permsCont.yield((id, params))
            }
        case .question:
            let payload = pendingRequestParamsPayload(request.payload)
            if let params = try? JSONDecoder().decode(ACPQuestionRequestParams.self, from: payload.data) {
                questionsCont.yield(.init(id: id, params: params))
            }
        case .plan:
            let payload = pendingRequestParamsPayload(request.payload)
            if let params = try? JSONDecoder().decode(ACPCursorCreatePlanParams.self, from: payload.data) {
                plansCont.yield(.init(id: id, params: params))
            } else {
                respond(id: id, error: .init(code: -32602, message: "Invalid params", data: nil))
            }
        case .cursorExtension:
            dispatchCursorExtensionRequest(id: id, payload: request.payload)
        case .elicitation:
            let payload = pendingRequestParamsPayload(request.payload)
            if let params = try? JSONDecoder().decode(ACPElicitationRequestParams.self, from: payload.data) {
                elicitationsCont.yield(.init(id: id, params: params))
            }
        case .file:
            dispatchFileRequest(id: id, payload: request.payload)
        case .terminal:
            dispatchTerminalRequest(id: id, payload: request.payload)
        }
    }

    private func pendingRequestParamsPayload(_ payload: ACPBrokerJSONValue) -> ACPBrokerJSONValue {
        guard
            case .object(let object) = payload,
            object["method"] != nil,
            let params = object["params"]
        else {
            return payload
        }
        return params
    }

    private func dispatchFileRequest(id: JSONRPCID, payload: ACPBrokerJSONValue) {
        guard
            case .object(let object) = payload,
            case .string(let method)? = object["method"],
            let params = object["params"]
        else { return }
        switch method {
        case "fs/read_text_file":
            if let decoded = try? JSONDecoder().decode(ACPFsReadParams.self, from: params.data) {
                filesCont.yield(.read(id: id, params: decoded))
            }
        case "fs/write_text_file":
            if let decoded = try? JSONDecoder().decode(ACPFsWriteParams.self, from: params.data) {
                filesCont.yield(.write(id: id, params: decoded))
            }
        default:
            break
        }
    }

    private func dispatchCursorExtensionRequest(id: JSONRPCID, payload: ACPBrokerJSONValue) {
        guard
            case .object(let object) = payload,
            case .string(let method)? = object["method"],
            let params = object["params"]
        else {
            respond(id: id, error: .init(code: -32602, message: "Invalid params", data: nil))
            return
        }

        switch method {
        case "cursor/update_todos":
            guard let decoded = try? JSONDecoder().decode(ACPCursorUpdateTodosParams.self, from: params.data) else {
                respond(id: id, error: .init(code: -32602, message: "Invalid params", data: nil))
                return
            }
            respond(id: id, value: ACPCursorUpdateTodosResponse(outcome: .init(todos: mergedCursorTodos(for: decoded))))
        case "cursor/task":
            guard let decoded = try? JSONDecoder().decode(ACPCursorTaskParams.self, from: params.data) else {
                respond(id: id, error: .init(code: -32602, message: "Invalid params", data: nil))
                return
            }
            respond(id: id, value: ACPCursorTaskResponse(
                outcome: .init(agentId: decoded.agentId, durationMs: decoded.durationMs)
            ))
        case "cursor/generate_image":
            respond(
                id: id,
                error: .init(
                    code: -32000,
                    message: "cursor/generate_image is not supported",
                    data: nil
                )
            )
        default:
            respond(id: id, error: .init(code: -32601, message: "Method not found", data: nil))
        }
    }

    private func mergedCursorTodos(for params: ACPCursorUpdateTodosParams) -> [ACPCursorTodo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let todos = params.mergedTodos(with: cursorTodosByToolCallId[params.toolCallId] ?? [])
        cursorTodosByToolCallId[params.toolCallId] = todos
        return todos
    }

    private func dispatchTerminalRequest(id: JSONRPCID, payload: ACPBrokerJSONValue) {
        guard
            case .object(let object) = payload,
            case .string(let method)? = object["method"],
            let params = object["params"]
        else { return }
        switch method {
        case "cursor/create_plan":
            guard let decoded = try? JSONDecoder().decode(ACPCursorCreatePlanParams.self, from: params.data) else {
                respond(id: id, error: .init(code: -32602, message: "Invalid params", data: nil))
                return
            }
            plansCont.yield(.init(id: id, params: decoded))
        case "cursor/update_todos", "cursor/task", "cursor/generate_image":
            dispatchCursorExtensionRequest(id: id, payload: payload)
        case "terminal/create":
            if let decoded = try? JSONDecoder().decode(ACPTerminalCreateParams.self, from: params.data) {
                terminalsCont.yield(.create(id: id, params: decoded))
            }
        case "terminal/output":
            if let decoded = try? JSONDecoder().decode(ACPTerminalOutputParams.self, from: params.data) {
                terminalsCont.yield(.output(id: id, params: decoded))
            }
        case "terminal/wait_for_exit":
            if let decoded = try? JSONDecoder().decode(ACPTerminalIdParams.self, from: params.data) {
                terminalsCont.yield(.waitForExit(id: id, params: decoded))
            }
        case "terminal/kill":
            if let decoded = try? JSONDecoder().decode(ACPTerminalIdParams.self, from: params.data) {
                terminalsCont.yield(.kill(id: id, params: decoded))
            }
        case "terminal/release":
            if let decoded = try? JSONDecoder().decode(ACPTerminalIdParams.self, from: params.data) {
                terminalsCont.yield(.release(id: id, params: decoded))
            }
        default:
            break
        }
    }

    private func respond<T: Encodable & Sendable>(id: JSONRPCID, value: T) {
        do {
            respondToRawResult(id: id, result: .success(try JSONEncoder().encode(value)))
        } catch {
            respondToRawResult(id: id, result: .failure(.init(
                code: -32603,
                message: "response could not be encoded: \(error.localizedDescription)",
                data: nil
            )))
        }
    }

    /// Answers an adapter's `fs`/`terminal` request, and answers it *somehow*
    /// even when the intended reply cannot be delivered.
    ///
    /// The payload here is whatever the adapter asked for, which for an
    /// unbounded `fs/read_text_file` is an entire file — so delivery can fail
    /// on size where nothing else would. Dropping that failure, as this did,
    /// leaves the adapter waiting on a request that will never be answered and
    /// the turn stalled with no indication why. A JSON-RPC error is a poor
    /// answer but an answer: the adapter can report it, retry with `line` and
    /// `limit`, or give up, none of which it can do while blocked.
    private func respondToRawResult(id: JSONRPCID, result: Result<Data, JSONRPCError>) {
        Task { [weak self] in
            guard let self else { return }
            do {
                switch result {
                case .success(let data):
                    try await self.respond(id: id, result: ACPBrokerJSONValue(data: data), error: nil)
                case .failure(let error):
                    try await self.respond(id: id, result: nil, error: error)
                }
            } catch {
                let undeliverable = JSONRPCError(
                    code: -32603,
                    message: "response could not be delivered: \(error.localizedDescription)",
                    data: nil
                )
                try? await self.respond(id: id, result: nil, error: undeliverable)
            }
        }
    }

    private func respond(id: JSONRPCID, error: JSONRPCError) {
        respondToRawResult(id: id, result: .failure(error))
    }

    private func respond(id: JSONRPCID, result: ACPBrokerJSONValue?, error: JSONRPCError?) async throws {
        let generation = try currentGeneration()
        _ = try await service.respond(ACPBrokerRespondParams(
            brokerId: brokerId,
            generation: generation,
            requestId: ACPBrokerJSONValue(jsonRPCID: id),
            operationKey: nextOperationKey(method: "respond"),
            result: result,
            error: error
        ))
        let cursor = stateLock.withLock { pendingInboundCursors.removeValue(forKey: id) }
        if let cursor {
            ackAfterEarlierDurableEvents(cursor: cursor)
        }
    }

    private func ack(cursor: ACPBrokerEventCursor) {
        Task { [weak self] in
            guard let self, let generation = try? self.currentGeneration() else { return }
            do {
                _ = try await self.service.ack(ACPBrokerAckParams(
                    brokerId: self.brokerId,
                    generation: generation,
                    cursor: cursor
                ))
            } catch {
                return
            }
            let shouldDrainDurableStates = self.stateLock.withLock {
                self.acknowledgedCursor = max(self.acknowledgedCursor, cursor)
                return self.enqueueDurableStateLocked()
            }
            if shouldDrainDurableStates {
                self.drainDurableStateCallbacks()
            }
            self.flushDeferredOrderedAcks()
        }
    }

    private func ackDurableEvent(cursor: ACPBrokerEventCursor) {
        stateLock.lock()
        unacknowledgedDurableEventCursors.remove(cursor)
        stateLock.unlock()
        ackAfterEarlierDurableEvents(cursor: cursor)
    }

    private func ackOperationCompletion(
        operationKey: ACPBrokerOperationKey,
        cursor: ACPBrokerEventCursor
    ) {
        stateLock.lock()
        if preRegisteredOperationCompletions[operationKey]?.cursor == cursor {
            preRegisteredOperationCompletions.removeValue(forKey: operationKey)
            preRegisteredOperationTerminalOutcomes.removeValue(forKey: operationKey)
            Self.decrementRefCount(&preRegisteredOperationKeyRefCounts, for: operationKey)
            Self.decrementRefCount(&awaitedOperationKeyRefCounts, for: operationKey)
        }
        unacknowledgedDurableEventCursors.remove(cursor)
        stateLock.unlock()
        ackAfterEarlierDurableEvents(cursor: cursor)
    }

    private func releaseRejectedRegistrations(after snapshot: ACPBrokerSnapshot) {
        stateLock.withLock {
            for (key, cursor) in reviewRejectionsAwaitingSnapshot where cursor <= snapshot.journalTail {
                let replacement = snapshot.operations.contains { operation in
                    guard operation.operationKey == key else { return false }
                    return operation.terminalOutcome?.error.map { ACPCodexHookReviewError.classify($0) == nil } ?? true
                }
                // A concurrent replay may have delivered success beyond this snapshot.
                if !replacement, preRegisteredOperationCompletions[key] == nil,
                   preRegisteredOperationTerminalOutcomes[key] == nil,
                   preRegisteredOperationKeyRefCounts[key] != nil {
                    Self.decrementRefCount(&preRegisteredOperationKeyRefCounts, for: key)
                    Self.decrementRefCount(&awaitedOperationKeyRefCounts, for: key)
                }
                reviewRejectionsAwaitingSnapshot.removeValue(forKey: key)
            }
        }
    }

    private func ackAfterEarlierDurableEvents(cursor: ACPBrokerEventCursor) {
        stateLock.lock()
        let shouldDefer = unacknowledgedDurableEventCursors.contains(where: { $0 < cursor })
        if shouldDefer {
            deferredOrderedAckCursors.insert(cursor)
            stateLock.unlock()
            return
        }
        stateLock.unlock()
        ack(cursor: cursor)
    }

    private func flushDeferredOrderedAcks() {
        let ready: [ACPBrokerEventCursor]
        stateLock.lock()
        ready = deferredOrderedAckCursors
            .filter { cursor in !unacknowledgedDurableEventCursors.contains(where: { $0 < cursor }) }
            .sorted()
        for cursor in ready {
            deferredOrderedAckCursors.remove(cursor)
        }
        stateLock.unlock()
        for cursor in ready {
            ack(cursor: cursor)
        }
    }

    @discardableResult
    private func setSnapshot(_ snapshot: ACPBrokerSnapshot) -> Bool {
        let changedTurnState: ACPBrokerTurnState?
        stateLock.lock()
        guard !isTerminated else {
            stateLock.unlock()
            return false
        }
        generation = snapshot.metadata.generation
        acknowledgedCursor = max(acknowledgedCursor, snapshot.acknowledgedCursor)
        initializeResult = snapshot.initializeResult ?? initializeResult
        remoteSessionResult = snapshot.remoteSessionResult ?? remoteSessionResult
        if let snapshotTodos = snapshot.cursorTodosByToolCallId {
            cursorTodosByToolCallId = snapshotTodos
        }
        inFlightPromptOperationKeys = Set(snapshot.operations.lazy
            .filter { $0.method == "session/prompt" && $0.terminalOutcome == nil }
            .map(\.operationKey))
        for operation in snapshot.operations {
            let id = operation.adapterRequestId.jsonRPCID
            if let terminalOutcome = operation.terminalOutcome {
                pendingOutboundRequestIds.remove(id)
                if preRegisteredOperationKeyRefCounts[operation.operationKey] != nil,
                   terminalOutcome.error.map({ ACPCodexHookReviewError.classify($0) == nil }) ?? true {
                    preRegisteredOperationTerminalOutcomes[operation.operationKey] = terminalOutcome
                }
            } else {
                pendingOutboundRequestIds.insert(id)
            }
        }
        if turnState != snapshot.turnState {
            turnState = snapshot.turnState
            changedTurnState = snapshot.turnState
        } else {
            changedTurnState = nil
        }
        let shouldDrainDurableStates = enqueueDurableStateLocked()
        stateLock.unlock()
        if shouldDrainDurableStates {
            drainDurableStateCallbacks()
        }
        if let changedTurnState, !isConnectionTerminated() {
            onTurnStateChanged?(changedTurnState)
        }
        return !isConnectionTerminated()
    }

    private func setTurnState(_ state: ACPBrokerTurnState) {
        stateLock.lock()
        guard !isTerminated else {
            stateLock.unlock()
            return
        }
        guard turnState != state else {
            stateLock.unlock()
            return
        }
        turnState = state
        stateLock.unlock()
        guard !isConnectionTerminated() else { return }
        onTurnStateChanged?(state)
    }

    private func currentGeneration() throws -> ACPBrokerGeneration {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let generation else { throw ACPClientError.notRunning }
        return generation
    }

    private func currentAcknowledgedCursor() -> ACPBrokerEventCursor {
        stateLock.lock()
        defer { stateLock.unlock() }
        return acknowledgedCursor
    }

    private func resetAcknowledgedCursor() {
        stateLock.lock()
        acknowledgedCursor = ACPBrokerEventCursor(rawValue: 0)
        replayCursor = ACPBrokerEventCursor(rawValue: 0)
        stateLock.unlock()
    }

    private func enqueueDurableStateLocked() -> Bool {
        guard let state = durableStateLocked(),
              state != lastQueuedDurableState else {
            return false
        }
        lastQueuedDurableState = state
        pendingDurableStates.append(state)
        guard !isDrainingDurableStates else {
            return false
        }
        isDrainingDurableStates = true
        return true
    }

    private func drainDurableStateCallbacks() {
        while true {
            stateLock.lock()
            guard !isTerminated else {
                pendingDurableStates.removeAll()
                isDrainingDurableStates = false
                stateLock.unlock()
                return
            }
            guard !pendingDurableStates.isEmpty else {
                isDrainingDurableStates = false
                stateLock.unlock()
                return
            }
            let state = pendingDurableStates.removeFirst()
            stateLock.unlock()
            guard !isConnectionTerminated() else { continue }
            onDurableStateChanged?(state)
        }
    }

    private func currentOperationCompletionCursor(for operationKey: ACPBrokerOperationKey) -> ACPBrokerEventCursor? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationCompletionCursors[operationKey]
    }

    private func markPendingOutboundRequest(id: JSONRPCID) {
        stateLock.lock()
        pendingOutboundRequestIds.insert(id)
        stateLock.unlock()
    }

    private func clearPendingOutboundRequest(id: JSONRPCID) {
        stateLock.lock()
        pendingOutboundRequestIds.remove(id)
        stateLock.unlock()
    }

    private func beginAwaitingOperationCompletion(_ operationKey: ACPBrokerOperationKey) {
        stateLock.lock()
        awaitedOperationKeyRefCounts[operationKey, default: 0] += 1
        stateLock.unlock()
    }

    private func endAwaitingOperationCompletion(_ operationKey: ACPBrokerOperationKey) {
        stateLock.lock()
        Self.decrementRefCount(&awaitedOperationKeyRefCounts, for: operationKey)
        stateLock.unlock()
    }

    private static func decrementRefCount(
        _ refCounts: inout [ACPBrokerOperationKey: Int],
        for operationKey: ACPBrokerOperationKey
    ) {
        guard let count = refCounts[operationKey] else { return }
        if count <= 1 {
            refCounts.removeValue(forKey: operationKey)
        } else {
            refCounts[operationKey] = count - 1
        }
    }

    private func nextOperationKey(method: String) -> ACPBrokerOperationKey {
        stateLock.lock()
        defer { stateLock.unlock() }
        nextOperationIndex += 1
        return ACPBrokerOperationKey(rawValue: "\(operationKeyPrefix):\(nextOperationIndex):\(method)")
    }

    private func cachedResponse(for method: String) -> ACPBrokerJSONValue? {
        stateLock.lock()
        defer { stateLock.unlock() }
        switch method {
        case "initialize":
            return initializeResult
        case "session/new", "session/load", "session/resume":
            return remoteSessionResult
        default:
            return nil
        }
    }

    private func durableStateLocked() -> ACPBrokerDurableState? {
        guard let generation else { return nil }
        return ACPBrokerDurableState(
            brokerId: brokerId,
            generation: generation,
            acknowledgedCursor: acknowledgedCursor
        )
    }
}

private struct AnyEncodableBrokerBox: Encodable {
    let value: Encodable

    package init(_ value: Encodable) {
        self.value = value
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}

private extension ACPBrokerTurnState {
    var needsActiveTurnPolling: Bool {
        switch self {
        case .sending, .streaming, .awaitingInput, .cancelling:
            return true
        case .idle, .completed, .ambiguous, .unknown:
            return false
        }
    }
}

private extension ACPBrokerAdapterRequestID {
    var jsonRPCID: JSONRPCID {
        .number(Int(rawValue))
    }
}

extension ACPBrokerJSONValue {
    public init(encodable value: Encodable?) throws {
        guard let value else {
            self = .null
            return
        }
        let data = try JSONEncoder().encode(AnyEncodableBrokerBox(value))
        try self.init(data: data)
    }

    public init(data: Data) throws {
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        try self.init(jsonObject: object)
    }

    public init(jsonObject: Any) throws {
        switch jsonObject {
        case is NSNull:
            self = .null
        case let value as NSNumber:
            // `JSONSerialization` boxes every JSON number *and* boolean as an
            // `NSNumber`. Bridging that to `Bool` (`as Bool`) succeeds for any
            // value equal to 0 or 1, so an integer `1` — e.g. `initialize`'s
            // `protocolVersion` — would be misread as `true`. JSON booleans are
            // backed by `CFBoolean`, which has a distinct `CFTypeID`; use it to
            // tell real booleans apart from numbers before mapping.
            if value.isJSONBoolean {
                self = .bool(value.boolValue)
            } else {
                self = .number(value.doubleValue)
            }
        case let value as String:
            self = .string(value)
        case let value as [Any]:
            self = .array(try value.map { try ACPBrokerJSONValue(jsonObject: $0) })
        case let value as [String: Any]:
            self = .object(try value.mapValues { try ACPBrokerJSONValue(jsonObject: $0) })
        default:
            throw ACPClientError.decoding("Unsupported broker JSON value: \(type(of: jsonObject))")
        }
    }

    public var jsonRPCID: JSONRPCID? {
        switch self {
        case .number(let value):
            return .number(Int(value))
        case .string(let value):
            return .string(value)
        default:
            return nil
        }
    }

    public init(jsonRPCID: JSONRPCID) {
        switch jsonRPCID {
        case .number(let value):
            self = .number(Double(value))
        case .string(let value):
            self = .string(value)
        }
    }
}
