import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasACP

@MainActor
public final class ACPSessionRunner {
    nonisolated public let session: ACPSession
    nonisolated public let connection: ACPConnection
    nonisolated public let persistence: ACPSessionPersistence
    /// LOCAL session id — our UUID assigned by `ACPSessionManager.createSession`,
    /// used as the persistence key in `ACPSessionStore`. The protocol-side
    /// (remote) session id lives on `session.remoteSessionId` and is what
    /// we pass to every `session/*` JSON-RPC call.
    nonisolated public let sessionId: String
    /// Absolute filesystem path of the worktree this session is anchored
    /// to. Distinct from `session.worktreeId`, which is a stable opaque
    /// identifier used for persistence. Every agent file request is
    /// validated against this path before being honoured.
    nonisolated public let worktreePath: String
    nonisolated public let remoteHost: String?
    nonisolated public let usesRemoteHostRegistry: Bool
    /// Single policy instance shared between the runner (where the agent's
    /// `requestPermission` resumes a continuation) and the UI (where the
    /// user's click resolves it). Storing it here is the single source of
    /// truth that previously caused the "tool calls stuck on pending"
    /// bug — the UI was creating its own copy with no continuation.
    nonisolated public let policy: ACPPermissionPolicy
    /// Key of the permission this session is parked on, or nil. Read by the
    /// manager when deciding whether a blocked child is still blocked on the
    /// same request.
    public var blockedPermissionRequestKey: String? {
        policy.pendingPermissionRequestID.map(ACPChildBlocker.requestKey)
    }
    /// Optional hook called before each agent file-write to check whether the
    /// target path has a live, dirty editor buffer. When it returns `true` a
    /// `systemNotice` is appended to the session so the user is aware the
    /// write landed on top of unsaved changes. `nil` disables the check.
    private let onDirtyCheck: ((String) -> Bool)?
    /// Optional hook used by the read handler to pull in-memory editor
    /// contents for an open dirty buffer, falling back to disk when the
    /// closure returns `nil`. Lets the agent see what the user sees.
    private let onLiveBufferRead: ((String) -> String?)?
    private let onUserCancel: (() -> Void)?
    /// Offered each `$/cancel_request` first; true when it withdrew a form.
    private let onCancelRequest: ((JSONRPCID) -> Bool)?
    /// Told of a `$/cancel_request` nothing pending claimed; its request may
    /// still arrive.
    private let onUnclaimedCancelRequest: ((JSONRPCID) -> Void)?
    /// Answers `mcp/message` for the servers Alas serves over this ACP
    /// connection. Without one, every message names an unavailable server.
    private let mcpMessageRouter: ACPMCPMessageRouter?
    /// `mcp/message` requests the router has not answered yet, with the
    /// server each names, so a `$/cancel_request` for one reaches its server.
    private var inFlightMCPMessages: [JSONRPCID: String] = [:]
    /// The MCP outcome of a `tools/call` an earlier app run started and never
    /// answered: a tool error, so the agent checks before calling it again.
    static let interruptedMCPToolCallOutcome = Data("""
    {"result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"Alas restarted while this tool call was running, so its outcome is unknown. Check whether it took effect before calling it again."}]}}
    """.utf8)
    /// Called with the id of a foreground prompt that stopped being active.
    private let onForegroundPromptEnded: ((Int) -> Void)?
    /// Called when the runner forces transcript tail-follow before recording
    /// a user prompt, so manager-owned scroll memory stays in sync with the
    /// runtime session state.
    private let onResumeTranscriptTail: (() -> Void)?
    /// The sanitized + extras-merged env the agent process itself was
    /// launched with. Used to seed the terminal host so agent-spawned
    /// commands inherit exactly the same view — including the stripped
    /// CLAUDECODE/CLAUDE_SESSION_ID markers that would otherwise leak
    /// back in via a re-augment from `ProcessInfo`.
    private let agentEnv: [String: String]
    private let ownerInstanceId: String?
    private let canWrite: () -> Bool
    private let validateLease: () async -> Bool
    private let leaseFenceProvider: () -> ACPSessionLeaseFence?
    /// Whether a new turn may start now. The manager installs its worktree
    /// operation gate here when it registers the runner.
    public var admitsNewTurns: () -> Bool = { true }
    /// Set by the manager when this runner's agent, adopted from its broker,
    /// runs an outdated built-in MCP server. The next idle point calls it
    /// once, before the queue drains (see `flushQueueIfIdle`).
    public var restartAgentWhenIdle: (() -> Void)?
    /// A pending idle restart held back because background children or an
    /// autonomous cycle were still running; retried when that work ends.
    private var restartAwaitsBackgroundWork = false
    private var backgroundWorkObservations: [ChangeSubscription] = []
    private let onAuthRequired: ((ACPSessionRunner, String) async -> Void)?
    private let onPersist: (() -> Void)?
    /// Fires only when a message row was actually written (a normal
    /// `persistIndices`/`persistFromIndex` commit, or a takeover-salvaged
    /// insert) — unlike `onPersist`, which also fires unconditionally on
    /// `stop()` for cross-process/lease notification even when nothing was
    /// written. Callers that track "last activity" want this one.
    private let onMessageActivity: (() -> Void)?
    private let onPromptWorkChanged: (() -> Void)?
    private let onSuccessfulTurn: @MainActor (NextPromptCompletedTurn) -> Void
    /// Whether a user turn asks the agent for its predicted follow-up prompt:
    /// suggestions are on with the agent as their source.
    private let requestsPredictedPrompt: @MainActor () -> Bool
    /// Fires on the main actor once per `sendNow` prompt whose RPC settled
    /// while it was still the active prompt. Recovery-context prompts and
    /// superseded prompts do not fire.
    private let onTurnCompleted: ((ACPTurnCompletion) -> Void)?
    /// Every turn that reached the agent, for usage history: each completed one, and one a steer superseded once its
    /// result arrives, which `onTurnCompleted` never reports.
    private let onTurnUsage: ((ACPTurnCompletion) -> Void)?
    /// Fires when this session's permission policy parks for a human. Only
    /// meaningful for a delegated child, whose parent is told; the manager
    /// decides that, not the runner.
    private let onPermissionBlocked: ((ACPChildBlocker) -> Void)?
    private var activePromptStartedAt: Int64?
    /// The client's `yieldedUpdateCount` when the active prompt started: updates past it belong to the turn.
    private var activePromptStreamStart = 0
    /// See `nextSentAt`.
    private var lastSentAt: Int64 = 0
    /// Where each recent prompt went out on the stream, by prompt id. Kept apart from `unreportedPrompts`, so a later
    /// prompt still bounds an earlier one's cost after it was reported or dropped.
    private var sentStreamStarts: [Int: Int] = [:]
    /// Prompts sent to the agent whose usage is not reported yet, by prompt id.
    private var unreportedPrompts: [Int: (startedAt: Int64, sentAt: Int64, streamStart: Int, model: String?, recovery: Bool)] = [:]
    /// Which of them reached the transport; see `takeUnreportedUsage`.
    private let promptHandoffs = PromptHandoffs()
    /// Finished prompts' usage, by prompt id, held until every prompt sent before them has reported: a session's
    /// turns are recorded in the order they were sent, each turn's cost being measured from the one before.
    private var heldUsage: [Int: ACPTurnCompletion] = [:]
    /// Updates `updatesTask` took off the stream; compared with the client's `yieldedUpdateCount`.
    private var dequeuedUpdateCount = 0
    /// Recent cost-bearing `usage_update`s by their position on the stream, so a turn's cost takes only those sent
    /// between its prompt and its result.
    private var costLog: [(index: Int, cost: ACPUsageInfo.Cost)] = []
    /// An autonomous cycle that finished outside any prompt, whose cost the adapter sends after finishing its task:
    /// reported as background usage once that cost is applied, or before the next prompt goes out with what arrived.
    private var pendingAutonomousUsage: (startedAt: Int64, streamStart: Int)?
    /// Autonomous cycles a prompt took over: running when one was sent, or started during one. Their spend is that
    /// prompt's, even once it is stopped and the cycle ends outside any prompt.
    private var takenOverCycles: Set<String> = []
    /// Where the update being applied came off the stream; nil outside a buffered apply.
    private var applyingStreamIndex: Int?
    private var activePromptDelegatedSource: ACPDelegatedPromptSource?
    /// A settling session's turn result, reported once the updates sent before it are applied (see
    /// `emitTurnCompleted`).
    private var turnCompletionAwaitingDrain: ACPTurnCompletion?
    /// Transcript message count when this turn's prompt was recorded. Bounds
    /// `emitTurnCompleted`'s search for the turn's own last agent message, so
    /// a turn whose output hasn't drained yet reports no text rather than the
    /// previous turn's.
    private var activePromptTranscriptFloor: Int?
    private let onQueuedPromptDispatchRegistration: (@MainActor (UUID) -> (@Sendable () -> Void)?)?
    private let onSessionTitleUpdated: ((String) -> Void)?
    /// The user's own prompt text each time one is recorded in the
    /// transcript. Delegated prompts are not the user's and are skipped.
    private let onUserPromptRecorded: ((String) -> Void)?
    private let localTitlesEnabled: @MainActor () -> Bool
    private let autoResumeAfterUsageLimit: @MainActor () -> Bool
    private let localTitleGenerator: @Sendable (String) async -> String?
    private var providerTitleRevision = 0
    private var localTitleAttempted = false
    private var localTitleTask: Task<Void, Never>? {
        willSet { session.nextPromptActivity.send() }
    }
    /// Fires whenever a live update may change what the agent has advertised
    /// as its models or thinking levels — an `availableModelsUpdate`, or a
    /// `sessionConfigOptionsUpdate` — with the normalized chip state. The
    /// initial `session/new`/`session/load` result is reported separately by
    /// whoever calls `attach`; this covers changes reported later on the
    /// same connection.
    private let onChipsObserved: ((_ agentId: String, _ chips: ACPChipState) -> Void)?
    private let onPersistedConfigOptionValues: (@MainActor ([String: ACPConfigValue]) -> Void)?
    private let onCheckpointCapture: (@MainActor (_ prompt: String, _ hasAttachments: Bool) async -> CheckpointID?)?
    /// Text plugins add to each prompt (API 7 context providers): wire-only, never in the transcript.
    private let pluginContext: (@MainActor (_ sessionID: String) async -> [String])?
    /// Context sent in place of an attached session's link (see
    /// `ACPSessionReference`), or nil when that session is unavailable.
    private let sessionReferenceContext: (@MainActor (_ referencedSessionId: String) async -> String?)?
    private let isConnectionCurrent: () -> Bool
#if DEBUG
    internal var remoteFileWriteForTesting: ACPRemoteFileWriteForTesting?
    public var queueDispatchProvenancePersistedForTesting: (@MainActor @Sendable (UUID) async -> Void)?
    public var beforePersistenceForTesting: (@MainActor () async -> Void)?
    public var onPersistenceFlushForTesting: (@MainActor () -> Void)?
    public var activePromptIDForTesting: Int? { activePromptID }
    public var observedUpdateCountForTesting: Int { observedUpdateCount }
    public func visualAidFirstWriteWaiterCountForTesting(id: UUID) -> Int { unconfirmedVisualAids[id]?.count ?? 0 }
#endif
    private var updatesTask: Task<Void, Never>?
    private var permissionsTask: Task<Void, Never>?
    private var cancelRequestsTask: Task<Void, Never>?
    private var filesTask: Task<Void, Never>?
    private var terminalsTask: Task<Void, Never>?
    private var mcpMessagesTask: Task<Void, Never>?
    /// A live auth status update arrived, so a slower `auth/status` answer
    /// must not replace it.
    private var receivedAuthStatusUpdate = false
    /// The `auth/status` query of the standard form, torn down with the listener.
    private var authStatusQueryTask: Task<Void, Never>?
    /// `$/cancel_request` ids (OpenCode v2) that haven't yet matched a
    /// dequeued permission or file request. A cancellation can arrive
    /// before the request it targets — buffered broker replay, or both
    /// delivered in one transport batch racing `permissionsTask`/`filesTask`
    /// — so each consumer checks and drains this set before starting work
    /// on a freshly dequeued id, instead of the id being silently dropped.
    private var pendingCancelledRequestIDs: Set<JSONRPCID> = []
    /// Reads a parked plan review's plan file on this session's host.
    var planFileReader = ACPPlanFileReader()
    /// The latest plan file read, so tests can await it.
    private(set) var planFileReadTask: Task<Void, Never>?
    /// Bumped per plan file read; only the latest read may record its result.
    private var planFileReadGeneration = 0
    private var authStatusTask: Task<Void, Never>?
    /// The `quota/status_update` listener and the first `quota/status` query.
    private var quotaStatusTasks: [Task<Void, Never>] = []
    package var seq: Int64 = 0
    private var scheduledQueueWakeTask: Task<Void, Never>?
    private let queueDispatchHandoffTracker = QueueDispatchHandoffTracker()
    /// Monotonic prompt counter + active/cancelled bookkeeping (inherited
    /// from main / PR #338). Reused by the queue's sendNow path:
    /// `activePromptID` identifies the task that currently owns
    /// `streamingState`; `cancelledPromptIDs` carries explicit
    /// invalidations (steer, userCancel) so a slow `session/cancel`
    /// can't let a stale completion clobber the successor task.
    private var activePromptID: Int? {
        willSet { session.nextPromptActivity.send() }
        // Optional questions expire with their prompt. A non-native steer
        // clears the id mid-steer, so the hook must not settle the state.
        didSet {
            if let oldValue, oldValue != activePromptID { onForegroundPromptEnded?(oldValue) }
        }
    }
    // The current runner consumes v1. V2 ingress will use the same decision
    // model with its own acceptance and foreground-state inputs.
    private var promptLifecycle = ACPSessionLifecycle(protocolVersion: .v1)
    /// Goal controls in flight. Like an active prompt, each one keeps the
    /// streaming boundary open when load-replay suppression finishes.
    private var activeGoalControls = 0
    /// The boundary before the first of the in-flight goal controls opened it.
    private var goalControlBoundary: GoalControlBoundary?
    private struct GoalControlBoundary {
        let crossingBefore: Bool
        let generation: Int
        var anyAccepted = false
    }
    private var cancelledPromptIDs: Set<Int> = []
    /// Retains the most recently dispatched prompt RPC so steering can wait
    /// for its response after sending the cancellation notification.
    private var latestPromptTask: Task<Void, Never>?
    private var appliedUpdateCount = 0
    private var persistedMessageCount: Int
    /// Callers awaiting the outcome of one specific row write, and the ones
    /// among them a confirmed write actually stored. An awaiter names the row
    /// id AND the exact payload it expects: another write of the same row id
    /// (an earlier one still in flight when the caller mutated the row) must
    /// not confirm it. Populated only while an `awaitingWrite` call is in
    /// flight, so the fire-and-forget persistence path pays nothing.
    private struct AwaitedWrite {
        let rowID: String
        let payload: Data

        public init(rowID: String, payload: Data) {
            self.rowID = rowID
            self.payload = payload
        }
    }
    private var awaitedWrites: [UUID: AwaitedWrite] = [:]
    private var confirmedAwaitedWrites: Set<UUID> = []
    /// Visual aids whose first write is unresolved, with the answers waiting on it.
    private var unconfirmedVisualAids: [UUID: [CheckedContinuation<Bool, Never>]] = [:]
    /// Visual aids whose first write failed for good. One of these may still be in the transcript (a
    /// ghost kept so the rows behind it do not shift) although the agent was told the visual failed
    /// and may show it again, so it never takes an answer for the rest of the session.
    private var failedFirstWriteVisualAidIDs: Set<UUID> = []
    private var persistenceTail: Task<Void, Never>?
    private var persistenceGeneration = 0
    /// Outcome of the most recently COMPLETED lifecycle-batch write queued
    /// via `persistIndices(participatesInLifecycleBatch: true)` or
    /// `persistSubagentIndices` that has not yet reached an acknowledgement
    /// boundary, regardless of whether that write itself carried a durable
    /// acknowledgement. Ordinary row and queue writes never touch it.
    ///
    /// Consulted (and reset) by `acknowledgeAfterQueuedPersistence`'s
    /// barrier and by the two `persistIndices`/`persistSubagentIndices`
    /// completions themselves. A barrier's own fence re-check only proves
    /// the writer lease is STILL valid right now — it says nothing about
    /// whether an earlier queued write (the synthetic spawn's row,
    /// typically, in the SAME batch) actually succeeded on its own terms.
    /// A transient failure unrelated to the lease (a SQLite `step` error,
    /// say) would otherwise slip past the fence check alone, and the
    /// barrier would acknowledge a row that was never stored.
    ///
    /// Set inside each such write's own completion — not the caller-supplied
    /// one, which is nil whenever that particular update carries no ack of its
    /// own (the spawn half of an OpenCode-normalized batch, always) — so it
    /// reflects every batch write, acked or not.
    ///
    /// Reset to `true` the moment a write DOES carry the caller's own
    /// completion — i.e. the moment a batch reaches its acknowledgement
    /// boundary — rather than left to linger. Without the reset, one
    /// transient failure anywhere would AND itself into every later
    /// `succeeded` check forever, permanently withholding every subsequent
    /// acknowledgement for the rest of this runner's lifetime — far worse
    /// than the narrow, single-batch hazard this flag exists to close.
    private var lastQueuedPersistenceSucceeded = true
    private var pendingQueueForceSendsAfterPersistence: [UUID] = []
    private let projectionEpoch = UUID()
    private var stopped = false
    private var pendingCompletedOutputBoundary: (updateCount: Int, successfulTurn: NextPromptCompletedTurn?)?
    private var turnPublicationGeneration = 0
#if DEBUG
    /// Awaited before `updatesTask` takes each update off the stream.
    public var beforeDequeueForTesting: (@MainActor () async -> Void)?
    public var onPromptResponseProcessedForTesting: ((Int) -> Void)?
    // Tests opt in with an empty dictionary; ordinary Debug runners retain no handles.
    public var turnPublicationTasksForTesting: [Int: Task<Void, Never>]?

    public func waitForTurnPublicationForTesting(promptID: Int) async {
        await turnPublicationTasksForTesting?[promptID]?.value
        turnPublicationTasksForTesting?[promptID] = nil
    }
#endif
    private var pendingStreamingPersistIndices: Set<Int> = []
    /// Revisions distinguish a new streamed chunk from the payload currently
    /// being written. A successful write may only clear the revision it saw.
    private var pendingStreamingPersistRevisions: [Int: Int] = [:]
    private var streamingPersistInFlightIndices: Set<Int> = []
    private var pendingStreamingPersistSnapshots: [Int: StreamingPersistSnapshot] = [:]
    private var pendingStreamingPersistAcknowledgements: [ACPDurableConsumptionAcknowledgement] = []
    /// The exact payload bytes this runner last wrote for each message row.
    /// Used as the compare-and-swap base when a takeover forces a stand-down
    /// flush, so the CAS never reads the (potentially growing) payload blob
    /// from SQLite on the streaming path.
    private var lastPersistedPayloads: [Int: Data] = [:]
    private var capturingPersistedBaseIndices: Set<Int> = []
    /// Set once a cross-process takeover is detected mid-stream. While true,
    /// streamed chunks are no longer buffered for persistence and the
    /// stand-down flush writes the frozen snapshots via compare-and-swap
    /// instead of the (now-diverging) live transcript.
    private var streamingLeaseLost = false
    private var streamingPersistTask: Task<Void, Never>?
    private let streamingPersistDebounceNanos: UInt64
    private struct PendingIncomingUpdate {
        let params: ACPSessionUpdateParams
        let receivedWhileHoldingLease: Bool
        /// The runner's `dequeuedUpdateCount` when it came off the stream.
        var streamIndex: Int?

        public init(params: ACPSessionUpdateParams, receivedWhileHoldingLease: Bool, streamIndex: Int? = nil) {
            self.params = params
            self.receivedWhileHoldingLease = receivedWhileHoldingLease
            self.streamIndex = streamIndex
        }
    }

    private var pendingIncomingUpdates: [PendingIncomingUpdate] = []
    private var incomingUpdateFlushTask: Task<Void, Never>?
    private let incomingUpdateCoalesceNanos: UInt64
    /// How long a cancelled turn's usage waits for its prompt's result, which carries its tokens.
    public static let cancelledUsageWait: Duration = .seconds(10)
    private let usageWaitSleep: @Sendable (Duration) async -> Void
    private var suppressingLoadReplay: Bool
    private var loadReplaySuppressionTarget: Int?
    /// The last yielded update of a `session/load` replay that is applied
    /// live rather than suppressed. See `treatLoadReplayAsHistory`.
    private var unsuppressedLoadReplayTarget: Int?
    /// A `session/load` replay held back, unapplied, until the adapter's end
    /// event for this load (`holdLoadReplay(untilEndOf:)`), with the stream
    /// index each update was dequeued at.
    private var loadReplayHold: (loadID: String, updates: [(params: ACPSessionUpdateParams, streamIndex: Int)])?
    /// The adapter said this load's replay is whole; see `holdLoadReplay(untilEndOf:)`.
    public private(set) var loadReplayEndReceived = false
    /// Called once when the end event releases a held load replay.
    public var onLoadReplayEnd: (() -> Void)?
    private var observedUpdateCount = 0
    /// Set while `steer` is between `userCancel` and the redirect's
    /// `sendNow`. `flushQueueIfIdle` no-ops while this is true so a queue
    /// mutation racing the cancel round-trip can't drain a pending item
    /// ahead of the steer's replacement prompt. Once the redirect is in
    /// flight, normal drain semantics resume.
    private var steerInProgress: Bool = false
    private var queueSaveGeneration = 0
    private var deferredQueueAcknowledgements: [(generation: Int, acknowledgement: ACPDurableConsumptionAcknowledgement?)] = []
    private var nativeSteeringGeneration = 0
    private var nativeSteeringInProgress = false
    private var nativeSteeringQueueItemID: UUID?
    private var steeringRowPersistencePending = false
    private enum DeferredHistoryRow {
        case question(ACPAnsweredQuestion)
        case optionalReply(String)
        case outcomeCard(ACPOutcomeCard)
    }
    /// History rows wait until a steering row can no longer roll back.
    private var deferredHistoryRows: [DeferredHistoryRow] = []
    private var detachedSteeringTurn = false
    private var lastSteeringThreadStatus: String?
    private var steeringSawIdle = false
    private var steeringSawActive = false
    private var steeringSawActiveAfterIdle = false
    private var pendingForceSendQueuedItemID: UUID?
    /// Holds an idle source session at its persisted remote head while
    /// `session/fork` is in flight. New prompts remain queued until the
    /// target adapter has created the branch.
    private var nativeForkBarrierActive = false
    /// What an explicit Retry sends, in memory only: the latest finished prompt
    /// when it failed, as the user wrote it. A new runner starts with none.
    private var retryablePrompt: (failure: ACPRetryableFailure, blocks: [ACPContentBlock], draft: ACPComposerDraft?)?
    public var onUnexpectedDisconnect: (() -> Void)?

    /// How many trailing rows to retain in `lastPersistedPayloads`. Only the
    /// actively-streamed tail is ever re-persisted, so older rows can be
    /// dropped; a pruned row that is somehow touched again falls back to a
    /// one-time SQLite read in `freezeStreamingPersistSnapshots`.
    private static let lastPersistedPayloadsWindow = 256

    private struct StreamingPersistSnapshot {
        let kind: String
        let payload: Data
        let basePayload: Data?

        public init(kind: String, payload: Data, basePayload: Data?) {
            self.kind = kind
            self.payload = payload
            self.basePayload = basePayload
        }
    }

    public init(session: ACPSession, connection: ACPConnection, store: ACPSessionStore? = nil,
         sessionId: String, worktreePath: String,
         agentEnv: [String: String] = ProcessInfo.processInfo.environment,
         remoteHost: String? = nil,
         usesRemoteHostRegistry: Bool = true,
         suppressingLoadReplay: Bool = false,
         onDirtyCheck: ((String) -> Bool)? = nil,
         onLiveBufferRead: ((String) -> String?)? = nil,
         onUserCancel: (() -> Void)? = nil,
         onCancelRequest: ((JSONRPCID) -> Bool)? = nil,
         onUnclaimedCancelRequest: ((JSONRPCID) -> Void)? = nil,
         mcpMessageRouter: ACPMCPMessageRouter? = nil,
         onForegroundPromptEnded: ((Int) -> Void)? = nil,
         onAuthRequired: ((ACPSessionRunner, String) async -> Void)? = nil,
         onPersist: (() -> Void)? = nil,
         onMessageActivity: (() -> Void)? = nil,
         onPromptWorkChanged: (() -> Void)? = nil,
         onSuccessfulTurn: @escaping @MainActor (NextPromptCompletedTurn) -> Void = { _ in },
         requestsPredictedPrompt: @escaping @MainActor () -> Bool = { false },
         onTurnCompleted: ((ACPTurnCompletion) -> Void)? = nil,
         onTurnUsage: ((ACPTurnCompletion) -> Void)? = nil,
         onPermissionBlocked: ((ACPChildBlocker) -> Void)? = nil,
         onQueuedPromptDispatchRegistration: (@MainActor (UUID) -> (@Sendable () -> Void)?)? = nil,
         onSessionTitleUpdated: ((String) -> Void)? = nil,
         onUserPromptRecorded: ((String) -> Void)? = nil,
         localTitlesEnabled: @escaping @MainActor () -> Bool = { false },
         autoResumeAfterUsageLimit: @escaping @MainActor () -> Bool = { true },
         localTitleGenerator: @escaping @Sendable (String) async -> String? = { await ACPLocalTitleGenerator.generate(from: $0, fallback: nil) },
         onChipsObserved: ((_ agentId: String, _ chips: ACPChipState) -> Void)? = nil,
         onPersistedConfigOptionValues: (@MainActor ([String: ACPConfigValue]) -> Void)? = nil,
         onResumeTranscriptTail: (() -> Void)? = nil,
         onCheckpointCapture: (@MainActor (_ prompt: String, _ hasAttachments: Bool) async -> CheckpointID?)? = nil,
         pluginContext: (@MainActor (_ sessionID: String) async -> [String])? = nil,
         sessionReferenceContext: (@MainActor (_ referencedSessionId: String) async -> String?)? = nil,
         isConnectionCurrent: @escaping () -> Bool = { true },
         streamingPersistDebounceNanos: UInt64 = 250_000_000,
         incomingUpdateCoalesceNanos: UInt64 = 16_000_000,
         usageWaitSleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         ownerInstanceId: String? = nil,
         persistence: ACPSessionPersistence? = nil,
         persistedMessageCount: Int? = nil,
         canWrite: (() -> Bool)? = nil,
         validateLease: (() async -> Bool)? = nil,
         leaseFenceProvider: (() -> ACPSessionLeaseFence?)? = nil)
    {
        precondition(store != nil || persistence != nil, "ACPSessionRunner requires persistence")
        let resolvedPersistence = persistence ?? ACPSessionPersistence(path: store!.path)
        self.session = session
        self.onSuccessfulTurn = onSuccessfulTurn
        self.requestsPredictedPrompt = requestsPredictedPrompt
        self.connection = connection
        self.persistence = resolvedPersistence
        self.sessionId = sessionId
        self.worktreePath = worktreePath
        self.remoteHost = remoteHost
        self.usesRemoteHostRegistry = usesRemoteHostRegistry
        self.agentEnv = agentEnv
        self.ownerInstanceId = ownerInstanceId
        self.onAuthRequired = onAuthRequired
        self.onPersist = onPersist
        self.onMessageActivity = onMessageActivity
        self.onPromptWorkChanged = onPromptWorkChanged
        self.onTurnCompleted = onTurnCompleted
        self.onTurnUsage = onTurnUsage
        self.onPermissionBlocked = onPermissionBlocked
        self.onQueuedPromptDispatchRegistration = onQueuedPromptDispatchRegistration
        self.onSessionTitleUpdated = onSessionTitleUpdated
        self.onUserPromptRecorded = onUserPromptRecorded
        self.localTitlesEnabled = localTitlesEnabled
        self.autoResumeAfterUsageLimit = autoResumeAfterUsageLimit
        self.localTitleGenerator = localTitleGenerator
        self.onChipsObserved = onChipsObserved
        self.onPersistedConfigOptionValues = onPersistedConfigOptionValues
        self.streamingPersistDebounceNanos = streamingPersistDebounceNanos
        self.incomingUpdateCoalesceNanos = incomingUpdateCoalesceNanos
        self.usageWaitSleep = usageWaitSleep
        self.suppressingLoadReplay = suppressingLoadReplay
        if suppressingLoadReplay {
            session.beginSuppressedReplaySideEffects()
        }
        self.onDirtyCheck = onDirtyCheck
        self.onLiveBufferRead = onLiveBufferRead
        self.onUserCancel = onUserCancel
        self.onCancelRequest = onCancelRequest
        self.onUnclaimedCancelRequest = onUnclaimedCancelRequest
        self.mcpMessageRouter = mcpMessageRouter
        self.onForegroundPromptEnded = onForegroundPromptEnded
        self.onResumeTranscriptTail = onResumeTranscriptTail
        self.onCheckpointCapture = onCheckpointCapture
        self.pluginContext = pluginContext
        self.sessionReferenceContext = sessionReferenceContext
        self.isConnectionCurrent = isConnectionCurrent
        let initialPersistedMessageCount = persistedMessageCount
            ?? store.flatMap { try? $0.messageCount(sessionId: sessionId) }
            ?? 0
        self.persistedMessageCount = initialPersistedMessageCount
        self.seq = Int64(initialPersistedMessageCount)
        // Capture the three values holdsLeaseForWrite() reads so the closure
        // can be formed before `self` is fully initialised (policy is the
        // last stored property). The logic is identical to holdsLeaseForWrite.
        let _sessionId = sessionId
        let _ownerInstanceId = ownerInstanceId
        let defaultCanWrite = {
            guard let id = _ownerInstanceId else { return true }
            guard let store else { return false }
            return (try? store.loadLease(sessionId: _sessionId))?.ownerInstance == id
        }
        self.canWrite = canWrite ?? defaultCanWrite
        self.validateLease = validateLease ?? { canWrite?() ?? defaultCanWrite() }
        let initialLease = ownerInstanceId.flatMap { owner in
            guard let lease = try? store?.loadLease(sessionId: sessionId),
                  lease.ownerInstance == owner else { return nil as ACPSessionLeaseFence? }
            return ACPSessionLeaseFence(
                sessionId: sessionId,
                ownerInstance: owner,
                token: lease.token
            )
        }
        self.leaseFenceProvider = leaseFenceProvider ?? { initialLease }
        let permissionBlocked = onPermissionBlocked
        let policySessionId = sessionId
        self.policy = ACPPermissionPolicy(
            session: session,
            log: ACPPermissionDecisionLog(
                persistence: resolvedPersistence,
                canWrite: canWrite ?? defaultCanWrite,
                leaseFence: leaseFenceProvider
            ),
            onBlocked: { requestID, params in
                permissionBlocked?(ACPChildBlocker(
                    sessionId: policySessionId,
                    requestKey: ACPChildBlocker.requestKey(requestID),
                    kind: .permission,
                    summary: params.toolCall.title
                        ?? params.toolCall.name
                        ?? "a tool call"
                ))
            }
        )
        closeStoredSequenceGaps()
        session.foregroundTurnActive = { [weak self] in self?.foregroundTurnActive ?? false }
        session.activeForegroundPromptID = { [weak self] in self?.activePromptID }
        backgroundWorkObservations = [
            session.$liveSubagentCount.signal.observe { [weak self] _ in self?.backgroundWorkChanged() },
            session.$backgroundTasks.signal.observe { [weak self] _ in self?.backgroundWorkChanged() },
        ]
    }

    /// A foreground turn this runner sent, a detached steering turn, or a
    /// turn a reattached broker still runs. A turn that settled at its result
    /// is over even while its children run. Broker awaiting input alone is
    /// not a turn: older brokers report it for a child's request after the
    /// parent settled, so only an unanswered prompt counts there.
    private var foregroundTurnActive: Bool {
        guard !stopped, isConnectionCurrent() else { return false }
        if activePromptID != nil || detachedSteeringTurn { return true }
        guard let broker = connection.client as? ACPBrokerClient else { return false }
        switch broker.currentTurnState {
        case .sending, .streaming, .cancelling:
            return true
        case .awaitingInput:
            // Elsewhere it is a steering turn held for recovery.
            return broker.hasPromptInFlight || !session.settlesAtResult
        case .idle, .completed, .ambiguous, .unknown:
            return broker.hasPromptInFlight
        }
    }

    /// Tracked signals fire before the new value is stored, so the restart
    /// check reads the session on the next main-actor turn.
    private func backgroundWorkChanged() {
        guard restartAwaitsBackgroundWork else { return }
        Task { @MainActor [weak self] in
            guard let self, self.restartAwaitsBackgroundWork,
                  !self.session.activity.backgroundWorking else { return }
            self.restartAwaitsBackgroundWork = false
            self.flushQueueIfIdle()
        }
    }

    /// Rows are written as `msg-<session>-<index>`, so the store must hold
    /// them at the same dense positions the transcript was loaded into. A
    /// gap left by an earlier failed write breaks that, and the first write
    /// past it would overwrite a stored row. Queued ahead of any write; an
    /// empty transcript loaded no rows, so there is nothing to realign.
    private func closeStoredSequenceGaps() {
        let loadedMessageCount = session.transcript.messages.count
        guard loadedMessageCount > 0, holdsLeaseForWrite() else { return }
        let sessionId = sessionId
        let fence = leaseFenceProvider()
        enqueuePersistence { persistence in
            try await persistence.closeMessageSequenceGaps(
                sessionId: sessionId,
                loadedMessageCount: loadedMessageCount,
                fence: fence
            )
        }
    }

    private func enqueuePersistence(
        _ operation: @escaping @Sendable (ACPSessionPersistence) async throws -> Void
    ) {
        let previous = persistenceTail
        let persistence = persistence
#if DEBUG
        let beforePersistence = beforePersistenceForTesting
#endif
        persistenceGeneration += 1
        persistenceTail = Task { @MainActor in
#if DEBUG
            await beforePersistence?()
#endif
            await previous?.value
            guard !Task.isCancelled else { return }
            try? await operation(persistence)
        }
    }

    private func enqueuePersistence<Result: Sendable>(
        _ operation: @escaping @Sendable (ACPSessionPersistence) async throws -> Result,
        completion: @escaping @MainActor (Result?) async -> Void
    ) {
        let previous = persistenceTail
        let persistence = persistence
#if DEBUG
        let beforePersistence = beforePersistenceForTesting
#endif
        persistenceGeneration += 1
        let task = Task { @MainActor in
#if DEBUG
            await beforePersistence?()
#endif
            await previous?.value
            guard !Task.isCancelled else { return }
            await completion(try? await operation(persistence))
        }
        persistenceTail = Task { await task.value }
    }

    public func flushPersistence() async {
#if DEBUG
        onPersistenceFlushForTesting?()
#endif
        while let tail = persistenceTail {
            let generation = persistenceGeneration
            await tail.value
            if persistenceGeneration == generation { return }
        }
    }

    private var observedBackgroundTaskIds: Set<String> = []
    private var backgroundStopRequests: Set<String> = []
    private var backgroundWakeConfirmations: [UUID: Int] = [:]
    private var backgroundWakeAcknowledgements: [UUID: [ACPDurableConsumptionAcknowledgement]] = [:]
    private var backgroundCancellationInProgress = false

    public func start() {
        guard session.reserveLegacyProjection(epoch: projectionEpoch) else { return }
        session.clearRetryStatus()
        updatesTask = Task { [weak self] in
            guard let self else { return }
            for await u in self.connection.client.incomingUpdates {
#if DEBUG
                await self.beforeDequeueForTesting?()
#endif
                self.dequeuedUpdateCount += 1
                guard self.isConnectionCurrent() else { continue }
                if case .usageUpdate(let info) = u.update, let cost = info.cost {
                    self.costLog.append((self.dequeuedUpdateCount, cost))
                    if self.costLog.count > 32 { self.compactCostLog() }
                }
                self.receiveIncomingUpdate(u)
            }
            // The for-await also exits when the task gets cancelled —
            // that's the intentional detach path (tab close, worktree
            // teardown). Don't pollute the persisted transcript with
            // an "Agent disconnected" notice in that case; only flag
            // the unexpected stream-end.
            if Task.isCancelled || !self.isConnectionCurrent() { return }
            self.turnPublicationGeneration += 1
            self.discardPendingSuccessfulTurn("start: connection ended unexpectedly")
            self.flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
            await MainActor.run {
                self.session.clearRetryStatus()
                let startedRecovery = self.session.beginConnectionRecovery()
                self.session.agentState = .disconnected
                self.session.transcript.streamingState = .idle
                // A child session cannot outlive the connection that
                // carried it; stop its row spinning.
                self.persistIndices(self.session.markSubagentsDisconnected())
                // No flushQueueIfIdle() here: the connection is dead, so
                // the next prompt would just fail. The queue stays put
                // and drains naturally on the next successful reattach.
                if startedRecovery {
                    self.appendAndPersistSystemNotice("Agent disconnected.")
                }
                self.onUnexpectedDisconnect?()
            }
        }

        permissionsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await (id, params) in self.connection.client.permissionRequests {
                guard self.isConnectionCurrent() else { continue }
                self.flushPendingIncomingUpdates()
                // Gated before anything reads it: `evaluate`, the pending
                // card and the persisted decision all see the same request.
                let params = self.session.diffPatch == nil ? params.markingDiffPatchesUnnegotiated() : params
                if self.pendingCancelledRequestIDs.remove(id) != nil {
                    let response = ACPPermissionResponse(outcome: .cancelled)
                    self.connection.client.respondToPermission(id: id, response: response)
                    // Matches the below: a metadata-bearing request cancelled
                    // before evaluate() even starts must still get the same
                    // treatment as one cancelled afterward, or its
                    // presentation is silently lost.
                    await self.persistPermissionDecision(params: params, response: response)
                    continue
                }
                if params.toolCall.isPlanReview {
                    // A plan review parks without suspending, binding the
                    // plan revision it sees, and Codex sends its final
                    // plan_update right before the request on the other
                    // stream: apply what is already yielded first, as
                    // persistPermissionDecision does.
                    await self.drainYieldedUpdates()
                    guard self.isConnectionCurrent(), !Task.isCancelled else { continue }
                    if self.pendingCancelledRequestIDs.remove(id) != nil {
                        let response = ACPPermissionResponse(outcome: .cancelled)
                        self.connection.client.respondToPermission(id: id, response: response)
                        await self.persistPermissionDecision(params: params, response: response)
                        continue
                    }
                }
                if let path = self.planReviewFilePath(params) {
                    // Runs once evaluate below has parked the review, which
                    // it does before its first suspension.
                    self.planFileReadGeneration += 1
                    let generation = self.planFileReadGeneration
                    self.planFileReadTask = Task {
                        await self.refreshPlanReviewFile(
                            id: id, toolCallId: params.toolCall.toolCallId, path: path, generation: generation)
                    }
                }
                let scopeKey = "tool:\(params.toolCall.title ?? params.toolCall.toolCallId)"
                let response = await self.policy.evaluate(
                    scopeKey: scopeKey, options: params.options, params: params, requestID: id)
                guard self.isConnectionCurrent() else { continue }
                self.connection.client.respondToPermission(id: id, response: response)
                await self.persistPermissionDecision(params: params, response: response)
                // A permission answered after the turn settled (a background
                // child) leaves the session idle; nothing else drains the
                // prompt queued while it was parked.
                self.flushQueueIfIdle()
            }
        }

        startCancelRequestListening()
        startAuthStatusListening()
        startQuotaStatusListening()
        startMCPMessageListening()

        // Agent-spawned terminals must see the exact env the agent
        // itself was launched with — same augmented PATH (npm / cargo
        // resolve under launchd's minimal PATH) and same scrubbed
        // CLAUDECODE/CLAUDE_SESSION_ID markers (otherwise a Claude-
        // aware CLI run from the terminal refuses to start).
        session.terminalHost.updateContext(sessionCwd: worktreePath,
                                           sessionEnv: agentEnv,
                                           sessionRemoteHost: effectiveRemoteHost())

        filesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let writer = ACPFileWriter(
                worktreeRoot: URL(fileURLWithPath: self.worktreePath)
            )
            let remoteServer = self.effectiveRemoteHost().map {
                ACPRemoteFileServer(host: $0, worktreeRoot: self.worktreePath)
            }
            for await req in self.connection.client.fileRequests {
                guard self.isConnectionCurrent() else { continue }
                self.flushPendingIncomingUpdates()
                switch req {
                case .read(let id, let params):
                    if self.pendingCancelledRequestIDs.remove(id) != nil {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                        continue
                    }
                    do {
                        if let remoteServer {
                            let target = try remoteServer.lexicallyResolveInsideWorktree(path: params.path)
                            let live = self.onLiveBufferRead?(target)
                            let full = try await remoteServer.read(path: params.path, liveBuffer: live)
                            // Weaker than the local guard, and deliberately
                            // so: the remote read fetches the whole file
                            // regardless of range, so by the time its size is
                            // known it has already crossed the network.
                            // Sizing it first would add an `fs/stat` round
                            // trip to every remote read to catch a rare one.
                            // Refusing here still spares the JSON encode — a
                            // second copy — and the undeliverable response
                            // that would otherwise strand the adapter.
                            let sliced = Self.sliceLines(full, line: params.line, limit: params.limit)
                            if let refusal = Self.readRefusal(
                                name: (target as NSString).lastPathComponent,
                                bytes: sliced.utf8.count
                            ) {
                                self.connection.client.respondToFileRequest(
                                    id: id,
                                    result: .failure(.init(code: -32000, message: refusal, data: nil))
                                )
                                continue
                            }
                            let body = try JSONEncoder().encode(ACPFsReadResult(content: sliced))
                            self.connection.client.respondToFileRequest(id: id, result: .success(body))
                            continue
                        }
                        // Same containment check as the write path —
                        // without this an adapter could request any
                        // absolute path (e.g. `~/.ssh/config`) and
                        // exfiltrate it without a permission prompt.
                        // Cheap pure string work, safe on-main.
                        let target = try writer.resolveInsideWorktree(path: params.path)
                        let diskTarget = try writer.managedDiskURLInsideWorktree(path: params.path)
                        // Prefer the live editor buffer when the file
                        // is open and dirty so the agent sees what the
                        // user sees (avoids "agent reads stale disk,
                        // then writes a replacement that clobbers
                        // unsaved edits"). This lookup reads editor
                        // state, so it MUST stay on the main actor; only
                        // the resulting snapshot crosses the hop below.
                        let live = self.onLiveBufferRead?(target.path)
                        // Disk read + slice + encode run off-main.
                        let outcome = await Self.serveRead(
                            target: diskTarget, liveBuffer: live,
                            line: params.line, limit: params.limit
                        )
                        // A detach/takeover can cancel this task during the
                        // off-main read. `return` (not `break`) so we exit the
                        // whole `filesTask` loop — a bare `break` only leaves
                        // the `switch` and would let a buffered next request
                        // (e.g. an outside-worktree read that persists a notice)
                        // run on a runner that no longer owns the session.
                        if Task.isCancelled { return }
                        switch outcome {
                        case .success(let body):
                            self.connection.client.respondToFileRequest(id: id, result: .success(body))
                        case .failure(let message):
                            self.connection.client.respondToFileRequest(
                                id: id,
                                result: .failure(.init(code: -32000, message: message, data: nil))
                            )
                        }
                    } catch ACPFileWriter.Error.outsideWorktree(let p) {
                        self.appendAndPersistSystemNotice("Blocked read outside worktree: \(p)")
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32001, message: "path outside worktree", data: nil))
                        )
                    } catch ACPRemoteFileServer.ServerError.outsideWorktree(let p) {
                        self.appendAndPersistSystemNotice("Blocked read outside worktree: \(p)")
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32001, message: "path outside worktree", data: nil))
                        )
                    } catch {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32000, message: error.localizedDescription, data: nil))
                        )
                    }
                case .write(let id, let params):
                    if self.pendingCancelledRequestIDs.remove(id) != nil {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                        break
                    }
                    // Agents may write without asking first, so the read-only
                    // permission gate alone can't stop a side session.
                    if self.session.readOnlyRestricted {
                        self.session.recordReadOnlyBlock("write \(params.path)")
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32002, message: ACPSideQuestion.readOnlyRejection, data: nil)))
                        break
                    }
                    // Guard the actual disk write: if this runner has lost
                    // the session lease (takeover), deny the request rather
                    // than modifying the working tree on behalf of a session
                    // another instance now owns.
                    // Terminal side effects also revalidate ownership after
                    // their lease await, so a superseded request cannot resume
                    // and execute after stop()'s killAll().
                    //
                    // Unlike the read path, the write stays fully on the main
                    // actor. An in-app editor save also runs on the main actor,
                    // so a synchronous write here cannot run in parallel with —
                    // and silently clobber — a concurrent save of the same file,
                    // and the lease check / dirty gate stay atomic with the
                    // replacement. Hopping the write off-main safely requires
                    // serializing agent writes against editor saves; that is
                    // deferred to a follow-up. The unbounded-read hot path
                    // (`serveRead`) carries the bulk of the main-thread win.
                    guard await self.hasConfirmedLeaseForSideEffect() else {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32003, message: "lease lost to another instance", data: nil)))
                        break
                    }
                    guard !Task.isCancelled, self.isConnectionCurrent() else {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                        continue
                    }
                    let editorHasUnsavedChanges = self.onDirtyCheck?(params.path) == true
                    do {
                        let res: ACPFileWriter.Result
                        if let remoteServer {
                            let beforeRemoteWrite: @MainActor @Sendable () async throws -> Void = {
                                guard !Task.isCancelled, self.isConnectionCurrent() else {
                                    throw CancellationError()
                                }
                                guard await self.hasConfirmedLeaseForSideEffect() else {
                                    throw ACPRemoteFileServer.ServerError.leaseLost
                                }
                                guard !Task.isCancelled, self.isConnectionCurrent() else {
                                    throw CancellationError()
                                }
                            }
#if DEBUG
                            if let remoteFileWriteForTesting {
                                res = try await remoteFileWriteForTesting(
                                    params.path,
                                    params.content,
                                    beforeRemoteWrite
                                )
                            } else {
                                res = try await remoteServer.write(
                                    path: params.path,
                                    content: params.content,
                                    beforeRemoteWrite: beforeRemoteWrite
                                )
                            }
#else
                            res = try await remoteServer.write(
                                path: params.path,
                                content: params.content,
                                beforeRemoteWrite: beforeRemoteWrite
                            )
#endif
                            guard await self.hasConfirmedLeaseForSideEffect() else {
                                self.connection.client.respondToFileRequest(
                                    id: id,
                                    result: .failure(.init(
                                        code: -32003,
                                        message: "lease lost to another instance",
                                        data: nil
                                    ))
                                )
                                continue
                            }
                        } else {
                            res = try writer.write(path: params.path, content: params.content)
                        }
                        guard !Task.isCancelled, self.isConnectionCurrent() else {
                            self.connection.client.respondToFileRequest(
                                id: id,
                                result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                            continue
                        }
                        if editorHasUnsavedChanges {
                            self.appendAndPersistSystemNotice("Agent wrote to \(URL(fileURLWithPath: params.path).lastPathComponent) — you have unsaved changes in this file.")
                        }
                        // Persist the worktree-relative path so the
                        // "Open diff" button can pass it straight to
                        // `git.diff(file:)` (which keys by relative
                        // path). Storing the absolute path silently
                        // produced empty diffs.
                        let storedPath = self.relativeToWorktree(params.path) ?? params.path
                        self.appendAndPersistFileEdit(.init(path: storedPath, added: res.added, removed: res.removed, oldText: res.oldText, newText: res.newText))
                        // ACP `fs/write_text_file` is defined as
                        // returning `result: null`. Encoding an empty
                        // Swift struct produced `{}`, which spec-strict
                        // SDKs reject as a protocol error even though
                        // the write succeeded.
                        let body = Data("null".utf8)
                        self.connection.client.respondToFileRequest(id: id, result: .success(body))
                    } catch is CancellationError {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                    } catch ACPFileWriter.Error.outsideWorktree(let p) {
                        guard !Task.isCancelled, self.isConnectionCurrent() else { continue }
                        self.appendAndPersistSystemNotice("Blocked write outside worktree: \(p)")
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32001, message: "path outside worktree", data: nil)))
                    } catch ACPRemoteFileServer.ServerError.outsideWorktree(let p) {
                        guard !Task.isCancelled, self.isConnectionCurrent() else { continue }
                        self.appendAndPersistSystemNotice("Blocked write outside worktree: \(p)")
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32001, message: "path outside worktree", data: nil)))
                    } catch ACPRemoteFileServer.ServerError.leaseLost {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32003, message: "lease lost to another instance", data: nil)))
                    } catch {
                        self.connection.client.respondToFileRequest(
                            id: id,
                            result: .failure(.init(code: -32000, message: error.localizedDescription, data: nil)))
                    }
                }
            }
        }

        terminalsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await req in self.connection.client.terminalRequests {
                guard self.isConnectionCurrent() else { continue }
                await self.handleTerminalRequest(req)
            }
        }
    }

    /// Starts the `_auth/status_update` listener on its own, ahead of the
    /// rest of `start()`.
    ///
    /// `ACPSessionManager.performAttach` calls this as soon as the runner
    /// exists — before the fallible `session/new`/`session/load`/
    /// `session/resume` call — so the agent's fresh status lands regardless of
    /// how that call ends. Deferring it to `start()` meant a session-creation
    /// failure unrelated to auth (network drop, timeout) left the notification
    /// buffered in the client forever, so a restored signed-out banner stayed
    /// up even though the live adapter had already reported being signed in.
    ///
    /// Idempotent, because `start()` calls it too and `authStatusUpdates` has
    /// a single consumer: a second iteration would split the events between
    /// two loops rather than replace the first.
    /// Consumes `$/cancel_request`. Started with the early MCP listener too:
    /// a call answered during setup may be cancelled during setup.
    private func startCancelRequestListening() {
        guard cancelRequestsTask == nil else { return }
        cancelRequestsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await id in self.connection.client.cancelRequests {
                guard self.isConnectionCurrent() else { continue }
                if let serverId = self.inFlightMCPMessages[id] {
                    let router = self.mcpMessageRouter
                    Task { await router?.cancel(serverId: serverId, requestID: id) }
                    continue
                }
                if self.onCancelRequest?(id) == true { continue }
                if self.policy.cancelRequest(id: id) { continue }
                self.pendingCancelledRequestIDs.insert(id)
                self.onUnclaimedCancelRequest?(id)
            }
        }
    }

    /// Answers `mcp/message`. Started before the session is set up, like
    /// `startAuthStatusListening()`: an agent may discover the tools of a
    /// server served over ACP before its `session/new` returns, and would
    /// wait on that discovery forever if nothing answered it until then.
    public func startMCPMessageListening() {
        startCancelRequestListening()
        guard mcpMessagesTask == nil else { return }
        mcpMessagesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let client = self.connection.client
            for await request in client.mcpMessageRequests {
                guard self.isConnectionCurrent() else { continue }
                guard let router = self.mcpMessageRouter else {
                    await client.respondToMCPMessage(id: request.id, result: .failure(.init(
                        code: -33001, message: "MCP server registration unavailable", data: nil)))
                    continue
                }
                let message = request.params
                let persistence = self.persistence
                let guardsToolCall = message.method == "tools/call"
                func forgetToolCall() async {
                    guard guardsToolCall else { return }
                    try? await persistence.endMCPToolCall(serverId: message.serverId, requestId: message.requestId)
                }
                // A store that cannot record the call does not hold it back.
                let started = guardsToolCall ? (try? await persistence.beginMCPToolCall(
                    sessionId: self.sessionId, serverId: message.serverId, requestId: message.requestId
                )) ?? true : true
                // Answered before running: an earlier app run started it, or
                // the agent withdrew it before it was dequeued (or while it
                // was being recorded). The record goes only once the answer
                // is accepted, so a redelivery is never run either.
                let answerInstead: Result<Data, JSONRPCError>? = if !started {
                    .success(Self.interruptedMCPToolCallOutcome)
                } else if self.pendingCancelledRequestIDs.remove(request.id) != nil {
                    .failure(.init(code: -32800, message: "Request cancelled", data: nil))
                } else {
                    nil
                }
                if let answerInstead {
                    if await client.respondToMCPMessage(id: request.id, result: answerInstead) {
                        await forgetToolCall()
                    }
                    continue
                }
                // Each message runs on its own: tool calls may take minutes
                // and the agent may issue several at once.
                self.inFlightMCPMessages[request.id] = message.serverId
                let connection = self.connection
                Task { @MainActor [weak self] in
                    let result = await router.handle(request)
                    self?.inFlightMCPMessages[request.id] = nil
                    // Kept while the answer is undelivered: the broker would
                    // deliver the call again, and it must not run twice.
                    if await connection.client.respondToMCPMessage(id: request.id, result: result) {
                        await forgetToolCall()
                    }
                }
            }
        }
    }

    /// Stops the listener `startMCPMessageListening()` started on an attach
    /// that never committed this runner.
    public func cancelMCPMessageListening() {
        mcpMessagesTask?.cancel()
        mcpMessagesTask = nil
        cancelRequestsTask?.cancel()
        cancelRequestsTask = nil
    }

    public func startAuthStatusListening() {
        guard authStatusTask == nil else { return }
        let usesStandardAuthStatus = connection.negotiatedAuthStatus == .standard
        authStatusTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await event in self.connection.client.authStatusUpdates {
                guard self.isConnectionCurrent() else { continue }
                // An agent with the extension sends the standard update too,
                // which cannot tell an API key from an account: it would
                // overwrite the richer status.
                guard !event.isStandard || usesStandardAuthStatus else {
                    event.durableConsumptionAcknowledgement?()
                    continue
                }
                self.receivedAuthStatusUpdate = true
                self.applyAuthStatus(
                    event.status,
                    acknowledging: event.durableConsumptionAcknowledgement
                )
            }
        }
        // The extension pushes a status right after `initialize`; the
        // standard form has to be asked for.
        guard usesStandardAuthStatus else { return }
        authStatusQueryTask = Task { @MainActor [weak self] in
            guard let status = try? await self?.connection.queryAuthStatus(),
                  !Task.isCancelled, let self, !self.receivedAuthStatusUpdate
            else { return }
            self.applyAuthStatus(status)
        }
    }

    /// Keeps `session.accountQuota` on the agent's latest snapshot. Codex
    /// pushes only after a client has asked once, so this also asks; a push
    /// that lands first is newer than the answer.
    private func startQuotaStatusListening() {
        guard quotaStatusTasks.isEmpty else { return }
        guard connection.negotiatedQuotaStatus else {
            session.accountQuota = nil
            return
        }
        // A push that reached the client after the request was sent may be
        // newer than the answer; one buffered from before it is not.
        var latestPush: ContinuousClock.Instant?
        var answerRequestedAt: ContinuousClock.Instant?
        quotaStatusTasks = [
            Task { @MainActor [weak self] in
                guard let updates = self?.connection.client.quotaStatusUpdates else { return }
                for await update in updates {
                    guard let self, self.isConnectionCurrent(),
                          answerRequestedAt.map({ update.receivedAt >= $0 }) ?? true
                    else { continue }
                    latestPush = max(latestPush ?? update.receivedAt, update.receivedAt)
                    self.session.accountQuota = update.status
                }
            },
            Task { @MainActor [weak self] in
                let requestedAt = ContinuousClock.now
                guard let status = try? await self?.connection.queryQuotaStatus(),
                      !Task.isCancelled, let self, self.isConnectionCurrent(),
                      latestPush.map({ $0 < requestedAt }) ?? true
                else { return }
                answerRequestedAt = requestedAt
                self.session.accountQuota = status
            },
        ]
    }

    /// Tears down a listener started by `startAuthStatusListening()` on an
    /// attach that never committed this runner. The task retains the runner
    /// while suspended on the stream, so an abandoned attach has to cancel it
    /// explicitly. `stop()` is the wrong tool here: it also kills terminals
    /// and marks subagents disconnected, side effects a runner that never
    /// started owns nothing of.
    ///
    /// Awaits the task rather than just requesting cancellation: `.cancel()`
    /// only sets a flag, so a `for await` iteration already past its
    /// suspension point (an event was yielded and the loop body is running
    /// `applyAuthStatus`, which synchronously enqueues the fenced
    /// persistence write) keeps running to completion regardless. A caller
    /// that flushes persistence right after `.cancel()` without waiting can
    /// observe no pending write yet and flush too early, letting that write
    /// land — or the status be dropped entirely by the loop exiting — after
    /// the flush already returned.
    public func cancelAuthStatusListening() async {
        let task = authStatusTask
        let query = authStatusQueryTask
        authStatusTask = nil
        authStatusQueryTask = nil
        task?.cancel()
        // Not awaited: a query the agent never answers would hold the attach's
        // failure handling. Cancelled here on the main actor, it applies
        // nothing when an answer does come (see the check in the query task).
        query?.cancel()
        await task?.value
    }

    /// Persists an `available_commands_update` list (slash commands and
    /// skills) so their pills and chips survive an app restart and appear in
    /// mirror sessions. Fenced like every other runner-owned mutation; only
    /// a non-empty list is written, so an agent that later retracts the list
    /// never erases the stored one — a replayed pill beats a guaranteed
    /// absence.
    private func persistPromptSuggestions(_ suggestions: [ACPPromptSuggestion]) {
        guard !suggestions.isEmpty else { return }
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence { persistence in
            _ = try await persistence.setPromptSuggestions(
                sessionId: sessionId, suggestions: suggestions, fence: fence
            )
        }
    }

    /// Ack variant of `persistPromptSuggestions`: the broker's replay cursor
    /// only advances once the catalog write is durable, mirroring how
    /// `persistSessionRow` gates the config-options ack on its own write.
    /// A failure leaves the cursor where it is, so the broker replays the
    /// update (and its acknowledgement) on the next attach.
    ///
    /// An EMPTY catalog is intentionally not persisted (a retracted list
    /// never erases the stored one), but the update itself was delivered and
    /// applied to the live session — leaving it unacknowledged would starve
    /// every later durable acknowledgement (`ack(cursor:)` defers anything
    /// behind an unresolved cursor) and replay the same empty update on
    /// every reconnect. It acknowledges through
    /// `acknowledgeAfterQueuedPersistence`, whose empty write still
    /// re-validates the lease fence behind this cursor.
    private func persistPromptSuggestionsAndAcknowledge(
        _ suggestions: [ACPPromptSuggestion],
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) {
        guard let acknowledgement else {
            persistPromptSuggestions(suggestions)
            return
        }
        if suggestions.isEmpty {
            acknowledgeAfterQueuedPersistence(acknowledgement)
            return
        }
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence({ persistence in
            try await persistence.setPromptSuggestionsAndReport(
                sessionId: sessionId, suggestions: suggestions, fence: fence
            )
        }, completion: { persisted in
            if persisted == true {
                acknowledgement()
            }
        })
    }

    /// Applies a `_auth/status_update` notification. Unlike a failed-prompt
    /// `authRequired`, the connection here is healthy — the agent is simply
    /// reporting it has no signed-in credentials yet — so this shows the
    /// existing sign-in banner without tearing the runner/connection down.
    /// A later update reporting a signed-in kind clears the banner again.
    private func applyAuthStatus(
        _ status: ACPAuthStatus,
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement? = nil
    ) {
        guard isConnectionCurrent() else { return }
        session.authStatus = status
        if status.kind == .none {
            session.setupState = .needsAuth(methods: session.authMethods, reason: nil)
        } else if case .needsAuth = session.setupState {
            session.setupState = .ready
        }
        // Persisted so an app restart can restore it before any attach
        // happens: a broker-adopted reattach serves a cached `initialize`
        // and never re-emits this notification for that attach.
        //
        // Fenced like every other runner-owned mutation: during a
        // cross-window takeover this runner can still be draining a
        // buffered status after its lease was replaced. Without the fence,
        // that stale write could land after the new owner already
        // persisted a newer status and silently overwrite it.
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        if let acknowledgement {
            // Hold the broker's replay cursor back — via `acknowledgement`,
            // called only once this write actually lands — until the
            // status is durable, so a crash between delivery and
            // persistence doesn't cause the next process's replay to skip
            // this notification and restore a stale or nil status.
            enqueuePersistence({ persistence in
                try await persistence.setAuthStatus(sessionId: sessionId, status: status, fence: fence)
            }, completion: { persisted in
                if persisted == true {
                    acknowledgement()
                }
            })
        } else {
            enqueuePersistence { persistence in
                _ = try await persistence.setAuthStatus(sessionId: sessionId, status: status, fence: fence)
            }
        }
    }

    /// Applies every update the client had yielded when this was called,
    /// including ones `updatesTask` has not dequeued yet. Bounded by
    /// cancellation (`stop()` cancels `updatesTask` too) and by the
    /// connection being replaced: past either, nothing more would apply.
    private func drainYieldedUpdates() async {
        let updateWatermark = connection.client.yieldedUpdateCount
        while appliedUpdateCount < updateWatermark, !Task.isCancelled, isConnectionCurrent() {
            await Task.yield()
            flushPendingIncomingUpdates()
        }
    }

    /// Folds the decoded `_meta.permission` presentation and the outcome
    /// (auto-run, remembered decision, or user click — `evaluate` already
    /// resolved all three the same way) into the matching persisted tool
    /// call, so a later hydration of this transcript still shows the same
    /// title/reason/chosen-option context. Materializes the row from the
    /// permission request's own toolCall snapshot when it hasn't landed
    /// yet. A no-op only when there is nothing worth persisting at all.
    ///
    /// Gated on `holdsLeaseForWrite()`, matching `applyAuthStatus` and every
    /// other runner-owned mutation: `stop()` cancelling a parked
    /// `policy.evaluate` (via `userCancelled()`) resumes this same loop
    /// iteration, which keeps running past the cancellation to reach this
    /// call — without the guard, a detached/superseded runner could still
    /// mutate (and even materialize a new row into) the shared session
    /// transcript after losing write ownership during a takeover.
    private func persistPermissionDecision(params: ACPPermissionRequestParams, response: ACPPermissionResponse) async {
        guard holdsLeaseForWrite() else { return }
        // `session/update` and `session/request_permission` arrive on two
        // independent async streams (ACPStdioClient). A fast decision
        // (auto-run, or an early $/cancel_request) can reach here with no
        // suspension of its own, while an update already yielded into the
        // other stream hasn't been dequeued by updatesTask yet —
        // flushPendingIncomingUpdates() only drains what updatesTask has
        // already dequeued into its own buffer, so it can't see that
        // update either. Drain to the exact watermark already yielded
        // (yieldedUpdateCount/appliedUpdateCount, the same pair
        // deferCompletedOutputBoundaryUntilUpdatesDrain() uses) rather
        // than guessing an attempt count, so a materialized/merged tool
        // call row never jumps ahead of a preceding agent/thought message
        // regardless of how many updates are queued.
        await drainYieldedUpdates()
        guard !Task.isCancelled, isConnectionCurrent() else { return }
        // Re-check: holdsLeaseForWrite() above can no longer speak for
        // "now" after the suspensions just above — a cross-window takeover
        // could have seized the lease in the interim. persistIndices below
        // still gates the actual disk write, but mergePermissionDecision
        // itself mutates the shared in-memory transcript synchronously, so
        // that mutation needs its own fresh check.
        guard holdsLeaseForWrite() else { return }
        let chosenOption: ACPPermissionOption?
        let wasCancelled: Bool
        switch response.outcome {
        case .selected(let optionId):
            chosenOption = params.options.first { $0.optionId == optionId }
            wasCancelled = false
        case .cancelled:
            chosenOption = nil
            wasCancelled = true
        }
        // A permission request can name a registered child's own session,
        // not the root — its resulting row belongs in that child's own
        // transcript. See `ACPSession.mergePermissionDecision`.
        let subagentSessionId = session.subagentRun(params.sessionId) != nil ? params.sessionId : nil
        guard let index = session.mergePermissionDecision(
            toolCall: params.toolCall,
            presentation: ACPPermissionPresentation(metadata: params.metadata),
            chosenOption: chosenOption,
            mcpServerName: params.toolCall.mcpServerName,
            wasCancelled: wasCancelled,
            subagentSessionId: subagentSessionId
        ) else { return }
        if let subagentSessionId {
            // Not part of any OpenCode dual-write lifecycle batch — a
            // transient failure here must not withhold a LATER, unrelated
            // child update's own durable acknowledgement.
            persistSubagentIndices(
                [index], subagentSessionId: subagentSessionId, participatesInLifecycleBatch: false)
        } else {
            persistIndices([index], requiresLease: true)
        }
    }

    private func receiveIncomingUpdate(_ update: ACPSessionUpdateParams) {
        guard let loadID = loadReplayHold?.loadID else {
            enqueueIncomingUpdate(update)
            return
        }
        // Appended in place: a local copy would share the buffer and copy it
        // on every update, which is quadratic for a long replay.
        loadReplayHold?.updates.append((update, dequeuedUpdateCount))
        guard ACPLoadReplayEnd.ends(update.update, loadID: loadID) else { return }
        loadReplayEndReceived = true
        releaseHeldLoadReplay()
        onLoadReplayEnd?()
    }

    private func enqueueIncomingUpdate(_ update: ACPSessionUpdateParams, streamIndex: Int? = nil) {
        guard isConnectionCurrent() else { return }
        // The diffPatch gate, at the one intake every live and broker-replayed
        // update passes. `session.diffPatch` is this connection's own
        // initialize result; a patch it never negotiated is shown as
        // unavailable rather than trusted.
        let update = session.diffPatch == nil ? update.markingDiffPatchesUnnegotiated() : update
        let receivedWhileHoldingLease = holdsLeaseForWrite()
        // A child session's update never touches a parent row, so it must
        // not capture a compare-and-swap base for one (its tool-call ids
        // live in the child's own transcript).
        if receivedWhileHoldingLease, !isSubagentUpdate(update) {
            capturePersistedBasesForIncomingUpdate(update.update)
        }
        pendingIncomingUpdates.append(.init(
            params: update,
            receivedWhileHoldingLease: receivedWhileHoldingLease,
            streamIndex: streamIndex ?? dequeuedUpdateCount
        ))
        guard incomingUpdateFlushTask == nil else { return }
        incomingUpdateFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.incomingUpdateCoalesceNanos)
            guard !Task.isCancelled else { return }
            guard self.isConnectionCurrent() else { return }
            self.flushPendingIncomingUpdates()
        }
    }

    private func capturePersistedBasesForIncomingUpdate(_ update: ACPSessionUpdate) {
        for index in persistedCandidateIndices(for: update) {
            capturePersistedBaseIfNeeded(at: index)
        }
    }

    private func persistedCandidateIndices(for update: ACPSessionUpdate) -> Set<Int> {
        let messages = session.transcript.messages
        switch update {
        case .agentMessageChunk(let chunk):
            if let messageId = chunk.messageId,
               let index = session.transcript.messageIndex(messageId: messageId, kind: .agent) {
                return [index]
            }
            return messages.indices.reversed().first { index in
                if case .agent = messages[index] {
                    return true
                }
                return false
            }.map { [$0] } ?? []
        case .agentThoughtChunk(let chunk):
            if let messageId = chunk.messageId,
               let index = session.transcript.messageIndex(messageId: messageId, kind: .thought) {
                return [index]
            }
            return messages.indices.reversed().first { index in
                if case .thought = messages[index] {
                    return true
                }
                return false
            }.map { [$0] } ?? []
        case .toolCallUpdate(let update):
            return session.transcript.toolCallIndex(toolCallId: update.toolCallId).map { [$0] } ?? []
        case .compactionSummaryChunk(let chunk):
            return session.transcript.toolCallIndex(
                toolCallId: ACPSession.contextCompactionToolCallId(chunk.compactionId)
            ).map { [$0] } ?? []
        case .toolCall, .compactionUpdate,
             .userMessageChunk, .plan, .availableModelsUpdate,
             .currentModeUpdate, .currentModelUpdate, .sessionInfoUpdate,
             .sessionConfigOptionsUpdate, .availableCommandsUpdate,
             .usageUpdate, .notice, .subagentSpawned, .subagentStateUpdate, .asyncTask, .cursorUpdate, .cursorCleared, .unknown,
             .planUpdate, .planRemoved:
            return []
        }
    }

    private func flushPendingIncomingUpdates(
        flushQueueWhenBoundaryReady: Bool = true,
        treatBufferedUpdatesAsPromptOwned: Bool = false
    ) {
        incomingUpdateFlushTask?.cancel()
        incomingUpdateFlushTask = nil
        guard isConnectionCurrent() else {
            pendingIncomingUpdates.removeAll()
            return
        }
        guard !steeringRowPersistencePending, !pendingIncomingUpdates.isEmpty else { return }
        let updates = pendingIncomingUpdates
        pendingIncomingUpdates.removeAll(keepingCapacity: true)
        let outerStreamIndex = applyingStreamIndex
        defer { applyingStreamIndex = outerStreamIndex }
        for update in updates {
            applyingStreamIndex = update.streamIndex
            applyIncomingUpdate(
                update.params,
                bufferedUpdateReceivedWhileHoldingLease: update.receivedWhileHoldingLease,
                flushQueueWhenBoundaryReady: flushQueueWhenBoundaryReady,
                treatBufferedUpdatesAsPromptOwned: treatBufferedUpdatesAsPromptOwned
            )
        }
    }

    private func applyIncomingUpdate(
        _ params: ACPSessionUpdateParams,
        bufferedUpdateReceivedWhileHoldingLease: Bool = true,
        flushQueueWhenBoundaryReady: Bool = true,
        treatBufferedUpdatesAsPromptOwned: Bool = false
    ) {
        if steeringRowPersistencePending {
            pendingIncomingUpdates.append(.init(
                params: params, receivedWhileHoldingLease: bufferedUpdateReceivedWhileHoldingLease,
                streamIndex: applyingStreamIndex))
            return
        }

        guard isConnectionCurrent() else { return }
        let durableConsumptionAcknowledgement = params.durableConsumptionAcknowledgement
        observedUpdateCount += 1
        appliedUpdateCount += 1
        // Raised only while one update of the window is being applied, so
        // the flag on the (longer-lived) session can never outlast it.
        let appliesLoadHistory = unsuppressedLoadReplayTarget.map { observedUpdateCount <= $0 } ?? false
        if appliesLoadHistory { session.isApplyingUnsuppressedLoadReplay = true }
        defer {
            if appliesLoadHistory { session.isApplyingUnsuppressedLoadReplay = false }
            if let target = unsuppressedLoadReplayTarget, observedUpdateCount >= target {
                unsuppressedLoadReplayTarget = nil
            }
        }
        if case .asyncTask(let update) = params.update {
            let root = session.remoteSessionId ?? sessionId
            if params.sessionId == root || session.subagentRun(params.sessionId) != nil {
                let identity = ACPBackgroundTask(ownerSessionId: params.sessionId,
                    asyncTaskId: update.asyncTaskId, name: update.asyncTaskId).id
                let previous = session.backgroundTasks.first(where: { $0.id == identity })
                var dirty = session.applyBackgroundTask(update, ownerSessionId: params.sessionId)
                if params.sessionId == root {
                    noteAutonomousCycle(
                        identity: identity, wasKnown: previous != nil, wasActive: previous?.isActive == true)
                }
                // An identical replay can match a mutation whose earlier write
                // failed. Save its current row before consuming the broker event.
                if let index = session.transcript.toolCallIndex(toolCallId: identity) { dirty.insert(index) }
                observedBackgroundTaskIds.insert(identity)
                let wakeId = session.backgroundTasks.first(where: { $0.id == identity })?.wakeId
                if dirty.isEmpty {
                    acknowledgeAfterQueuedPersistence(durableConsumptionAcknowledgement)
                } else {
                    flushStreamingPersist()
                    persistIndices(dirty, completion: { [weak self] persisted in
                        guard persisted else { return }
                        self?.enqueuePendingBackgroundWakes(persistedWakeIds: Set(wakeId.map { [$0] } ?? []))
                        durableConsumptionAcknowledgement?()
                    })
                }
            } else {
                acknowledgeAfterQueuedPersistence(durableConsumptionAcknowledgement)
            }
            if suppressingLoadReplay, let target = loadReplaySuppressionTarget,
               observedUpdateCount >= target {
                finishLoadReplaySuppression()
            }
            applyPendingCompletedOutputBoundaryIfReady(flushQueueWhenReady: flushQueueWhenBoundaryReady)
            return
        }
        if pendingAutonomousUsage != nil, !activePromptSent, !suppressingLoadReplay, !isSubagentUpdate(params),
           case .usageUpdate(let info) = params.update, let cost = info.cost {
            reportAutonomousUsage(cost: ACPTurnCost(known: cost))
        }
        if isSubagentUpdate(params) {
            applySubagentUpdate(
                params,
                durableConsumptionAcknowledgement: durableConsumptionAcknowledgement)
            // A child update still advances `appliedUpdateCount`, so it can
            // be the one that satisfies a boundary deferred until the
            // buffered updates drain. Skipping the check here would leave
            // the boundary pending — and the queue unflushed — whenever a
            // turn's last buffered notification is child-scoped.
            applyPendingCompletedOutputBoundaryIfReady(flushQueueWhenReady: flushQueueWhenBoundaryReady)
            return
        }
        let preAppliedSessionInfoDirty: Set<Int>?
        if case .sessionInfoUpdate(let info) = params.update {
            flushStreamingPersist()
            preAppliedSessionInfoDirty = session.apply(
                params.update,
                tracksRetryStatus: !suppressingLoadReplay,
                worktreeRoot: worktreePath
            ).union(session.applySessionFailureUpdate(
                info,
                replaying: suppressingLoadReplay,
                promptActive: activePromptID != nil
            )).union(session.applyFileChangeReportUpdate(info))
            applySessionInfoTitle(info)
            if !suppressingLoadReplay, let answer = ACPPredictedPrompt.answer(in: params.update),
               session.agentPrediction.receive(answer) {
                nextPromptLogger.notice("agent predicted \(answer.text?.count ?? 0) characters")
            }
        } else {
            preAppliedSessionInfoDirty = nil
        }
        if suppressingLoadReplay {
            if let dirty = preAppliedSessionInfoDirty {
                persistSessionInfoRows(dirty, of: params.update, acknowledging: durableConsumptionAcknowledgement)
            } else {
                // `.toolCall`/`.toolCallUpdate` reconciliation (pre-existing)
                // and root-level subagent lifecycle reconciliation both
                // return dirty parent-row indices now — persist them and
                // acknowledge only after that succeeds, exactly like the
                // nested (child-addressed) lifecycle branch below already
                // does. Discarding the result and acking unconditionally
                // let a broker-backed reattach advance its cursor without
                // ever storing the row replay just recovered.
                let dirty = session.applySuppressedReplaySideEffects(params.update)
                if dirty.isEmpty {
                    // This specific update produced nothing to persist, but
                    // an EARLIER one in the same replayed batch (the
                    // recovered spawn, typically, for an OpenCode status
                    // frame) can still have a write queued and not yet
                    // complete. Acking immediately here — as a plain,
                    // unconditional call — could advance the broker cursor
                    // before that write lands, or after it fails, either of
                    // which loses the row replay just recovered. Route
                    // through the same queued + fence-revalidating barrier
                    // the nested (child-addressed) branch already uses.
                    acknowledgeAfterQueuedPersistence(durableConsumptionAcknowledgement)
                } else {
                    // This call site is shared by ordinary `.toolCall`/
                    // `.toolCallUpdate` reconciliation and root-level
                    // subagent lifecycle reconciliation — only the latter
                    // is genuinely part of the OpenCode dual-write batch.
                    let isSubagentLifecycleUpdate: Bool
                    switch params.update {
                    case .subagentSpawned, .subagentStateUpdate: isSubagentLifecycleUpdate = true
                    default: isSubagentLifecycleUpdate = false
                    }
                    persistIndices(
                        dirty,
                        participatesInLifecycleBatch: isSubagentLifecycleUpdate,
                        completion: persistenceCompletion(acknowledging: durableConsumptionAcknowledgement)
                    )
                }
            }
            if let target = loadReplaySuppressionTarget,
               observedUpdateCount >= target {
                finishLoadReplaySuppression()
            }
            return
        }
        if let dirty = preAppliedSessionInfoDirty {
            persistSessionInfoRows(dirty, of: params.update, acknowledging: durableConsumptionAcknowledgement)
        } else {
            let isPromptCompletionDrainUpdate = pendingCompletedOutputBoundary
                .map { appliedUpdateCount <= $0.updateCount } ?? false
            let isPromptOwnedBufferedUpdate = bufferedUpdateReceivedWhileHoldingLease
                && (activePromptID != nil || isPromptCompletionDrainUpdate || treatBufferedUpdatesAsPromptOwned)
            let shouldBatchStreamingPersist = shouldBatchStreamingPersist(
                for: params.update,
                isPromptOwnedBufferedUpdate: isPromptOwnedBufferedUpdate,
                hasUnderLeaseBufferedStreamingWrites: !pendingStreamingPersistIndices.isEmpty
            )
            if shouldBatchStreamingPersist {
                // Detect a cross-process takeover BEFORE this chunk mutates
                // the transcript. If the lease has moved, freeze the buffered
                // rows' pre-chunk state so stand-down persists that snapshot,
                // not chunks that belong to the new session owner. Buffered
                // chunks received while the lease was still held are different:
                // they remain owned by this stream even if the coalesced apply
                // happens after activePromptID cleared.
                let holdsLease = holdsLeaseForWrite()
                if !isPromptOwnedBufferedUpdate, !streamingLeaseLost, !holdsLease {
                    freezeStreamingPersistSnapshots()
                    streamingLeaseLost = true
                }
                let dirty = session.apply(params.update, worktreeRoot: worktreePath)
                dismissInterruptedTurnRecoveryAfterLiveActivity(dirty)
                if !streamingLeaseLost {
                    scheduleStreamingPersist(
                        dirty,
                        mayCapturePersistedBases: holdsLease,
                        durableConsumptionAcknowledgement: durableConsumptionAcknowledgement
                    )
                }
            } else {
                let dirty = session.apply(params.update, worktreeRoot: worktreePath)
                dismissInterruptedTurnRecoveryAfterLiveActivity(dirty)
                flushStreamingPersist()
                var suggestionsHandled: Bool = false
                if case .availableCommandsUpdate(let suggestions) = params.update {
                    if durableConsumptionAcknowledgement != nil {
                        // The catalog write must land before the broker's replay
                        // cursor advances, or a crash/failed write in between
                        // loses the pills on the next hydration. Route the
                        // acknowledgement through the suggestion write itself —
                        // same ordering `persistSessionRow` gives config options.
                        persistPromptSuggestionsAndAcknowledge(
                            suggestions,
                            acknowledging: durableConsumptionAcknowledgement
                        )
                        suggestionsHandled = true
                    } else {
                        persistPromptSuggestions(suggestions)
                    }
                }
                // A suggestions update with a durable ack already routed the
                // acknowledgement through its own catalog write; skip the
                // paths below, none of which carry anything to persist for
                // this kind (`dirty` is always empty) and all of which would
                // otherwise ack immediately without waiting for that write.
                // The tail below (models observation, boundary check) still
                // runs either way.
                let isSubagentLifecycleUpdate: Bool
                switch params.update {
                case .subagentSpawned, .subagentStateUpdate: isSubagentLifecycleUpdate = true
                default: isSubagentLifecycleUpdate = false
                }
                if suggestionsHandled {
                    // fall through to the tail only
                } else if case .sessionConfigOptionsUpdate = params.update {
                    persistIndices(dirty)
                    persistSessionRow { persisted in
                        if persisted {
                            durableConsumptionAcknowledgement?()
                        }
                    }
                } else if isSubagentLifecycleUpdate, dirty.isEmpty {
                    // A ROOT-addressed subagent lifecycle update — the
                    // shape both OpenCode-normalized updates take — can be
                    // the trailing half of a batch sharing one wire frame's
                    // ack with an earlier update whose real write (the
                    // synthetic spawn, typically) is still queued.
                    // `persistIndices`' empty-indices fast path below acks
                    // synchronously without waiting for that write or
                    // re-checking the fence; this barrier does both.
                    acknowledgeAfterQueuedPersistence(durableConsumptionAcknowledgement)
                } else if dirty.isEmpty {
                    // Nothing of its own to write, and no batch to end.
                    acknowledgeBehindQueuedPersistence(durableConsumptionAcknowledgement)
                } else {
                    // This IS genuinely part of the OpenCode dual-write
                    // lifecycle batch when the update is spawn/state — every
                    // other kind (plan, toolCall, etc.) is ordinary content
                    // unrelated to any batch and must not couple with one.
                    persistIndices(
                        dirty,
                        participatesInLifecycleBatch: isSubagentLifecycleUpdate,
                        completion: persistenceCompletion(acknowledging: durableConsumptionAcknowledgement)
                    )
                }
            }
        }
        switch params.update {
        case .availableModelsUpdate, .sessionConfigOptionsUpdate:
            onChipsObserved?(session.agentId, session.chipState)
        case .sessionInfoUpdate(let info):
            observeSteeringThreadStatus(info)
        default:
            break
        }
        applyPendingCompletedOutputBoundaryIfReady(flushQueueWhenReady: flushQueueWhenBoundaryReady)
    }

    private func dismissInterruptedTurnRecoveryAfterLiveActivity(_ touchedIndices: Set<Int>) {
        guard activePromptID == nil,
              holdsLeaseForWrite(),
              touchedIndices.contains(where: {
                  session.transcript.messages.indices.contains($0)
                      && session.transcript.messages[$0].isAgentSideProgress
              })
        else { return }
        let changes = session.dismissInterruptedTurnRecoveryAfterActivity()
        if changes.queueChanged { persistQueue() }
        if changes.directTurnChanged { persistDirectTurnInFlight() }
    }

    /// Whether an incoming update belongs to a native subagent rather than
    /// to this session.
    ///
    /// An ALLOWLIST on purpose: only a session id Alas has already seen
    /// announced by `subagent_spawned` counts as a child. The runner has
    /// never filtered on `sessionId`, and agents that ignore the subagent
    /// capability must keep behaving exactly as before, so anything
    /// unrecognized still flows into the parent transcript.
    private func isSubagentUpdate(_ params: ACPSessionUpdateParams) -> Bool {
        session.subagentRun(params.sessionId) != nil
    }

    /// Applies a child-scoped update to its own transcript. Child rows are
    /// deliberately kept out of the parent's streaming-persist machinery:
    /// they have their own table, their own row ids, and they can never be
    /// the row a prompt's completion boundary is waiting on.
    private func applySubagentUpdate(
        _ params: ACPSessionUpdateParams,
        durableConsumptionAcknowledgement: ACPDurableConsumptionAcknowledgement?
    ) {
        defer {
            if suppressingLoadReplay,
               let target = loadReplaySuppressionTarget,
               observedUpdateCount >= target {
                finishLoadReplaySuppression()
            }
        }
        switch params.update {
        case .subagentSpawned, .subagentStateUpdate:
            // A nested collaborator is announced on ITS parent's session,
            // which is a child of ours. Register it flat on the root rather
            // than dropping it: otherwise its own session id never enters
            // the allowlist and its output would be applied to the root
            // transcript as ordinary parent output. This is the same shape
            // the OpenCode variant already produces, where every
            // descendant is reported against the root regardless of depth.
            //
            // Lifecycle updates are reconciled even while replay is
            // suppressed — they are idempotent and keyed by child session
            // id, and the replay may carry the only copy of a terminal
            // state the previous process never committed. Root-level
            // spawns already take that path via
            // `applySuppressedReplaySideEffects`; a nested one must not
            // behave differently just because it is addressed one level
            // down.
            let dirty = suppressingLoadReplay
                ? session.applySuppressedReplaySideEffects(params.update)
                : session.apply(params.update)
            if dirty.isEmpty {
                acknowledgeAfterQueuedPersistence(durableConsumptionAcknowledgement)
            } else {
                // This IS genuinely part of the OpenCode dual-write
                // lifecycle batch — a nested spawn/state update sharing an
                // ack with a sibling write in the same normalized pair.
                persistIndices(
                    dirty,
                    participatesInLifecycleBatch: true,
                    completion: persistenceCompletion(acknowledging: durableConsumptionAcknowledgement))
            }
        default:
            // The child transcript was restored from SQLite at hydration,
            // so a `session/load` replay of its content is USUALLY a pure
            // duplicate — but persistence is asynchronous, and a chunk the
            // agent already sent (and therefore resends during replay) can
            // be missing from SQLite if the app quit before its queued
            // write landed. `applySubagentReplayedUpdate` resets a row on
            // its first replayed touch and rebuilds it from what replay
            // actually sends, so an already-complete row is unaffected and
            // a partially- or fully-lost one is recovered.
            //
            // Facts about the child itself (its config, delegation links)
            // live on its PARENT row. Any `session/load` replay resends
            // them as history, suppressed or not.
            let parentDirty = session.applySubagentSessionFacts(
                params.update,
                subagentSessionId: params.sessionId,
                live: !suppressingLoadReplay && !session.isApplyingUnsuppressedLoadReplay)
            let dirty = suppressingLoadReplay
                ? session.applySubagentReplayedUpdate(
                    params.update, subagentSessionId: params.sessionId)
                : session.applySubagentUpdate(
                    params.update, subagentSessionId: params.sessionId)
            let acknowledgement = persistenceCompletion(acknowledging: durableConsumptionAcknowledgement)
            if !parentDirty.isEmpty {
                // Never `persistSessionRow`: the root's own
                // `config_option_values` must not pick up a child's config.
                // In the same lifecycle batch as the child write below, so a
                // failed parent write withholds the shared acknowledgement.
                flushStreamingPersist()
                persistIndices(
                    parentDirty,
                    participatesInLifecycleBatch: true,
                    completion: dirty.isEmpty ? acknowledgement : nil)
            }
            if !dirty.isEmpty {
                persistSubagentIndices(
                    dirty,
                    subagentSessionId: params.sessionId,
                    completion: acknowledgement)
            } else if parentDirty.isEmpty {
                acknowledgeAfterQueuedPersistence(durableConsumptionAcknowledgement)
            }
        }
    }

    /// Acknowledges a durable subagent lifecycle update that wrote nothing
    /// itself, but only once everything already queued has been written
    /// AND the writer lease still checks out at that point.
    ///
    /// Both call sites are batch tails: a root-addressed spawn/state update
    /// (OpenCode's `ACPOpenCodeChildUpdate.normalized` puts the ack on the
    /// LAST of several updates sharing one wire frame) and a nested
    /// lifecycle update reconciled during suppressed replay. In both cases
    /// an earlier update's real write (the synthetic spawn row, typically)
    /// can still be queued. Persistence operations are serialized through
    /// `enqueuePersistence`, so waiting behind the queue orders this
    /// correctly against that write — but ordering alone doesn't prove the
    /// write succeeded: if a takeover invalidated the fence in that same
    /// window, the earlier write stored nothing, and acknowledging anyway
    /// would tell the broker we consumed a row that was never persisted.
    ///
    /// So this re-validates the SAME fence with an empty write of its own,
    /// exactly like `persistSubagentIndices`' real writes do — an empty
    /// array is a no-op for `upsertSubagentMessages`, but `withLeaseFence`
    /// still checks the fence against the live lease row before running it,
    /// so the round trip is a genuine, current answer rather than the
    /// cached `canWrite()` snapshot this method also uses as a fast bail.
    ///
    /// That alone still isn't the whole story: the fence only proves the
    /// LEASE is fine, not that the preceding write itself succeeded — a
    /// transient failure unrelated to the lease (a SQLite `step` error,
    /// say) would pass this barrier's own fence check while the earlier
    /// write stored nothing. So the completion also folds in
    /// `lastQueuedPersistenceSucceeded`. Only lifecycle-batch writes update
    /// that flag (`participatesInLifecycleBatch`, and every subagent write
    /// by default), so this answers for a failed batch write, not for an
    /// ordinary row or queue write queued ahead of it.
    private func acknowledgeAfterQueuedPersistence(
        _ acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) {
        guard let acknowledgement else { return }
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        enqueuePersistence({ persistence in
            try await persistence.persistSubagentMessages([], fence: fence)
        }, completion: { [weak self] persisted in
            guard let self else { return }
            // Combine with the PRECEDING queued write's outcome (read
            // before this line overwrites it) rather than just this
            // barrier's own fence check: a batch's real write can fail for
            // a reason unrelated to the lease, which this barrier's own
            // empty write — valid fence, nothing to actually store — would
            // not surface on its own.
            let succeeded = persisted == true && self.lastQueuedPersistenceSucceeded
            // This call always carries a real acknowledgement (the guard
            // above returns otherwise), so it is ALWAYS the acknowledgement
            // boundary of its batch — reset unconditionally, regardless of
            // outcome, so a failure here can't block a later, unrelated one.
            self.lastQueuedPersistenceSucceeded = true
            if succeeded {
                acknowledgement()
            }
        })
    }

    /// For a durable update that wrote nothing and ends no lifecycle batch:
    /// orders its acknowledgement behind everything already queued. It answers
    /// for a batch failure still waiting on its boundary, but leaves that
    /// failure for the boundary to consume, which
    /// `acknowledgeAfterQueuedPersistence` would not.
    private func acknowledgeBehindQueuedPersistence(
        _ acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) {
        guard let acknowledgement else { return }
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        enqueuePersistence({ persistence in
            try await persistence.persistSubagentMessages([], fence: fence)
        }, completion: { [weak self] persisted in
            guard let self, persisted == true, self.lastQueuedPersistenceSucceeded else { return }
            acknowledgement()
        })
    }

    /// Persists the named rows of a child transcript.
    @discardableResult
    public func persistSubagentIndices(
        _ indices: Set<Int>,
        subagentSessionId: String,
        participatesInLifecycleBatch: Bool = true,
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard holdsLeaseForWrite() else { return false }
        let run = session.subagentRun(subagentSessionId)
        let messages = run?.messages ?? []
        var rows: [ACPStoredSubagentMessage] = []
        for index in indices.sorted() {
            guard let run else { break }
            guard index >= 0, index < messages.count else { continue }
            let message = messages[index]
            guard let payload = try? ACPMessageCodec.encode(message) else { continue }
            // The row's SQL seq, NOT its array index: persistence can leave
            // gaps, and using the index here would let a row recovered by
            // replay — appended at whatever position it lands in the
            // compacted in-memory array — overwrite an unrelated row still
            // holding that index's old seq. See `ACPSubagentRun.restore`.
            let seq = run.seq(at: index)
            rows.append(ACPStoredSubagentMessage(
                id: ACPStoredSubagentMessage.rowId(
                    sessionId: sessionId,
                    subagentSessionId: subagentSessionId,
                    seq: seq),
                sessionId: sessionId,
                subagentSessionId: subagentSessionId,
                kind: message.kind,
                seq: seq,
                payload: payload,
                createdAt: Int64(run.createdAt(at: index).timeIntervalSince1970)))
        }
        // Nothing to write still has to answer for the batch when it carries
        // the acknowledgement: a parent-row write queued just before it (a
        // child's observed facts) may yet fail, and acknowledging right away
        // would skip that outcome. The empty write below orders behind it and
        // folds it in, like `acknowledgeAfterQueuedPersistence`.
        if rows.isEmpty, completion == nil || !participatesInLifecycleBatch {
            completion?(true)
            return true
        }
        let fence = leaseFenceProvider()
        let subagentRows = rows
        enqueuePersistence({ persistence in
            // Return the fence's verdict rather than discarding it: a write
            // rejected because ownership moved mid-flight stores nothing and
            // must NOT acknowledge the durable update, or the child's output
            // is dropped instead of being replayed to the new writer.
            try await persistence.persistSubagentMessages(subagentRows, fence: fence)
        }, completion: { [weak self] persisted in
            guard let self else { return }
            // Mirrors learn about new rows through this notifier — gated on
            // THIS write's own outcome alone, not the batch-combined
            // `succeeded` below. A child that streams without touching its
            // synthetic parent row would otherwise stay invisible to
            // another instance until the next parent-row write (its
            // terminal state, at the earliest).
            //
            // Deliberately NOT `onMessageActivity`: that moves the recents
            // ordering by bumping `updatedAt` in memory, while
            // `upsertSubagentMessages` — unlike `upsertMessages` — does not
            // bump it in SQLite, so the two would disagree. The spawn and
            // the terminal state both write parent rows, so a subagent run
            // still registers as activity at both ends.
            if persisted == true, !subagentRows.isEmpty {
                self.onPersist?()
            }
            guard participatesInLifecycleBatch else {
                completion?(persisted == true)
                return
            }
            // Combine with the PRECEDING queued write's outcome (read
            // before this overwrites it) rather than record only this
            // write's own result: an OpenCode batch's spawn write can fail
            // for a reason this write's own success says nothing about, and
            // this write's own completion — unlike the barrier's — is what
            // acknowledges the batch's shared cursor when it carries the ack.
            let succeeded = persisted == true && self.lastQueuedPersistenceSucceeded
            // `completion` (the caller's, not this closure) is non-nil
            // exactly when THIS write carries the batch's real acknowledgement
            // — i.e. this is the batch's boundary — so only reset there.
            // A nil `completion` means more of the same batch is still
            // coming (the spawn half of an OpenCode pair, typically), and
            // this write's outcome must propagate forward to it rather
            // than being cleared here.
            self.lastQueuedPersistenceSucceeded = completion == nil ? succeeded : true
            completion?(succeeded)
        })
        return true
    }

    /// An update that writes nothing still acknowledges behind the queue: an
    /// earlier update's row can be unwritten, and this ack would pass it. One
    /// update can carry a failure record and a report, and writing the row of
    /// one says nothing about the row of the other, so each is checked even
    /// when the other wrote.
    private func persistSessionInfoRows(
        _ dirty: Set<Int>,
        of update: ACPSessionUpdate,
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) {
        var rows = dirty
        if acknowledgement != nil, case .sessionInfoUpdate(let info) = update {
            if session.sessionFailure != nil,
               case .record(let record) = ACPSessionFailureSignal.from(metadata: info.metadata) {
                rows.formUnion(unconfirmedIncidentRow(id: record.id))
            }
            if session.agentFileChangeReport != nil,
               case .report(let report) = ACPAgentFileChangeReportSignal.from(metadata: info.metadata) {
                rows.formUnion(unconfirmedRow(at: session.transcript.fileChangeReportIndex(requestId: report.requestId)))
            }
        }
        if rows.isEmpty {
            acknowledgeBehindQueuedPersistence(acknowledgement)
        } else {
            persistIndices(rows, completion: persistenceCompletion(acknowledging: acknowledgement))
        }
    }

    private func unconfirmedIncidentRow(id: String) -> Set<Int> {
        unconfirmedRow(at: session.transcript.failureIncidentIndex(id: id))
    }

    /// A record or report that changes nothing can still be the redelivery of
    /// one whose row never reached the store, because the in-memory row makes it
    /// a no-op. Acknowledging it would move the cursor past that row, so unless
    /// this runner's own write confirmed the row, it is written again. A row
    /// hydrated from the store, or trimmed from `lastPersistedPayloads`, is
    /// rewritten with the same bytes.
    private func unconfirmedRow(at index: Int?) -> Set<Int> {
        guard let index,
              let payload = try? ACPMessageCodec.encode(messageForPersistence(session.transcript.messages[index])),
              lastPersistedPayloads[index] != payload
        else { return [] }
        return [index]
    }

    private func persistenceCompletion(
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) -> ((Bool) -> Void)? {
        guard let acknowledgement else { return nil }
        return { succeeded in
            if succeeded {
                acknowledgement()
            }
        }
    }

    #if DEBUG
    public var pendingIncomingUpdateCountForTesting: Int { pendingIncomingUpdates.count }
    public var heldLoadReplayCountForTesting: Int { loadReplayHold?.updates.count ?? 0 }

    public func applyIncomingUpdateForTesting(_ params: ACPSessionUpdateParams) {
        applyIncomingUpdate(params)
    }
    #endif

    public func suppressLoadReplay(throughYieldedUpdateCount target: Int) {
        guard target > observedUpdateCount else { return }
        if !suppressingLoadReplay {
            suppressingLoadReplay = true
            session.beginSuppressedReplaySideEffects()
        }
        loadReplaySuppressionTarget = max(loadReplaySuppressionTarget ?? 0, target)
    }

    /// Marks the updates yielded so far as a `session/load` replay that is
    /// applied live — there was no hydrated transcript to suppress it
    /// against — so the child observations it resends stay historical.
    public func treatLoadReplayAsHistory(throughYieldedUpdateCount target: Int) {
        guard target > observedUpdateCount else { return }
        unsuppressedLoadReplayTarget = max(unsuppressedLoadReplayTarget ?? 0, target)
    }

    /// Holds an unsuppressed `session/load` replay, unapplied, until the
    /// adapter's end event for `loadID` says it is whole (`ACPLoadReplayEnd`).
    /// The end event then applies it as history at once, before the load
    /// response. Without one, the load's outcome decides:
    /// `releaseHeldLoadReplay()` after a successful response,
    /// `discardHeldLoadReplay()` after a failed one. Call before `start()`.
    public func holdLoadReplay(untilEndOf loadID: String) {
        guard !suppressingLoadReplay, loadReplayHold == nil else { return }
        loadReplayHold = (loadID, [])
        loadReplayEndReceived = false
    }

    /// Applies a held load replay as history. After a response the manager
    /// has already set the history window, which this keeps as it is.
    public func releaseHeldLoadReplay() {
        guard let hold = loadReplayHold else { return }
        loadReplayHold = nil
        if unsuppressedLoadReplayTarget == nil {
            treatLoadReplayAsHistory(throughYieldedUpdateCount: dequeuedUpdateCount)
        }
        for held in hold.updates {
            enqueueIncomingUpdate(held.params, streamIndex: held.streamIndex)
        }
        flushPendingIncomingUpdates()
    }

    /// Takes every update the client had yielded when this was called off
    /// the stream while a load replay is held. A failed load's response and
    /// its updates arrive on separate streams, so its end event can still be
    /// queued when the error is seen; call this before deciding to discard.
    /// Applies every update the connection has yielded so far, rather than
    /// leaving some in the coalescing buffer: a reader that commits a cursor
    /// or clears the transcript after a request needs that request's
    /// updates applied first.
    public func applyYieldedUpdates() async {
        let watermark = connection.client.yieldedUpdateCount
        while dequeuedUpdateCount < watermark, !stopped, !Task.isCancelled,
              updatesTask?.isCancelled == false, isConnectionCurrent() {
            await Task.yield()
        }
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
    }

    public func awaitHeldLoadReplayDelivery() async {
        let watermark = connection.client.yieldedUpdateCount
        while loadReplayHold != nil, dequeuedUpdateCount < watermark, !stopped, !Task.isCancelled,
              updatesTask?.isCancelled == false, isConnectionCurrent() {
            await Task.yield()
        }
    }

    /// Drops a held load replay that never ended, so a partial history is
    /// not shown. It goes through load replay suppression, as a failed load's
    /// replay did before the hold existed: reconciled, counted, and
    /// acknowledged, so a broker does not deliver it again.
    public func discardHeldLoadReplay() {
        guard let hold = loadReplayHold else { return }
        loadReplayHold = nil
        suppressLoadReplay(throughYieldedUpdateCount: dequeuedUpdateCount)
        for held in hold.updates {
            enqueueIncomingUpdate(held.params, streamIndex: held.streamIndex)
        }
        flushPendingIncomingUpdates()
    }

    public func finishSuppressingLoadReplay(throughYieldedUpdateCount target: Int) {
        guard suppressingLoadReplay else { return }
        loadReplaySuppressionTarget = target
        flushPendingIncomingUpdates()
        if observedUpdateCount >= target {
            finishLoadReplaySuppression()
        }
    }

    /// An adapter that settles a turn at its result announces each autonomous follow-up cycle as a root-owned `turn`
    /// task. A live one starting is new output, so its text may cross the streaming boundary; one ending outside any
    /// prompt, on its own or stopped, leaves its cost to report on its own. A prompt sent meanwhile took the cycle
    /// over and owns its cost.
    private func noteAutonomousCycle(identity: String, wasKnown: Bool, wasActive: Bool) {
        guard session.settlesAtResult, !suppressingLoadReplay,
              let task = session.backgroundTasks.first(where: { $0.id == identity }), task.taskType == "turn"
        else { return }
        // Only a cycle first seen now: a late replayed start of a known one must not let replay through.
        if !wasKnown, task.isActive {
            session.allowsStreamingBoundaryCrossing = true
            if activePromptSent { takenOverCycles.insert(identity) }
        }
        guard wasActive, !task.isActive else { return }
        guard takenOverCycles.remove(identity) == nil,
              ["completed", "failed", "stopped"].contains(task.state), !activePromptSent else { return }
        // A cycle whose cost never came is reported with what did before the next one replaces it.
        reportAutonomousUsage(cost: nil)
        pendingAutonomousUsage = (
            Int64(task.startedAt.timeIntervalSince1970 * 1000), applyingStreamIndex ?? dequeuedUpdateCount)
    }

    /// Whether the active prompt has gone out. One still preparing (checkpoints, attachments, context) has taken no
    /// cycle over yet: a cycle ending meanwhile, and its cost, stay background usage.
    private var activePromptSent: Bool {
        activePromptID.map { sentStreamStarts[$0] != nil } ?? false
    }

    /// The prompt about to go out takes over any autonomous cycle still running.
    private func takeOverRunningCycles() {
        guard session.settlesAtResult else { return }
        let root = session.remoteSessionId ?? sessionId
        for task in session.backgroundTasks where task.isActive && task.taskType == "turn" && task.ownerSessionId == root {
            takenOverCycles.insert(task.id)
        }
    }

    /// Reports the pending autonomous cycle as background usage, with `cost`, or when nil whatever cost-bearing
    /// update arrived on the stream since the cycle finished.
    private func reportAutonomousUsage(cost: ACPTurnCost?) {
        guard let pending = pendingAutonomousUsage else { return }
        pendingAutonomousUsage = nil
        onTurnUsage?(ACPTurnCompletion(
            sessionId: sessionId, startedAt: pending.startedAt, result: .completed, delegatedSource: nil,
            lastAgentText: nil, cost: cost ?? turnCost(streamStart: pending.streamStart),
            sentAt: pending.startedAt, endedAt: Self.now(), model: session.currentModel, background: true))
    }

    private func finishLoadReplaySuppression() {
        suppressingLoadReplay = false
        session.endSuppressedReplaySideEffects()
        // Keep late replay behind the boundary unless this runner owns a
        // new prompt. Live steering bindings resolve per chunk independently.
        if activePromptID == nil, activeGoalControls == 0 {
            session.allowsStreamingBoundaryCrossing = false
        }
    }

    public func stop() {
        defer { session.releaseLegacyProjection(epoch: projectionEpoch) }
        stopped = true
        unsuppressedLoadReplayTarget = nil
        loadReplayHold = nil
        session.pendingQueuePersistenceCount -= deferredQueueAcknowledgements.count
        deferredQueueAcknowledgements.removeAll()
        invalidateNativeSteering()
        turnPublicationGeneration += 1
        discardPendingSuccessfulTurn("stop")
        localTitleTask?.cancel()
        localTitleTask = nil
        flushPendingIncomingUpdates(
            flushQueueWhenBoundaryReady: false,
            treatBufferedUpdatesAsPromptOwned: true
        )
        // A turn whose boundary never comes still reports.
        reportTurnCompletionAwaitingDrain()
        session.clearRetryStatus()
        flushStreamingPersistOnStop()
        // Teardown always shuts this runner's connection down (see
        // `tearDownSession`: the `detach()` path has no runner), so every
        // child dies with it. Marking them here — after the streaming
        // flush, so it cannot cancel that write's debounce — is what stops
        // a reopened session from showing a subagent spinning forever.
        // `persistIndices` requires the writer lease, so an instance that
        // lost it in a takeover records nothing.
        persistIndices(session.markSubagentsDisconnected())
        backgroundWorkObservations.removeAll()
        scheduledQueueWakeTask?.cancel()
        scheduledQueueWakeTask = nil
        incomingUpdateFlushTask?.cancel()
        incomingUpdateFlushTask = nil
        updatesTask?.cancel()
        permissionsTask?.cancel()
        cancelRequestsTask?.cancel()
        filesTask?.cancel()
        terminalsTask?.cancel()
        mcpMessagesTask?.cancel()
        authStatusTask?.cancel()
        authStatusQueryTask?.cancel()
        quotaStatusTasks.forEach { $0.cancel() }
        quotaStatusTasks = []
        // A detach/takeover can land while a permission prompt is parked.
        // userCancel() already resolves it; stop() must too, or the policy's
        // continuation is stranded when we tear the connection down.
        policy.userCancelled()
        // Kill agent-spawned subprocesses now. ACPSessionManager keeps
        // the ACPSession cached after detach, so the session's deinit-
        // time killAll() won't fire on tab close — without this an
        // active `npm test`/`sleep`/server outlives the agent.
        session.terminalHost.killAll()
        onPersist?()
    }

    private func handleTerminalRequest(_ req: ACPTerminalRequest) async {
        let host = self.session.terminalHost
        switch req {
        case .create(let id, let p):
            // Same as file writes: never rely on a permission request alone.
            if session.readOnlyRestricted {
                session.recordReadOnlyBlock("run \(p.command)")
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32002, message: ACPSideQuestion.readOnlyRejection, data: nil)))
                break
            }
            // Gate terminal creation on the lease: a runner that has lost
            // the writer lease must not start new terminal side effects in
            // the brief window before stand-down tears it down. This is
            // defense-in-depth alongside the heartbeat/stand-down path
            // (which calls stop() → terminalHost.killAll() within ~100ms
            // of a takeover ping). Matches the existing file-write gate.
            guard await hasConfirmedLeaseForSideEffect() else {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32003, message: "lease lost to another instance", data: nil)))
                break
            }
            guard !Task.isCancelled, isConnectionCurrent() else {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                break
            }
            do {
                let res = try host.create(p)
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .success(try JSONEncoder().encode(res)))
            } catch ACPTerminalHostError.tooManyTerminals {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32000, message: "too many terminals", data: nil)))
            } catch ACPTerminalHostError.spawnFailed(let msg) {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32000, message: msg, data: nil)))
            } catch {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32000, message: error.localizedDescription, data: nil)))
            }
        case .output(let id, let p):
            do {
                let res = try host.output(p)
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .success(try JSONEncoder().encode(res)))
            } catch ACPTerminalHostError.notFound {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32602, message: "terminal not found", data: nil)))
            } catch {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32000, message: error.localizedDescription, data: nil)))
            }
        case .waitForExit(let id, let p):
            // Capture only the host + client so a long-running waitForExit
            // doesn't pin the runner (and its session) in memory if the
            // session is torn down before the agent's underlying process
            // exits. ACPTerminalHost has no back-reference to ACPSession,
            // so this lets the session deinit (and its killAll()) run
            // while the wait task is still parked on the host.
            let client = self.connection.client
            Task { @MainActor in
                do {
                    let res = try await host.waitForExit(p)
                    client.respondToTerminalRequest(
                        id: id, result: .success(try JSONEncoder().encode(res)))
                } catch ACPTerminalHostError.notFound {
                    client.respondToTerminalRequest(
                        id: id, result: .failure(.init(code: -32602, message: "terminal not found", data: nil)))
                } catch {
                    client.respondToTerminalRequest(
                        id: id, result: .failure(.init(code: -32000, message: error.localizedDescription, data: nil)))
                }
            }
        case .kill(let id, let p):
            // Gate terminal kill on the lease: a former writer that lost
            // the session lease must not mutate terminals for a session
            // another instance now owns. Note: runner.stop() calls
            // terminalHost.killAll() directly (NOT through this handler),
            // so teardown is unaffected by this gate.
            guard await hasConfirmedLeaseForSideEffect() else {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32003, message: "lease lost to another instance", data: nil)))
                break
            }
            guard !Task.isCancelled, isConnectionCurrent() else {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                break
            }
            do {
                try host.kill(p)
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .success(Data("null".utf8)))
            } catch ACPTerminalHostError.notFound {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32602, message: "terminal not found", data: nil)))
            } catch {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32000, message: error.localizedDescription, data: nil)))
            }
        case .release(let id, let p):
            // Gate terminal release on the lease: a former writer that lost
            // the session lease must not mutate terminals for a session
            // another instance now owns. Note: runner.stop() calls
            // terminalHost.killAll() directly (NOT through this handler),
            // so teardown is unaffected by this gate.
            guard await hasConfirmedLeaseForSideEffect() else {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32003, message: "lease lost to another instance", data: nil)))
                break
            }
            guard !Task.isCancelled, isConnectionCurrent() else {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32800, message: "cancelled", data: nil)))
                break
            }
            do {
                try host.release(p)
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .success(Data("null".utf8)))
            } catch ACPTerminalHostError.notFound {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32602, message: "terminal not found", data: nil)))
            } catch {
                self.connection.client.respondToTerminalRequest(
                    id: id, result: .failure(.init(code: -32000, message: error.localizedDescription, data: nil)))
            }
        }
    }

    /// Cancel ownership of any in-flight prompt RPC. The unstructured
    /// `sendNow` task survives `stop()` (it isn't a child task); calling
    /// this marks its `activePromptID` as cancelled so when the RPC
    /// eventually fails (because `connection.shutdown()` killed it) the
    /// catch path treats it as a deliberate cancel — skipping
    /// `setQueueHeadError`. Without this, detach during a queued flush
    /// would persist a `lastError` on the queue head, and the next
    /// attach's `flushQueueIfIdle` would skip it (guard requires
    /// `lastError == nil`), forcing the user to click Retry.
    public func invalidateActivePrompt() {
        invalidateNativeSteering()
        turnPublicationGeneration += 1
        discardPendingSuccessfulTurn("invalidateActivePrompt")
        if let promptID = activePromptID {
            promptLifecycle.forget(promptID)
            cancelledPromptIDs.insert(promptID)
            activePromptID = nil
            activePromptStartedAt = nil
            activePromptDelegatedSource = nil
            activePromptTranscriptFloor = nil
        }
    }

    /// Snapshot the finished turn, record whether it failed, and hand it to
    /// `onTurnCompleted`. Must be called on the main actor inside the
    /// `isActivePrompt` branch so a superseded prompt never reports.
    /// `usageAwaitsResult`: the prompt's result has not arrived yet (a user cancel), so a sent prompt's usage waits
    /// for it, which carries its tokens, for at most `cancelledUsageWait`; `onTurnCompleted` does not.
    /// `reportsAtBoundary`: a completed-output boundary follows. A settling session then reports the turn once that
    /// boundary has applied the updates sent before the result, so a child spawned during the turn already shows as
    /// background work to whoever decides on that report.
    private func emitTurnCompleted(
        _ result: ACPTurnCompletion.Result, promptID: Int, quota: ACPPromptQuota? = nil, usageAwaitsResult: Bool = false,
        reportsAtBoundary: Bool = false
    ) {
        let terminalResult = promptLifecycle.finishV1(promptID, result: result)
        let result = terminalResult ?? result
        // Whatever ended, no directly sent turn is left running.
        setDirectTurnInFlight(false)
        if case .failed(let message) = result {
            session.turnFailure = message
        } else {
            session.turnFailure = nil
        }
        guard let startedAt = activePromptStartedAt else {
            // A recovery prompt is no turn, but a stopped one's usage still waits for its result only so long.
            if usageAwaitsResult { reportUsageWithoutResult(promptID) }
            return
        }
        guard terminalResult != nil else { return }
        // Only consider agent messages this turn actually produced: scanning
        // the whole transcript would quote an EARLIER turn's text whenever
        // this turn's final `agentMessageChunk` is still sitting in the
        // incoming-update coalescing buffer, which is strictly worse than
        // saying nothing (the wake copy has a no-text path for exactly this).
        // `activePromptTranscriptFloor` is the message count captured when
        // this turn's prompt was recorded, so anything at or after it belongs
        // to this turn.
        //
        // This deliberately does NOT wait for the buffer to drain, so a turn
        // whose tail chunk lands late still reports no text rather than
        // partial text. Draining here was tried and reverted: by this point
        // `activePromptID` is already cleared, and forcing the flush collides
        // with the queued-successor dispatch this same completion is in the
        // middle of, deadlocking
        // `userCancelDoesNotCancelQueuedSuccessorStartedByPendingBoundaryFlush`.
        // A settling session's report is deferred into
        // `applyPendingCompletedOutputBoundaryIfReady` (for its background
        // work, not its text); a legacy one keeps reporting here.
        let lastAgentText = turnFinalAgentText()
        let completion = ACPTurnCompletion(
            sessionId: sessionId,
            startedAt: startedAt,
            result: result,
            delegatedSource: activePromptDelegatedSource,
            lastAgentText: lastAgentText,
            quota: quota,
            cost: turnCost(streamStart: activePromptStreamStart),
            sentAt: unreportedPrompts[promptID]?.sentAt,
            endedAt: Self.now(),
            model: unreportedPrompts[promptID]?.model
        )
        activePromptStartedAt = nil
        activePromptDelegatedSource = nil
        activePromptTranscriptFloor = nil
        if reportsAtBoundary, session.settlesAtResult {
            reportTurnCompletionAwaitingDrain()
            turnCompletionAwaitingDrain = completion
        } else {
            onTurnCompleted?(completion)
        }
        // A prompt stopped or failed before it reached the agent is no turn: there is no usage to record.
        guard unreportedPrompts[promptID] != nil else { return }
        guard usageAwaitsResult else {
            unreportedPrompts[promptID] = nil
            reportUsageInOrder(promptID, completion)
            return
        }
        reportUsageWithoutResult(promptID)
    }

    /// When a prompt goes out, in epoch milliseconds, later than any before it: usage history orders turns by it, so
    /// two prompts sent within one millisecond still get their order.
    private func nextSentAt() -> Int64 {
        lastSentAt = max(Self.now(), lastSentAt + 1)
        return lastSentAt
    }

    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Reports a prompt's usage once every prompt sent before it has reported, and with it any later ones it held.
    private func reportUsageInOrder(_ promptID: Int, _ completion: ACPTurnCompletion) {
        heldUsage[promptID] = completion
        reportHeldUsage()
    }

    private func reportHeldUsage() {
        let waitingFor = unreportedPrompts.keys.min() ?? .max
        for promptID in heldUsage.keys.sorted() where promptID < waitingFor {
            if let completion = heldUsage.removeValue(forKey: promptID) { onTurnUsage?(completion) }
        }
    }

    /// The connection is being replaced, and with it this runner: the results its prompts still wait for will not
    /// come. Returns every turn not reported yet, in the order sent; one without its result is a cancelled turn
    /// without tokens. The caller records them, since this runner's reports no longer count once it is replaced.
    /// A prompt that never crossed the transport handoff is no turn: the agent never got it.
    public func takeUnreportedUsage() -> [ACPTurnCompletion] {
        for promptID in unreportedPrompts.keys {
            if promptHandoffs.contains(promptID) {
                heldUsage[promptID] = supersededTurnUsage(promptID, quota: nil, result: .cancelled)
            } else {
                unreportedPrompts[promptID] = nil
            }
        }
        defer { heldUsage = [:] }
        return heldUsage.sorted { $0.key < $1.key }.map(\.value)
    }

    /// A turn's cost is the newest entry before the next prompt went out, so of the entries between two sends only
    /// the newest is ever read: the rest go, which keeps the log as short as the sends tracked.
    private func compactCostLog() {
        let sends = sentStreamStarts.values
        costLog = costLog.indices.filter { i in
            i == costLog.count - 1 || sends.contains { costLog[i].index <= $0 && $0 < costLog[i + 1].index }
        }.map { costLog[$0] }
    }

    private func noteSent(_ promptID: Int, streamStart: Int) {
        sentStreamStarts[promptID] = streamStart
        // ponytail: only the newest bound anything, the few prompts still waiting being older than them.
        if sentStreamStarts.count > 16, let oldest = sentStreamStarts.keys.min() { sentStreamStarts[oldest] = nil }
        // Only prompts not reported yet are ever asked about.
        promptHandoffs.forget(below: unreportedPrompts.keys.min() ?? promptID)
    }

    /// Only an error the agent answered with shows it got the prompt. Any other failure is a prompt that never left
    /// (a closed transport) or a turn lost with the connection, and is not recorded.
    /// Called first thing on a send failure, before a teardown could read the handoff.
    nonisolated private func markUnsentUnlessAgentAnswered(_ promptID: Int, _ error: any Error) {
        if case ACPClientError.jsonrpc = error { return }
        promptHandoffs.markUnsent(promptID)
    }

    private func forgetUsageUnlessAgentAnswered(_ promptID: Int, _ error: any Error) {
        if case ACPClientError.jsonrpc = error { return }
        unreportedPrompts[promptID] = nil
        reportHeldUsage()
    }

    /// Reported once: by the result when it arrives (see `reportSupersededTurnUsage`), or after
    /// `cancelledUsageWait` without tokens.
    private func reportUsageWithoutResult(_ promptID: Int) {
        let sleep = usageWaitSleep
        Task { @MainActor [weak self] in
            await sleep(Self.cancelledUsageWait)
            self?.reportSupersededTurnUsage(promptID, quota: nil)
        }
    }

    /// A prompt a steer superseded, or the user stopped, got its result: its usage is reported as a cancelled turn,
    /// with its own tokens and the cost sent before the next prompt started. A steered one is not a turn completion:
    /// `onTurnCompleted` never hears of it.
    private func reportSupersededTurnUsage(
        _ promptID: Int, quota: ACPPromptQuota?, result: ACPTurnCompletion.Result = .cancelled
    ) {
        guard let completion = supersededTurnUsage(promptID, quota: quota, result: result) else { return }
        reportUsageInOrder(promptID, completion)
    }

    private func supersededTurnUsage(
        _ promptID: Int, quota: ACPPromptQuota?, result: ACPTurnCompletion.Result
    ) -> ACPTurnCompletion? {
        guard let prompt = unreportedPrompts.removeValue(forKey: promptID) else { return nil }
        return ACPTurnCompletion(
            sessionId: sessionId, startedAt: prompt.startedAt, result: result, delegatedSource: nil, lastAgentText: nil,
            quota: quota,
            // Capped where the first later prompt was sent; one still preparing has not started its usage.
            cost: turnCost(
                streamStart: prompt.streamStart, end: sentStreamStarts.filter { $0.key > promptID }.map(\.value).min()),
            sentAt: prompt.sentAt, endedAt: Self.now(), model: prompt.model, recovery: prompt.recovery)
    }

    /// The active turn's cost: the newest cost-bearing `usage_update` sent on the stream after the prompt started
    /// and before its result, applied or still buffered alike. The last may not be off the stream yet, so it is read
    /// again once it is. Only reads; never flushes the coalescing buffer (see above).
    /// `end` caps the stream position, for a turn whose successor already started.
    private func turnCost(streamStart start: Int, end: Int? = nil) -> ACPTurnCost {
        let watermark = min(connection.client.yieldedUpdateCount, end ?? .max)
        let logged: @MainActor (ACPSessionRunner?) -> ACPUsageInfo.Cost? = { runner in
            runner?.costLog.last { $0.index > start && $0.index <= watermark }?.cost
        }
        let known = logged(self)
        guard dequeuedUpdateCount < watermark else { return ACPTurnCost(known: known) }
        return ACPTurnCost(known: known, later: .init(
            settled: { [weak self] in (self?.dequeuedUpdateCount ?? 0) >= watermark },
            live: { [weak self] in self.map { $0.updatesTask?.isCancelled == false && $0.isConnectionCurrent() } ?? false },
            sentBeforeResult: { [weak self] in logged(self) }))
    }

    /// Tail of the last agent message, or plan, this turn produced, or nil.
    /// Only rows at or after `activePromptTranscriptFloor` belong to the turn.
    private func currentTurnLastAgentText() -> String? {
        let floor = min(activePromptTranscriptFloor ?? 0, session.transcript.messages.count)
        return session.transcript.messages[floor...].reversed().lazy
            .compactMap { message -> String? in
                guard let text = ACPSessionTranscriptReader.agentText(message) else { return nil }
                let tail = ACPDelegatedOutcomeText.tail(text, limit: ACPTurnCompletion.lastAgentTextLimit)
                return tail.isEmpty ? nil : tail
            }
            .first
    }

    /// What the turn ended on, for its completion. An agent that ends its turn
    /// right after its last message leaves that message in the coalescing
    /// buffer, so quote the turn as it will read once the buffer is applied.
    private func turnFinalAgentText() -> String? {
        guard bufferedAgentText() != nil else { return currentTurnLastAgentText() }
        return turnRowsWithBufferedAgentText().reversed().lazy
            .compactMap { row -> String? in
                guard let text = row.text else { return nil }
                let tail = ACPDelegatedOutcomeText.tail(text, limit: ACPTurnCompletion.lastAgentTextLimit)
                return tail.isEmpty ? nil : tail
            }
            .first
    }

    /// One row of this turn's transcript. Text a chunk can continue only if `isAgent`;
    /// a row with no text and not `isAgent` closes the agent run before it.
    private struct TurnRow {
        var messageId: String?
        var text: String?
        var phase: ACPMessagePhase?
        var isAgent = false
        var isUser = false
        /// Output of a turn already complete, which a chunk continues only
        /// while the session lets streaming cross that boundary.
        var isCompletedOutput = false
    }

    /// This turn's rows with buffered agent chunks applied to a copy, finding
    /// each chunk's row as `ACPSession.apply` does. Read-only on purpose; see
    /// `bufferedAgentText`.
    ///
    /// Like `apply`, it drops what load replay will suppress and chunks that
    /// would cross a completed-output boundary. Whether crossing is allowed is
    /// read now, though the chunks land on the next coalescing tick: the same
    /// approximation as quoting before the buffer drains at all.
    private func turnRowsWithBufferedAgentText() -> [TurnRow] {
        let messages = session.transcript.messages
        let floor = min(activePromptTranscriptFloor ?? 0, messages.count)
        let boundary = session.transcript.completedOutputBoundaryMessageIds
        let crossing = session.allowsStreamingBoundaryCrossing
        var rows = messages[floor...].compactMap { message -> TurnRow? in
            if message.isInterruptedTurnContinuationNotice { return TurnRow() }
            switch message {
            case .agent(_, let id, let text):
                return TurnRow(messageId: id, text: text.value, phase: text.phase, isAgent: true,
                               isCompletedOutput: boundary.contains(message.stableId))
            case .user:
                return TurnRow(isUser: true)
            case .toolCall, .fileEdit, .visualAid:
                return TurnRow()
            default:
                return ACPSessionTranscriptReader.agentText(message).map { TurnRow(text: $0) }
            }
        }
        for pending in pendingIncomingUpdatesToApply() where !isSubagentUpdate(pending.params) {
            switch pending.params.update {
            case .userMessageChunk(let chunk) where chunk.directed != nil:
                continue
            case .userMessageChunk:
                rows.append(TurnRow(isUser: true))
            case .toolCall:
                rows.append(TurnRow())
            case .agentMessageChunk(let chunk):
                guard case .text(let part) = chunk.content else { continue }
                // A row of an earlier turn has this turn's prompt after it, so
                // nothing it receives is this turn's text.
                if let id = chunk.messageId, !rows.contains(where: { $0.isAgent && $0.messageId == id }),
                   messages[..<floor].contains(where: { if case .agent(_, id, _) = $0 { true } else { false } }) {
                    continue
                }
                let found = chunk.messageId.map { id in rows.lastIndex { $0.isAgent && $0.messageId == id } }
                    ?? rows.lastIndex { $0.isAgent || $0.text == nil }.flatMap { rows[$0].isAgent ? $0 : nil }
                if let found, !crossing,
                   rows[found].isCompletedOutput || (chunk.messageId != nil && rows[(found + 1)...].contains { $0.isUser }) {
                    continue
                }
                // Crossing is allowed here, and it opens the row once.
                let crossesBoundary = found.map { rows[$0].isCompletedOutput } ?? false
                if let found, crossesBoundary { rows[found].isCompletedOutput = false }
                if crossesBoundary, chunk.messageId == nil {
                    rows.append(TurnRow(messageId: nil, text: part, phase: chunk.phase, isAgent: true))
                } else if let found, chunk.messageId != nil || !Self.startsNewPhase(chunk.phase, after: rows[found].phase) {
                    let text = rows[found].text ?? ""
                    rows[found].text = text + ACPSession.streamingSeparator(between: text, and: part) + part
                    rows[found].phase = chunk.phase ?? rows[found].phase
                } else {
                    rows.append(TurnRow(messageId: chunk.messageId, text: part, phase: chunk.phase, isAgent: true))
                }
            default:
                continue
            }
        }
        return rows
    }

    private static func startsNewPhase(_ phase: ACPMessagePhase?, after previous: ACPMessagePhase?) -> Bool {
        if let phase, let previous { phase != previous } else { false }
    }

    /// The buffered updates `apply` will see: load replay suppresses the
    /// first ones while it lasts, counting every update as
    /// `applyIncomingUpdate` does.
    private func pendingIncomingUpdatesToApply() -> ArraySlice<PendingIncomingUpdate> {
        guard suppressingLoadReplay, let target = loadReplaySuppressionTarget else { return pendingIncomingUpdates[...] }
        let suppressed = max(0, min(pendingIncomingUpdates.count, target - observedUpdateCount))
        return pendingIncomingUpdates.dropFirst(suppressed)
    }

    /// Agent text still in the incoming-update coalescing buffer, not yet in
    /// the transcript. Read-only on purpose: draining the buffer at turn end
    /// collides with queued-successor dispatch (see `emitTurnCompleted`).
    private func bufferedAgentText() -> String? {
        let text = pendingIncomingUpdatesToApply().compactMap { pending -> String? in
            guard !isSubagentUpdate(pending.params),
                  case .agentMessageChunk(let chunk) = pending.params.update,
                  case .text(let value) = chunk.content
            else { return nil }
            return value
        }.joined()
        return text.isEmpty ? nil : text
    }

    private func waitForPromptUpdateDelivery(promptID: Int) async {
        // RPC responses and updates arrive on separate streams. Capture only
        // updates already yielded when the response arrived, without flushing
        // the coalescer or dispatching a queued successor during completion.
        let watermark = connection.client.yieldedUpdateCount
        while dequeuedUpdateCount < watermark {
            guard activePromptID == promptID, !stopped, !Task.isCancelled,
                  updatesTask?.isCancelled == false, isConnectionCurrent(), holdsLeaseForWrite()
            else { return }
            await Task.yield()
        }
    }

    /// Flushes buffered updates when `promptID` is still active (so the row
    /// lands after the turn's last text), upserts a readable record, persists
    /// it, and returns `acknowledgement` gated on that row write. The
    /// persistence pipeline is serial, so the returned ack can be handed to a
    /// later queue write. Passes `acknowledgement` through when no row is at stake.
    private func applyResponseFailure(
        _ failure: ACPSessionFailureSignal,
        promptID: Int,
        endedTurn: Bool,
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) -> ACPDurableConsumptionAcknowledgement? {
        if activePromptID == promptID {
            flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        }
        guard case .record(let record) = failure else { return acknowledgement }
        flushStreamingPersist()
        let dirty = session.applyFailureRecord(record, endedTurn: endedTurn, replaying: false)
        return persistIncidentRows(
            dirty.isEmpty && acknowledgement != nil ? unconfirmedIncidentRow(id: record.id) : dirty,
            acknowledging: acknowledgement)
    }

    /// Persists incident rows and returns `acknowledgement` gated on that
    /// write. The persistence pipeline is serial, so the result can be handed
    /// to a later queue write.
    private func persistIncidentRows(
        _ rows: Set<Int>,
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) -> ACPDurableConsumptionAcknowledgement? {
        guard !rows.isEmpty else { return acknowledgement }
        guard let acknowledgement else {
            persistIndices(rows)
            return nil
        }
        let rowWritten = OSAllocatedUnfairLock(initialState: false)
        persistIndices(rows, completion: { persisted in
            rowWritten.withLock { $0 = persisted }
        })
        return {
            if rowWritten.withLock({ $0 }) { acknowledgement() }
        }
    }

    /// An error record on `end_turn` ended the turn; any other record happened during it.
    private static func recordEndedTurn(_ outcome: ACPPromptOutcome, wasCancelled: Bool) -> Bool {
        guard !wasCancelled, case .record(let record) = outcome.failure else { return false }
        return record.severity == .error && outcome.stopReason.rawValue == .string("end_turn")
    }

    /// Whether this turn showed any model work, so what its prompt carried
    /// demonstrably reached the model. Only rows at or after
    /// `activePromptTranscriptFloor` belong to the turn. Text a steering row
    /// save still holds back counts too: the flush cannot land it yet.
    private func activeTurnShowedModelWork() -> Bool {
        guard let floor = activePromptTranscriptFloor else { return false }
        return bufferedAgentText() != nil
            || session.transcript.messages.dropFirst(floor).contains(where: \.isAgentSideProgress)
    }

    /// The usage limit a `session/prompt` response's failure record reports,
    /// read before the turn's bookkeeping ends so this turn's text is in reach.
    private func typedUsageLimit(_ failure: ACPSessionFailureSignal) -> ACPUsageLimit? {
        guard case .record(let record) = failure else { return nil }
        return ACPUsageLimitDetector.detect(
            failure: record,
            turnAgentText: [currentTurnLastAgentText(), bufferedAgentText()].compactMap { $0 }.joined(),
            claudeRateLimit: session.latestClaudeRateLimit,
            now: Date(),
            resettableUnlessClaude: session.agentId != ACPManagedAdapterDescriptor.claude.agentID
        )
    }

    /// A usage limit stopped the active prompt. The prompt itself reached the
    /// agent (it is in the agent's history), so a queued one is consumed like
    /// a success; resuming sends a short continue prompt instead.
    /// `acknowledging` waits for this consumption's own durable write.
    private func applyUsageLimit(
        _ detected: ACPUsageLimit,
        failedQueuedItemId: UUID?,
        deliveredForkContext: Bool = false,
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement? = nil
    ) {
        var previous = session.usageLimit
        var consumedWake: QueuedPrompt?
        if let failedQueuedItemId, session.queue.first?.id == failedQueuedItemId {
            let consumed = session.queue.first
            if consumed?.backgroundTaskWake != nil {
                consumedWake = consumed
            } else {
                _ = session.popQueueHead()
            }
            previous = previous ?? consumed?.usageLimit
            session.normalQueuedTurnIDs.remove(failedQueuedItemId)
            session.normalQueuedTurnUserMessageIDs.removeValue(forKey: failedQueuedItemId)
        }
        let limit = ACPUsageLimitResumePolicy.merge(previous: previous, detected: detected)
        session.usageLimit = limit
        persistUsageLimit()
        if autoResumeAfterUsageLimit(),
           let resumeAt = ACPUsageLimitResumePolicy.nextResumeAt(limit, now: Date()) {
            session.upsertUsageLimitResume(limit: limit, scheduledAt: resumeAt)
        } else {
            session.removeUsageLimitResume()
        }
        if let consumedWake {
            persistBackgroundWakeAndQueue(
                rows: markBackgroundWakesDelivered(for: consumedWake),
                consuming: consumedWake,
                deliveredForkContext: deliveredForkContext,
                acknowledging: acknowledgement)
        } else if deliveredForkContext {
            persistForkContextDeliveredAndQueue(acknowledging: acknowledgement)
        } else {
            persistQueue(acknowledging: acknowledgement)
        }
    }

    /// Re-upsert the session's persistence row to capture changes to
    /// title / model / mode / config options / autoRun that the runner mutated directly.
    /// `ACPSessionManager.persist` does the same thing plus a recent-list refresh;
    /// the runner skips that because it has no manager handle, and the next open
    /// via the manager picks up the new row.
    public func persistSessionRow(preserveTitle: Bool = true, completion: ((Bool) -> Void)? = nil) {
        guard holdsLeaseForWrite() else {
            completion?(false)
            return
        }
        let title = session.title
        let titleSource = session.titleSource
        let currentModel = session.currentModel
        let currentMode = session.currentMode
        let configOptionValues: [String: ACPConfigValue]? =
            session.hasReceivedConfigOptions && !session.isRestoringPersistedConfigOptions
                ? session.configOptionValuesForPersistence()
                : nil
        let autoRun = session.autoRunEnabled
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence({ persistence in
            try await persistence.updateSessionFromRuntime(
                id: sessionId,
                title: title,
                titleSource: titleSource,
                currentModel: currentModel,
                currentMode: currentMode,
                configOptionValues: configOptionValues,
                autoRun: autoRun,
                preserveTitle: preserveTitle,
                fence: fence
            )
        }, completion: { [weak self] row in
            let persistedRow = row.flatMap { $0 }
            if let persistedRow {
                self?.onPersistedConfigOptionValues?(persistedRow.configOptionValues)
            }
            completion?(persistedRow != nil)
        })
    }

    public func persistFallbackTitleIfStoredPlaceholder() {
        guard holdsLeaseForWrite() else { return }
        let now = Int64(Date().timeIntervalSince1970)
        let title = session.title
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence({ persistence in
            try await persistence.updateFallbackTitleIfPlaceholder(
                id: sessionId,
                title: title,
                updatedAt: now,
                fence: fence
            )
        }, completion: { [weak self] updated in
            guard let self else { return }
            if updated == true {
                if self.session.titleSource == .fallback, self.session.title == title {
                    self.onSessionTitleUpdated?(title)
                }
                return
            }
            guard let row = try? await self.persistence.loadSession(id: self.sessionId),
                  row.titleSource != .placeholder else { return }
            self.session.title = row.title
            self.session.titleSource = row.titleSource
        })
    }

    private func generateLocalTitle(for text: String) {
        guard !localTitleAttempted, session.titleSource == .fallback,
              let candidate = ACPLocalTitleGenerator.candidate(from: text)
        else { return }
        localTitleAttempted = true
        guard localTitlesEnabled() else { return }
        let revision = providerTitleRevision
        let fallback = session.title
        localTitleTask = Task { [weak self] in
            guard let self else { return }
            defer { self.localTitleTask = nil }
            guard let title = await self.localTitleGenerator(candidate),
                  let title = ACPLocalTitleGenerator.validTitle(title),
                  !Task.isCancelled, !self.stopped, self.holdsLeaseForWrite(),
                  self.localTitlesEnabled(), self.providerTitleRevision == revision,
                  self.session.titleSource == .fallback, self.session.title == fallback
            else { return }
            let now = Int64(Date().timeIntervalSince1970)
            let fence = self.leaseFenceProvider()
            let sessionId = self.sessionId
            self.enqueuePersistence({ persistence in
                try await persistence.updateLocalTitleIfFallback(
                    id: sessionId, title: title, updatedAt: now, fence: fence
                )
            }, completion: { [weak self] updated in
                guard let self, !self.stopped, self.holdsLeaseForWrite() else { return }
                if updated == true {
                    guard self.providerTitleRevision == revision,
                          self.session.titleSource == .fallback,
                          self.session.title == fallback else { return }
                    self.session.title = title
                    self.session.titleSource = .local
                    self.onSessionTitleUpdated?(title)
                } else if let row = try? await self.persistence.loadSession(id: self.sessionId),
                          row.titleSource == .manual || row.titleSource == .provider {
                    self.session.title = row.title
                    self.session.titleSource = row.titleSource
                    self.onSessionTitleUpdated?(row.title)
                }
            })
        }
    }

    public func applySessionInfoTitle(_ info: ACPSessionInfoUpdate) {
        guard holdsLeaseForWrite() else { return }
        switch info.title {
        case .absent:
            return
        case .null:
            providerTitleRevision += 1
            clearSessionInfoTitle()
        case .value(let rawTitle):
            guard let title = PromptProse.agentTitle(rawTitle) else { return }
            providerTitleRevision += 1
            applySessionInfoTitleValue(title)
        }
    }

    private func applySessionInfoTitleValue(_ rawTitle: String) {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard session.titleSource != .manual else { return }

        let now = Int64(Date().timeIntervalSince1970)
        session.title = trimmed
        session.titleSource = .provider
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence({ persistence in
            try await persistence.updateGeneratedTitleIfNotManual(
                id: sessionId,
                title: trimmed,
                updatedAt: now,
                fence: fence
            )
        }, completion: { [weak self] updated in
            guard let self else { return }
            if updated == true {
                self.onSessionTitleUpdated?(trimmed)
                return
            }
            guard let row = try? await self.persistence.loadSession(id: self.sessionId),
                  row.titleSource == .manual else { return }
            self.session.title = row.title
            self.session.titleSource = row.titleSource
        })
    }

    private func clearSessionInfoTitle() {
        guard session.titleSource != .manual else { return }

        let now = Int64(Date().timeIntervalSince1970)
        session.title = "New session"
        session.titleSource = .placeholder
        onSessionTitleUpdated?("New session")
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence({ persistence in
            try await persistence.clearGeneratedTitleIfNotManual(
                id: sessionId,
                updatedAt: now,
                fence: fence
            )
        }, completion: { [weak self] updated in
            guard updated != true, let self else { return }
            guard let row = try? await self.persistence.loadSession(id: self.sessionId),
                  row.titleSource == .manual else { return }
            self.session.title = row.title
            self.session.titleSource = row.titleSource
        })
    }

    /// Returns `absolutePath` relative to the runner's worktree, or
    /// `nil` if the path escapes it. Used by the file-edit card so the
    /// diff opener can hand the value straight to `git.diff(file:)`.
    public func relativeToWorktree(_ absolutePath: String) -> String? {
        let root = URL(fileURLWithPath: worktreePath).standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let target = URL(fileURLWithPath: absolutePath).standardizedFileURL.path
        guard target.hasPrefix(prefix) else { return nil }
        return String(target.dropFirst(prefix.count))
    }

    /// ACP `fs/read_text_file` accepts optional `line` (1-indexed
    /// start) and `limit` (max lines) parameters. Honouring them lets
    /// agents fetch bounded slices of large files instead of always
    /// receiving the whole content (and avoids dumping huge files into
    /// the agent's context window).
    public nonisolated static func sliceLines(_ full: String, line: Int?, limit: Int?) -> String {
        if line == nil, limit == nil { return full }
        let lines = full.split(separator: "\n", omittingEmptySubsequences: false)
        let startLine = max(1, line ?? 1)
        let startIdx = min(startLine - 1, lines.count)
        let endIdx: Int
        if let limit, limit > 0 {
            endIdx = min(startIdx + limit, lines.count)
        } else {
            endIdx = lines.count
        }
        return lines[startIdx ..< endIdx].joined(separator: "\n")
    }

    /// Sendable outcome of an off-main agent `fs/read_text_file`. Kept minimal
    /// (only value types) so it can cross back to the main actor without an
    /// `@unchecked Sendable` escape hatch.
    /// Whether a read result is too large to return, and what to tell the
    /// adapter if so.
    ///
    /// Judged on the bytes actually being returned. An earlier version asked
    /// instead whether a range had been requested, which a caller could
    /// satisfy without bounding anything: `sliceLines` runs to end of file
    /// unless `limit` is present *and positive*, so `line: 1` alone — or
    /// `limit: 0` — asks for the whole file while looking like a range.
    ///
    /// Shared by the local and remote read paths so the two cannot drift into
    /// different answers for the same request.
    public nonisolated static func readRefusal(name: String, bytes: Int) -> String? {
        guard bytes > maxWholeFileReadBytes else { return nil }
        return "\(name) is \(bytes) bytes, over the "
            + "\(maxWholeFileReadBytes)-byte limit for a single read. "
            + "Request a smaller range with the line and limit parameters."
    }

    /// Whether a request bounds its own result. Only a positive `limit` does;
    /// see `readRefusal`.
    public nonisolated static func requestIsBounded(limit: Int?) -> Bool {
        (limit ?? 0) > 0
    }

    /// Largest file returned in full by `fs/read_text_file`.
    ///
    /// Sized by what a consumer can use rather than by what the machine can
    /// hold: this is already far past any model's context window, so a
    /// response beyond it is waste in both directions. Ranged reads are not
    /// subject to it.
    public nonisolated static let maxWholeFileReadBytes = 64 * 1024 * 1024

    public enum FileReadOutcome: Sendable {
        case success(Data)
        case failure(message: String)
    }

    /// Reads a file from disk (or uses a caller-supplied live-buffer snapshot),
    /// slices it, and JSON-encodes the `fs/read_text_file` response body.
    ///
    /// `nonisolated async` so the disk read + string slicing + encoding run on
    /// the cooperative pool instead of the main actor — agents read files
    /// constantly and a large lockfile/asset would otherwise block the UI. The
    /// live-buffer lookup itself stays on the main actor at the call site; only
    /// its already-materialized `String` snapshot is passed in here.
    public nonisolated static func serveRead(
        target: URL,
        liveBuffer: String?,
        line: Int?,
        limit: Int?
    ) async -> FileReadOutcome {
        do {
            // Cheap first pass: a request that does not bound its own result
            // cannot return less than the source, so an oversized source can
            // be refused without reading it.
            if !Self.requestIsBounded(limit: limit) {
                let sourceBytes = liveBuffer.map { $0.utf8.count }
                    ?? (try? target.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                if let sourceBytes,
                   let refusal = Self.readRefusal(
                       name: target.lastPathComponent, bytes: sourceBytes
                   ) {
                    return .failure(message: refusal)
                }
            }
            let full: String
            if let liveBuffer {
                full = liveBuffer
            } else {
                let data = try Data(contentsOf: target)
                full = String(data: data, encoding: .utf8) ?? ""
            }
            let sliced = sliceLines(full, line: line, limit: limit)
            // Authoritative: whatever was asked for, this is what would be
            // returned, and a generous `limit` can still ask for everything.
            if let refusal = Self.readRefusal(
                name: target.lastPathComponent, bytes: sliced.utf8.count
            ) {
                return .failure(message: refusal)
            }
            let body = try JSONEncoder().encode(ACPFsReadResult(content: sliced))
            return .success(body)
        } catch {
            return .failure(message: error.localizedDescription)
        }
    }

    /// Called from every "user interrupted" code path (Esc, composer Stop
    /// button, toolbar Stop). Sends `session/cancel` over the wire, stops
    /// any pending permission continuation, marks in-flight tool calls as
    /// canceled, posts a system notice, and flips `streamingState` back
    /// to `.idle`. Persists all mutations so they survive a reload.
    /// Returns whether the cancel reached the agent: false when the runner
    /// lost its connection or writer lease before sending it.
    ///
    /// With no foreground prompt, only idle background work is stopped, and
    /// only when nothing waits on the user. A parked out-of-turn permission or
    /// question leaves the state non-idle, so Stop takes the root
    /// `session/cancel` path below: no prompt exists and the queue is blocked,
    /// so nothing later could cancel it. That path answers the pending request
    /// as cancelled, never reports a turn completion, and settles to idle.
    @discardableResult
    public func userCancel(confirmingLease: Bool = true) async -> Bool {
        guard isConnectionCurrent() else { return false }
        invalidateNativeSteering()
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        let backgroundIds = session.backgroundTaskStopSupported
            ? session.activeBackgroundTasks.filter(\.canStop).map(\.id) : []
        let childIds = session.orderedSubagents.filter { $0.isRunning && $0.capabilities.supportsCancel }
            .map(\.subagentSessionId)
        let cancellingBackground = activePromptID == nil && session.transcript.streamingState == .idle
            && !session.transcript.hasBlockingUserInput && (!backgroundIds.isEmpty || !childIds.isEmpty)
        if cancellingBackground {
            guard !backgroundCancellationInProgress else { return false }
            backgroundCancellationInProgress = true
        }
        defer {
            if cancellingBackground {
                backgroundCancellationInProgress = false
                flushQueueIfIdle()
            }
        }
        if cancellingBackground {
            var sent = false
            for id in backgroundIds {
                let reachedAgent = await stopBackgroundTask(id: id)
                sent = sent || reachedAgent
            }
            for id in childIds {
                let reachedAgent = await cancelSubagent(subagentSessionId: id)
                sent = sent || reachedAgent
            }
            return sent
        }
        turnPublicationGeneration += 1
        discardPendingSuccessfulTurn("userCancel")
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        session.clearRetryStatus()
        // Capture the prompt + queue head the user INTENDED to stop
        // BEFORE awaiting `connection.cancel`. Without this snapshot, a
        // natural completion of the in-flight prompt during the cancel
        // round-trip would let the success path drain a queue item, and
        // `activePromptID` after the await would point at the freshly-
        // flushed queued send — so Stop would cancel + pop a prompt the
        // user only queued, not the one they pressed Stop on.
        // Snapshot the intended target AND insert it into
        // `cancelledPromptIDs` BEFORE awaiting `connection.cancel`. The
        // cancel notification can make the in-flight `session/prompt`
        // RPC throw before we resume; if `cancelledPromptIDs` isn't
        // populated by then, the prompt task's catch path reads
        // `wasCancelled == false`, calls `setQueueHeadError`, and
        // flips the queue head back to `.pending` with a lastError.
        // The post-await block below then can't pop it (status no
        // longer `.sending`), leaving the cancelled prompt stuck at
        // the front of the queue. Pre-registering the cancellation
        // makes the catch path skip the error path entirely.
        let intended: (promptID: Int?, queueHeadID: UUID?) = await MainActor.run {
            let snapshot: (promptID: Int?, queueHeadID: UUID?) = (
                activePromptID,
                session.queue.first.flatMap { $0.status == .sending ? $0.id : nil }
            )
            if let promptID = snapshot.promptID {
                cancelledPromptIDs.insert(promptID)
                promptLifecycle.requestCancellation(promptID)
            }
            return snapshot
        }
        guard isConnectionCurrent() else { return false }
        if confirmingLease {
            // A former writer that lost the lease must not send a cancel RPC to
            // the agent for a session another instance now owns. The local
            // bookkeeping above (cancelledPromptIDs insert) is fine to keep —
            // it only affects this runner's own sendNow catch path and has no
            // cross-instance side effects.
            guard await hasConfirmedLeaseForSideEffect() else { return false }
        }
        guard isConnectionCurrent() else { return false }
        onUserCancel?()
        let remoteId = session.remoteSessionId ?? sessionId
        try? await connection.cancel(sessionId: remoteId)
        guard isConnectionCurrent() else { return true }
        await MainActor.run {
            guard self.isConnectionCurrent() else { return }
            flushStreamingPersist()
            if let promptID = intended.promptID {
                // Only clear activePromptID if it's still ours — a
                // natural completion + queued promotion during the
                // cancel await would have moved it on.
                if activePromptID == promptID {
                    activePromptID = nil
                    // `sendNow`'s own success/catch handlers only emit
                    // inside their `isActivePrompt` guard, which this branch
                    // has just made false for them — so if the RPC settles
                    // after this point, neither of their emit calls fires.
                    // This is the mutually-exclusive counterpart: whichever
                    // of {this block, sendNow's handler} observes
                    // `activePromptID == promptID` first performs the
                    // clear-and-emit; the other sees it already cleared and
                    // no-ops. `activePromptStartedAt` still belongs to this
                    // promptID by the same invariant `sendNow` relies on
                    // (nothing overwrites it without first changing
                    // `activePromptID` away from `promptID`).
                    emitTurnCompleted(.cancelled, promptID: promptID, usageAwaitsResult: true)
                }
            }
            policy.userCancelled()
            let changedIndices = session.cancelInFlightToolCalls()
            session.terminalHost.killAll()
            if holdsLeaseForWrite() {
                _ = persistIndices(Set(changedIndices))
            }
            // Pop the head ONLY if it's the same `.sending` item we
            // were aiming at. If a queued item promoted itself during
            // the await it's a fresh prompt the user hasn't stopped —
            // leave it alone.
            if let stoppedID = intended.queueHeadID,
               let current = session.queue.first,
               current.id == stoppedID,
                current.status == .sending {
                let wakeRows = markBackgroundWakesDelivered(for: current)
                if current.backgroundTaskWake != nil {
                    persistBackgroundWakeAndQueue(rows: wakeRows, consuming: current)
                } else {
                    session.queue.removeFirst()
                    persistQueue()
                }
            }
            appendAndPersistSystemNotice("Interrupted by user.")
            // Only force state to .idle if a successor prompt hasn't
            // already taken ownership. A natural completion of the
            // intended prompt during the cancel await can let
            // flushQueueIfIdle promote a queued head to .sending and
            // dispatch its sendNow; that successor now owns
            // streamingState. Forcing .idle here would make the UI
            // think the agent is free, hide the Stop pill, and let the
            // composer accept another direct send mid-flight.
            let successorOwnsState = activePromptID != nil
                && activePromptID != intended.promptID
            if !successorOwnsState {
                session.transcript.streamingState = .idle
            }
            flushQueueIfIdle()
        }
        return true
    }
}

extension ACPSessionRunner {
    /// Sends a goal control. Its agent answers with fresh output, so like a
    /// prompt it opens the streaming boundary a restored session keeps closed
    /// against late replay; otherwise repeating an earlier objective would
    /// read as replay. Updates already queued are applied first, as the prompt
    /// path does. Rejected controls produce no output, so once every control
    /// in flight has been rejected the boundary is restored, unless something
    /// else has set it in the meantime.
    package func controlGoal(capability: ACPGoalCapability, action: ACPGoalAction, objective: String?) async throws {
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        if activeGoalControls == 0 {
            let crossingBefore = session.allowsStreamingBoundaryCrossing
            session.allowsStreamingBoundaryCrossing = true
            goalControlBoundary = .init(crossingBefore: crossingBefore, generation: session.streamingBoundaryGeneration)
        }
        activeGoalControls += 1
        defer {
            activeGoalControls -= 1
            if activeGoalControls == 0, let boundary = goalControlBoundary {
                goalControlBoundary = nil
                if !boundary.anyAccepted, session.streamingBoundaryGeneration == boundary.generation {
                    session.allowsStreamingBoundaryCrossing = boundary.crossingBefore
                }
            }
        }
        try await connection.controlGoal(
            sessionId: session.remoteSessionId ?? session.id,
            capability: capability,
            action: action,
            objective: objective
        )
        goalControlBoundary?.anyAccepted = true
    }

    /// Cancels one native subagent. `session/cancel` addressed to the CHILD
    /// session id, so the parent turn keeps running — that is the whole
    /// point of the row's Cancel action.
    ///
    /// The child's terminal state comes back as a `subagent_state_update`;
    /// nothing is assumed locally, because an agent may finish the child
    /// normally in the window before the cancel lands.
    @discardableResult
    public func cancelSubagent(subagentSessionId: String) async -> Bool {
        guard isConnectionCurrent() else { return false }
        guard let run = session.subagentRun(subagentSessionId),
              run.capabilities.supportsCancel,
              run.isRunning
        else { return false }
        guard await hasConfirmedLeaseForSideEffect() else { return false }
        guard isConnectionCurrent() else { return false }
        do {
            try await connection.cancel(sessionId: subagentSessionId)
            return true
        } catch {
            return false
        }
    }

    /// Legacy callsite shim: defaults to `.auto` intent (immediate send
    /// when idle, queue when busy).
    public func send(text: String, attachments: [ACPMessage.Attachment]) {
        send(text: text, attachments: attachments, intent: .auto, onPromptFinished: nil)
    }

    /// Backwards-compatible shim for callers that supply a completion but
    /// don't care about intent (e.g. existing tests, pre-queue callers).
    public func send(
        text: String,
        attachments: [ACPMessage.Attachment],
        onPromptFinished: (@MainActor (_ succeeded: Bool) -> Void)?
    ) {
        send(text: text, attachments: attachments, intent: .auto, onPromptFinished: onPromptFinished)
    }

    public func send(
        text: String,
        attachments: [ACPMessage.Attachment],
        intent: ACPSubmitIntent,
        draft: ACPComposerDraft? = nil,
        onPromptFinished: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        let blocks = Self.blocks(text: text, attachments: attachments)
        send(blocks: blocks, intent: intent, draft: draft, onPromptFinished: onPromptFinished)
    }
    public func sendRegistered(
        text: String,
        attachments: [ACPMessage.Attachment],
        intent: ACPSubmitIntent,
        draft: ACPComposerDraft? = nil,
        delegatedSource: ACPDelegatedPromptSource? = nil,
        normalUserTurn: Bool = true,
        onQueuedPromptEnqueued: (@MainActor (UUID) -> Void)? = nil,
        onDispatchRegistered: @escaping @Sendable () -> Void,
        onPromptFinished: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        sendRegistered(
            blocks: Self.blocks(text: text, attachments: attachments),
            intent: intent,
            draft: draft,
            delegatedSource: delegatedSource,
            normalUserTurn: normalUserTurn,
            onQueuedPromptEnqueued: onQueuedPromptEnqueued,
            onDispatchRegistered: onDispatchRegistered,
            onPromptFinished: onPromptFinished
        )
    }

    /// Build the canonical `[ACPContentBlock]` array from a composer-shaped
    /// `(text, attachments)` pair: a leading text block followed by one block
    /// per attachment — a DEFERRED `.image` (data: nil, carrying the staged
    /// file uri) for image attachments, a `.resourceLink` for everything else.
    /// Image blocks stay deferred here so SQLite never holds base64; `hydrate`
    /// resolves them at send time. Shared with
    /// `ACPSessionManager.enqueueWhileRecovering` so prompts persisted before
    /// the runner exists look identical on the wire to ones the runner enqueues.
    public static func blocks(
        text: String,
        attachments: [ACPMessage.Attachment]
    ) -> [ACPContentBlock] {
        // Omit the leading text block for an image-only prompt so we don't send
        // an empty/whitespace `.text` ahead of the image(s). The composer leaves
        // a trailing space after an image chip, so the image-only text is " ",
        // not "" — trim before deciding.
        var blocks: [ACPContentBlock] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? []
            : [.text(text)]
        for a in attachments {
            if let mime = a.mimeType, mime.hasPrefix("image/") {
                // Deferred: the staged file is referenced by uri; the inline
                // base64 (or resource-link fallback) is resolved at send time
                // by `hydrate`, so SQLite never stores the base64 payload.
                blocks.append(.image(data: nil, uri: a.uri, mimeType: mime))
            } else {
                blocks.append(.resourceLink(uri: a.uri, name: a.name))
            }
        }
        return blocks
    }

    /// Maximum dimension for an inline base64 image, in pixels.
    public nonisolated static let inlineImageMaxDimension: CGFloat = 1568

    /// Resolve deferred attachment blocks just before sending. When the agent
    /// supports inline images, read the staged image file, downscale, and
    /// base64-encode it; otherwise fall back to a file link only for local agents.
    /// When the agent supports embedded context,
    /// readable text resource links inside the worktree become ACP `resource`
    /// blocks. Persisted queue state stays lightweight either way.
    ///
    /// A mention of this worktree's staged PDF becomes a blob, or throws an
    /// `ACPPromptRefusal` naming the file: a link would be dead over SSH, and
    /// silently losing the document is what attaching it was meant to avoid.
    ///
    /// `nonisolated async` so the synchronous file reads + downscale/base64
    /// encoding (up to 10 × 20 MB) run off the main actor; awaiting it from the
    /// main-actor send path hops to the cooperative pool instead of freezing
    /// the composer/transcript while a prompt is prepared.
    public nonisolated static func hydrate(
        _ blocks: [ACPContentBlock],
        promptCapabilities: ACPInitializeResult.ACPPromptCapabilities,
        worktreePath: String,
        agentInfo: ACPImplementationInfo?,
        attachmentsDirectory: URL,
        allowsLocalImageLinks: Bool = true
    ) async throws(ACPPromptRefusal) -> [ACPContentBlock] {
        let embeddedPDFs = try ACPAttachmentStaging.embeddedPDFBlocks(
            in: blocks, agentInfo: agentInfo,
            promptCapabilities: promptCapabilities, attachmentsDirectory: attachmentsDirectory)
        return try blocks.enumerated().map { (index, block) throws(ACPPromptRefusal) in
            if let pdf = embeddedPDFs[index] { return pdf }
            if case .image(let data, let uri, _) = block, data == nil, let uri {
                let imageURL = URL(string: uri)
                if promptCapabilities.image,
                   let fileURL = imageURL,
                   let encoded = ACPImageEncoding.inlineBase64(fileURL: fileURL, maxDimension: inlineImageMaxDimension) {
                    return .image(data: encoded.data, uri: nil, mimeType: encoded.mimeType)
                }
                guard allowsLocalImageLinks || imageURL?.isFileURL == false else { throw .imageCannotReachRemoteAgent }
                return .resourceLink(uri: uri, name: imageURL?.lastPathComponent ?? "image")
            }
            if case .resourceLink(let uri, let name) = block,
               promptCapabilities.embeddedContext,
               let embedded = Self.embeddedTextResource(uri: uri, name: name, worktreePath: worktreePath) {
                return embedded
            }
            return block
        }
    }

    nonisolated private static func embeddedTextResource(
        uri: String,
        name: String?,
        worktreePath: String
    ) -> ACPContentBlock? {
        guard let fileURL = URL(string: uri), fileURL.isFileURL else {
            return nil
        }
        let rootURL = URL(fileURLWithPath: worktreePath).resolvingSymlinksInPath()
        let resolvedURL = fileURL.resolvingSymlinksInPath()
        guard Self.isWithinWorktree(resolvedURL, rootURL: rootURL) else {
            return nil
        }
        guard let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return nil
        }
        if let byteCount = values.fileSize, byteCount > 1_000_000 {
            return nil
        }
        guard let text = try? String(contentsOf: resolvedURL, encoding: .utf8) else {
            return nil
        }
        return .resource(uri: uri, mimeType: Self.textMimeType(for: resolvedURL, fallbackName: name), text: text)
    }

    nonisolated private static func isWithinWorktree(_ url: URL, rootURL: URL) -> Bool {
        let rootPath = rootURL.path
        let path = url.path
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    nonisolated private static func textMimeType(for url: URL, fallbackName: String?) -> String {
        let ext = (url.pathExtension.isEmpty ? URL(fileURLWithPath: fallbackName ?? "").pathExtension : url.pathExtension)
            .lowercased()
        switch ext {
        case "md", "markdown": return "text/markdown"
        case "json": return "application/json"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "js", "mjs", "cjs": return "text/javascript"
        case "xml": return "application/xml"
        case "yaml", "yml": return "application/yaml"
        default: return "text/plain"
        }
    }

    /// What would refuse `blocks` at send and can be known without reading a
    /// file's bytes. Run it before anything a refusal could not undo.
    private func preflightRefusal(of blocks: [ACPContentBlock]) -> ACPPromptRefusal? {
        ACPAttachmentStaging.preflightRefusal(
            of: blocks, agentInfo: session.agentInfo, promptCapabilities: session.promptCapabilities,
            attachmentsDirectory: session.attachmentsDirectory)
    }

    /// Replaces attached-session links with their context, resolved now so
    /// a queued prompt carries the session as it is when it is sent, and
    /// named-agent links with their delegation note.
    private func expandingSessionReferences(_ blocks: [ACPContentBlock]) async -> [ACPContentBlock] {
        let blocks = ACPAgentReference.replacingReferences(in: blocks)
        let ids = ACPSessionReference.sessionIds(in: blocks)
        guard !ids.isEmpty else { return blocks }
        var contexts: [String: String] = [:]
        for id in ids where id != sessionId {
            contexts[id] = await sessionReferenceContext?(id)
        }
        return ACPSessionReference.replacingReferences(in: blocks, contexts: contexts, selfSessionId: sessionId)
    }

    /// Primary entry. Resolves the routing then dispatches to one of:
    ///   - sendNow  → records the user prompt, awaits prompt RPC
    ///   - enqueue  → appends to queue + persists
    ///   - steer    → cancels in-flight + preserves queue + sends
    ///   - noOp     → empty composer, ignore
    /// `draft` is the structured composer state for lossless edit-restore.
    /// The `enqueue` route persists it onto the queued item for that purpose;
    /// every route also forwards it to `sendNow`, which reads its image
    /// segments' offsets to annotate the recorded attachments' `textOffset`
    /// (see `ACPSessionRunner.attachments(of:draft:)`).
    private func sendRegistered(
        blocks: [ACPContentBlock],
        intent: ACPSubmitIntent,
        draft: ACPComposerDraft? = nil,
        delegatedSource: ACPDelegatedPromptSource? = nil,
        normalUserTurn: Bool = true,
        onQueuedPromptEnqueued: (@MainActor (UUID) -> Void)? = nil,
        onDispatchRegistered: (@Sendable () -> Void)? = nil,
        onPromptFinished: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        if case .schedule(let date) = intent {
            guard !blocks.isEmpty else {
                onDispatchRegistered?()
                Task { @MainActor in onPromptFinished?(false) }
                return
            }
            let queuedId = session.enqueueScheduled(blocks: blocks, scheduledAt: date, draft: draft, delegatedSource: delegatedSource)
            if normalUserTurn { session.normalQueuedTurnIDs.insert(queuedId) }
            onDispatchRegistered?()
            persistQueue(completion: { [weak self] persisted in
                if persisted {
                    self?.flushQueueIfIdle()
                } else {
                    if self?.session.removeFromQueue(id: queuedId) == true {
                        self?.persistQueue()
                    }
                }
                onPromptFinished?(persisted)
            })
            return
        }
        // A native fork barrier, or a delegated child whose requested model
        // is not acknowledged yet, holds every submit in the queue.
        if nativeForkBarrierActive || session.holdsPromptsForDelegatedSelection {
            guard !blocks.isEmpty else {
                onDispatchRegistered?()
                Task { @MainActor in onPromptFinished?(false) }
                return
            }
            let queuedPromptId = UUID()
            session.enqueue(id: queuedPromptId, blocks: blocks, draft: draft, delegatedSource: delegatedSource)
            if normalUserTurn { session.normalQueuedTurnIDs.insert(queuedPromptId) }
            persistQueue()
            if let onDispatchRegistered {
                if let onQueuedPromptEnqueued {
                    onQueuedPromptEnqueued(queuedPromptId)
                } else {
                    onDispatchRegistered()
                }
            }
            Task { @MainActor in onPromptFinished?(true) }
            return
        }
        let route = ACPSubmitRoute.resolve(
            intent: intent,
            state: session.transcript.streamingState,
            queueEmpty: session.queue.isEmpty,
            blocksEmpty: blocks.isEmpty,
            hasPendingInput: session.transcript.hasBlockingUserInput,
            inFlightSteer: steerInProgress,
            hasActivePrompt: activePromptID != nil || detachedSteeringTurn
        )
        switch route {
        case .noOp:
            // Composer guards empty submits before invoking onSubmit, but
            // tell the caller the submit was rejected so its draft state
            // stays consistent.
            onDispatchRegistered?()
            Task { @MainActor in onPromptFinished?(false) }
        case .sendNow:
            sendNow(
                blocks: blocks,
                queuedItemId: nil,
                delegatedSource: delegatedSource,
                normalUserTurn: normalUserTurn,
                draft: draft,
                onDispatchRegistered: onDispatchRegistered,
                onPromptFinished: onPromptFinished
            )
        case .enqueue:
            let scheduledWasHead = session.queue.first?.scheduledAt != nil
            let queuedPromptId = UUID()
            session.enqueue(id: queuedPromptId, blocks: blocks, draft: draft, delegatedSource: delegatedSource)
            if normalUserTurn { session.normalQueuedTurnIDs.insert(queuedPromptId) }
            persistQueue()
            if let onDispatchRegistered {
                if let onQueuedPromptEnqueued {
                    onQueuedPromptEnqueued(queuedPromptId)
                } else {
                    onDispatchRegistered()
                }
            }
            if scheduledWasHead { flushQueueIfIdle() }
            // The user's prompt was accepted into the queue — from the
            // composer's perspective this is a successful submission so
            // the persisted draft can be cleared. The actual RPC fires
            // later when the flusher drains the head.
            Task { @MainActor in onPromptFinished?(true) }
        case .steer:
            steer(
                blocks: blocks,
                delegatedSource: delegatedSource,
                normalUserTurn: normalUserTurn,
                draft: draft,
                onDispatchRegistered: onDispatchRegistered,
                onPromptFinished: onPromptFinished
            )
        }
    }
    public func send(
        blocks: [ACPContentBlock],
        intent: ACPSubmitIntent,
        draft: ACPComposerDraft? = nil,
        onPromptFinished: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        sendRegistered(
            blocks: blocks,
            intent: intent,
            draft: draft,
            onDispatchRegistered: nil,
            onPromptFinished: onPromptFinished
        )
    }

    public func queueSnapshotForPersistence(
        consuming consumed: QueuedPrompt? = nil, waitForPendingConfirmations: Bool = false
    ) -> @MainActor @Sendable () async -> [QueuedPrompt] {
        let items = session.queue.filter { item in
            guard let consumed else { return true }
            return item.id != consumed.id || item.brokerOperationAttempt != consumed.brokerOperationAttempt
        }
        let confirmations = backgroundWakeConfirmations
        let confirmationTail = confirmations.isEmpty ? nil : persistenceTail
        return {
            // Manager writes have a separate persistence pipeline. Wait for
            // the confirmation callback before either writer reads its result.
            await confirmationTail?.value
            if waitForPendingConfirmations {
                let pendingTail = self.backgroundWakeConfirmations.isEmpty ? nil : self.persistenceTail
                await pendingTail?.value
            }
            // Preserve its removal or failed-save recovery, without changing
            // unrelated items or a newer retry captured under the same ID.
            // A manager snapshot can precede the confirmation itself.
            return items.compactMap { item in
                guard confirmations[item.id] == item.brokerOperationAttempt
                    || (waitForPendingConfirmations && item.backgroundTaskWake != nil) else { return item }
                return self.session.queue.first { $0.id == item.id && $0.brokerOperationAttempt == item.brokerOperationAttempt }
            }
        }
    }

    /// Persist the current queue snapshot. Called after every mutation:
    /// enqueue, edit, remove, reorder, head-status flip. Fire-and-forget
    /// snapshots swallow write failures, matching transcript persistence.
    /// Callers that gate an external side effect pass a completion and must
    /// honor its result before proceeding.
    public func persistQueue(
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement? = nil,
        retainOnFailure: Bool = false,
        completion: (@MainActor (_ persisted: Bool) -> Void)? = nil
    ) {
        guard holdsLeaseForWrite() else {
            Task { @MainActor in completion?(false) }
            return
        }
        let queueSnapshot = queueSnapshotForPersistence()
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        queueSaveGeneration += 1
        let generation = queueSaveGeneration
        let counted = acknowledgement != nil || completion != nil || retainOnFailure
        if counted { session.pendingQueuePersistenceCount += 1 }
        enqueuePersistence({ persistence in
            let items = await queueSnapshot()
            return try await persistence.upsertQueue(sessionId: sessionId, items: items, fence: fence)
        }, completion: { persisted in
            let didPersist = persisted == true
            if counted { self.session.pendingQueuePersistenceCount -= 1 }
            if didPersist {
                // A newer committed snapshot durably supersedes failed saves.
                // Release their protected cursors before permitting dispatch.
                let deferred = self.deferredQueueAcknowledgements.filter { $0.generation <= generation }
                self.deferredQueueAcknowledgements.removeAll { $0.generation <= generation }
                self.session.pendingQueuePersistenceCount -= deferred.count
                deferred.forEach { $0.acknowledgement?() }
                acknowledgement?()
                if !deferred.isEmpty, self.session.lastError == "Could not save follow-up delivery confirmation." {
                    self.session.lastError = nil
                }
                if counted || !deferred.isEmpty {
                    if !self.sendPendingQueueForceSendsAfterPersistence(), acknowledgement != nil || !deferred.isEmpty {
                        self.flushQueueIfIdle()
                    }
                }
            } else if retainOnFailure, self.isConnectionCurrent(), !self.stopped {
                self.deferredQueueAcknowledgements.append((generation, acknowledgement))
                self.session.pendingQueuePersistenceCount += 1
            }
            completion?(didPersist)
        })
    }

    /// Persist that the one-time MCP context preamble has been delivered:
    /// clears the pending text and flips `mcpPreambleSent`. Called from
    /// `sendNow` right after the wire prompt that carried the preamble
    /// succeeds — mirrors `persistQueue()`'s fire-and-forget pattern since
    /// losing this write just means the preamble is (harmlessly) resent.
    /// When `holdsLeaseForWrite()` is false this returns early and leaves
    /// the row `pending`: a later hydrate on the writing instance will see
    /// the still-pending row and re-inject the preamble, which is a benign
    /// duplicate delivery — the agent just sees the context text twice.
    private func persistMCPPreambleSent() {
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence { persistence in
            _ = try await persistence.setMCPPreamble(
                sessionId: sessionId, pendingText: nil, sent: true, fence: fence)
        }
    }

    /// Mirror `session.usageLimit` onto the session row. The resume item is
    /// not enough: a limit with auto-resume off or cancelled has none, and
    /// the reopened session must still hold the pre-limit queue.
    private func persistUsageLimit() {
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        let limit = session.usageLimit
        enqueuePersistence { persistence in
            _ = try await persistence.setUsageLimit(sessionId: sessionId, limit: limit, fence: fence)
        }
    }

    /// Mirror `session.directTurnInFlight` onto the session row, on the same
    /// pipeline as `persistQueue` so a continuation queued for the turn is
    /// saved before its marker is cleared.
    public func setDirectTurnInFlight(_ inFlight: Bool) {
        guard session.directTurnInFlight != inFlight else { return }
        session.directTurnInFlight = inFlight
        persistDirectTurnInFlight()
    }

    public func persistDirectTurnInFlight() {
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        let inFlight = session.directTurnInFlight
        enqueuePersistence { persistence in
            _ = try await persistence.setDirectTurnInFlight(sessionId: sessionId, inFlight: inFlight, fence: fence)
        }
    }

    private func persistForkContextDelivered(
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement? = nil
    ) {
        guard holdsLeaseForWrite() else { return }
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        if let acknowledgement {
            enqueuePersistence({ persistence in
                try await persistence.clearForkContextDeliveryPending(
                    targetSessionID: sessionId,
                    fence: fence
                )
            }, completion: { persisted in
                if persisted == true {
                    acknowledgement()
                }
            })
        } else {
            enqueuePersistence { persistence in
                _ = try await persistence.clearForkContextDeliveryPending(
                    targetSessionID: sessionId,
                    fence: fence
                )
            }
        }
    }

    private func persistForkContextDeliveredAndQueue(
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement?
    ) {
        guard holdsLeaseForWrite() else { return }
        let queueSnapshot = queueSnapshotForPersistence()
        let fence = leaseFenceProvider()
        let sessionId = sessionId
        enqueuePersistence({ persistence in
            let items = await queueSnapshot()
            guard try await persistence.clearForkContextDeliveryPending(
                targetSessionID: sessionId,
                fence: fence
            ) else { return false }
            return try await persistence.upsertQueue(
                sessionId: sessionId,
                items: items,
                fence: fence
            )
        }, completion: { persisted in
            if persisted == true {
                acknowledgement?()
            }
        })
    }

    /// Drain the queue head if the runner is still live, setup is not
    /// blocked on auth, no prompt owns the transport, transcript state is
    /// `.idle`, the head is `.pending`, and the head has no `lastError`.
    /// Marks the head `.sending`, persists, and dispatches `sendNow` with the
    /// head's id so success can pop the right item and failure can flag the
    /// right item without disturbing the rest of the queue.
    ///
    /// Chained drain is implicit: sendNow's completion sets state to
    /// `.idle` and calls back here.
    public func flushQueueIfIdle() {
        guard isConnectionCurrent() else { return }
        guard !stopped else { return }
        guard holdsLeaseForWrite() else { return }
        // A queued or scheduled prompt must not start a turn in a worktree
        // being deleted; retry once the claim is released or this runner stops.
        guard admitsNewTurns() else {
            if !session.queue.isEmpty { scheduleQueueWake(at: Date().addingTimeInterval(2)) }
            return
        }
        // The agent runs an outdated built-in MCP server: once no turn is
        // running, restart it instead of draining the queue into it.
        if let restart = restartAgentWhenIdle,
           !steerInProgress,
           !detachedSteeringTurn,
           session.agentState == .ready,
           activePromptID == nil,
           session.transcript.streamingState == .idle,
           !session.transcript.hasBlockingUserInput {
            // A turn that settled at its result can leave children or an
            // autonomous cycle running; a restart would kill them. The queue
            // waits for the restart too: a drained turn would reach the
            // outdated agent and could start more children.
            if session.activity.backgroundWorking {
                restartAwaitsBackgroundWork = true
                return
            }
            restartAgentWhenIdle = nil
            restart()
            return
        }
        guard !backgroundCancellationInProgress,
              !nativeForkBarrierActive,
              !session.holdsPromptsForDelegatedSelection,
              !steerInProgress,
              !detachedSteeringTurn,
              session.agentState == .ready,
              session.pendingQueuePersistenceCount == 0,
              activePromptID == nil,
              session.transcript.streamingState == .idle,
              !session.transcript.hasBlockingUserInput,
              let head = session.queue.first,
              head.status == .pending,
              head.lastError == nil,
              !head.deliveryUncertain,
              // Sending a pre-limit item into the limit would consume it.
              // It drains once a successful turn clears `usageLimit`.
              !head.isHeld(by: session.usageLimit)
        else { return }
        if case .needsAuth = session.setupState { return }
        guard head.isReady() else {
            scheduleQueueWake(at: head.scheduledAt!)
            return
        }
        scheduledQueueWakeTask?.cancel()
        scheduledQueueWakeTask = nil
        guard let brokerOperationKey = session.markQueueHeadSending() else {
            return
        }
        sendQueuedHead(head, brokerOperationKey: brokerOperationKey)
    }

    /// Shared durable dispatch boundary for ordinary queue drains and owned
    /// continuations whose steering request did not consume the content.
    private func sendQueuedHead(
        _ head: QueuedPrompt,
        brokerOperationKey: String,
        onPromptFinished: (@MainActor (Bool) -> Void)? = nil,
        onDispatchSettled: (@MainActor @Sendable () -> Void)? = nil
    ) {
        persistQueue(completion: { [weak self] persisted in
            guard let self else {
                onPromptFinished?(false)
                onDispatchSettled?()
                return
            }
            guard persisted else {
                guard self.isConnectionCurrent(),
                      !self.stopped,
                      self.session.queue.first?.id == head.id,
                      self.session.queue.first?.status == .sending
                else {
                    onPromptFinished?(false)
                    onDispatchSettled?()
                    return
                }
                self.session.setQueueHeadError(
                    "Could not save queued message; it was not sent.",
                    clearDispatchProvenance: true
                )
                self.persistQueue()
                self.onPromptWorkChanged?()
                onPromptFinished?(false)
                onDispatchSettled?()
                return
            }
            guard self.isConnectionCurrent(),
                  !self.stopped,
                  self.session.queue.first?.id == head.id,
                  self.session.queue.first?.status == .sending
            else {
                onPromptFinished?(false)
                onDispatchSettled?()
                return
            }
            var onDispatchRegistered = self.queuedPromptDispatchRegistration(for: head.id)
            if let onDispatchSettled {
                let registration = onDispatchRegistered
                onDispatchRegistered = {
                    registration?()
                    Task { @MainActor in onDispatchSettled() }
                }
            }
            self.sendNow(
                blocks: head.blocks,
                queuedItemId: head.id,
                delegatedSource: head.delegatedSource,
                brokerOperationKey: brokerOperationKey,
                normalUserTurn: self.session.normalQueuedTurnIDs.contains(head.id),
                // The raw optional, not `restorableDraft`: that heuristically
                // fabricates a draft from `blocks` when none was captured, and
                // `blocks` has already flattened every image to the end of the
                // text — annotating from it would invent a wrong end-of-message
                // offset instead of leaving `textOffset` nil as documented on
                // `ACPMessage.Attachment.textOffset`.
                draft: head.draft,
                onDispatchRegistered: onDispatchRegistered,
                beforeRequestHandoff: self.queuedPromptRequestHandoff(for: head.id),
                onRequestHandoffDidOccur: self.queuedPromptHandoffDidOccur(for: head.id),
                onPromptFinished: onPromptFinished
            )
        })
    }

    private func queuedPromptDispatchRegistration(for itemId: UUID) -> (@Sendable () -> Void)? {
        onQueuedPromptDispatchRegistration?(itemId)
    }

    private func queuedPromptRequestHandoff(
        for itemId: UUID
    ) -> (@Sendable (ACPBrokerGeneration?) async throws -> Void)? {
        guard connection.client is ACPRequestHandoffPreparing else { return nil }
        return { [weak self] brokerGeneration in
            guard let brokerGeneration else { return }
            guard let self else { throw CancellationError() }
            try await self.persistQueueDispatchProvenance(
                itemId: itemId,
                brokerGeneration: brokerGeneration
            )
        }
    }

    private func queuedPromptHandoffDidOccur(for itemId: UUID) -> (@Sendable () throws -> Void)? {
        guard connection.client is ACPRequestHandoffPreparing else { return nil }
        return { [queueDispatchHandoffTracker] in
            guard queueDispatchHandoffTracker.markHandedOff(itemId) else {
                throw CancellationError()
            }
        }
    }

    /// Invalidates every provenance write that has not crossed the transport
    /// handoff boundary. The broker callback checks the same tracker
    /// synchronously before sending, so a racing teardown either preserves an
    /// actually-handed-off marker or prevents the superseded request.
    public func takeUnhandedQueueDispatchesForTeardown() -> Set<UUID> {
        queueDispatchHandoffTracker.takeUnhandedItemIDs()
    }

    private func persistQueueDispatchProvenance(
        itemId: UUID,
        brokerGeneration: ACPBrokerGeneration
    ) async throws {
        guard !stopped, isConnectionCurrent(),
              session.queue.contains(where: { $0.id == itemId && $0.status == .sending }),
              session.markQueueHeadDispatched(id: itemId, brokerGeneration: brokerGeneration)
        else { throw CancellationError() }
        queueDispatchHandoffTracker.markProvenancePending(itemId)

        let persisted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            persistQueue(completion: { didPersist in
                continuation.resume(returning: didPersist)
            })
        }
        guard persisted else {
            guard !stopped, isConnectionCurrent() else { throw CancellationError() }
            clearQueueDispatchProvenance(itemId: itemId, brokerGeneration: brokerGeneration)
            throw QueueDispatchProvenancePersistenceError()
        }
#if DEBUG
        await queueDispatchProvenancePersistedForTesting?(itemId)
#endif
        guard !stopped, isConnectionCurrent(),
              session.queue.contains(where: {
                  $0.id == itemId && $0.status == .sending && $0.dispatchedBrokerGeneration == brokerGeneration
              })
        else {
            throw CancellationError()
        }
    }

    private func clearQueueDispatchProvenance(
        itemId: UUID,
        brokerGeneration: ACPBrokerGeneration
    ) {
        guard let index = session.queue.firstIndex(where: {
            $0.id == itemId && $0.status == .sending && $0.dispatchedBrokerGeneration == brokerGeneration
        }) else { return }
        session.queue[index].dispatchedBrokerGeneration = nil
    }

    private func scheduleQueueWake(at date: Date) {
        scheduledQueueWakeTask?.cancel()
        let delay = max(0, date.timeIntervalSinceNow)
        scheduledQueueWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.scheduledQueueWakeTask = nil
            self?.flushQueueIfIdle()
        }
    }

    public func beginNativeForkBarrier() async -> Bool {
        guard canBeginNativeForkBarrier,
              await hasConfirmedLeaseForSideEffect(),
              canBeginNativeForkBarrier
        else { return false }
        nativeForkBarrierActive = true
        return true
    }

    public func confirmNativeForkBarrier() async -> Bool {
        guard nativeForkBarrierActive else { return false }
        return await hasConfirmedLeaseForSideEffect()
    }

    public func endNativeForkBarrier() {
        guard nativeForkBarrierActive else { return }
        nativeForkBarrierActive = false
        flushQueueIfIdle()
    }

    /// Cuts the conversation back to before the user message `id`, in the
    /// agent and here: the message and every row after it go, so an edited
    /// prompt can take its place. Files the removed turns changed stay as
    /// they are.
    ///
    /// A running turn is stopped first. The queue must be empty and no input
    /// pending. Until the agent has answered, nothing is removed.
    public func rewind(beforeUserMessage id: UUID) async -> ACPSessionRewindResult {
        guard let cursor = session.cursor(beforeUserMessage: id), cursor.canRewind,
              let remoteSessionId = session.remoteSessionId, !remoteSessionId.isEmpty
        else { return .unavailable }
        if activePromptID != nil || session.transcript.streamingState != .idle {
            // The agent refuses to cut under a running turn, so stop it and
            // wait for its prompt to settle.
            let running = latestPromptTask
            guard await userCancel() else { return .notIdle }
            await running?.value
        }
        // Holds the queue and confirms the lease, like a native fork: nothing
        // may start a turn between the agent's cut and ours.
        guard await beginNativeForkBarrier() else { return .notIdle }
        defer { endNativeForkBarrier() }
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        await flushPersistence()
        let outcome: ACPSessionRewindOutcome
        do {
            outcome = try await connection.rewindSession(sessionId: remoteSessionId, cursorId: cursor.cursorId)
        } catch {
            return .failed(error.localizedDescription)
        }
        guard case .rewound = outcome else {
            if case .refused(let reason) = outcome { return .refused(reason) }
            return .unavailable
        }
        guard !stopped, isConnectionCurrent(), holdsLeaseForWrite() else {
            // The agent cut, and this runner can no longer write. The next
            // writer's load replays the cut history.
            return .failed("The session changed hands during the rewind.")
        }
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        guard let firstRemoved = session.truncateTranscript(fromUserMessage: id) else { return .rewound }
        persistedMessageCount = min(persistedMessageCount, firstRemoved)
        lastPersistedPayloads = lastPersistedPayloads.filter { $0.key < firstRemoved }
        pendingStreamingPersistIndices = pendingStreamingPersistIndices.filter { $0 < firstRemoved }
        pendingStreamingPersistRevisions = pendingStreamingPersistRevisions.filter { $0.key < firstRemoved }
        pendingStreamingPersistSnapshots = pendingStreamingPersistSnapshots.filter { $0.key < firstRemoved }
        let sessionId = session.id
        let fence = leaseFenceProvider()
        enqueuePersistence { persistence in
            try await persistence.truncateMessages(sessionId: sessionId, fromSeq: Int64(firstRemoved), fence: fence)
        }
        await flushPersistence()
        onPersist?()
        return .rewound
    }

    private var canBeginNativeForkBarrier: Bool {
        !nativeForkBarrierActive
            && !steerInProgress
            && session.agentState == .ready
            && activePromptID == nil
            && session.transcript.streamingState == .idle
            && !session.transcript.hasBlockingUserInput
            && session.queue.isEmpty
    }

    /// Send a queued item next, steering the active turn where supported.
    /// Preserve every other pending item, including during fallback interruption.
    public func forceSendQueuedItem(id: UUID) {
        guard holdsLeaseForWrite() else { return }
        guard let idx = session.queue.firstIndex(where: { $0.id == id }),
              session.queue[idx].status == .pending
        else { return }
        guard session.agentState == .ready else { return }
        // Below, the item leaves the queue and a running turn may be cancelled.
        if let refusal = preflightRefusal(of: session.queue[idx].blocks) {
            if session.queue[idx].deliveryUncertain {
                // Its `lastError` is what delivery reconciliation matches on.
                session.lastError = "prompt failed: \(refusal.localizedDescription)"
            } else {
                session.queue[idx].lastError = refusal.errorDescription
                persistQueue()
            }
            return
        }
        if session.queue[idx].deliveryUncertain {
            guard session.retryQueueItem(id: id) else { return }
            persistQueue()
        }
        guard session.pendingQueuePersistenceCount == 0 else {
            if !pendingQueueForceSendsAfterPersistence.contains(id) {
                pendingQueueForceSendsAfterPersistence.append(id)
            }
            return
        }

        if steerInProgress {
            pendingForceSendQueuedItemID = id
            return
        }

        if nativeForkBarrierActive || session.holdsPromptsForDelegatedSelection {
            guard session.forceQueueItem(id: id) else { return }
            persistQueue()
            return
        }

        if session.transcript.streamingState == .idle,
           activePromptID == nil,
           !steerInProgress {
            guard session.forceQueueItem(id: id) else { return }
            persistQueue()
            flushQueueIfIdle()
            return
        }

        let item = session.queue.remove(at: idx)
        let normalUserTurn = session.normalQueuedTurnIDs.remove(item.id) != nil
        let recordedUserMessageID = session.normalQueuedTurnUserMessageIDs.removeValue(forKey: item.id)
        // A restart continuation is sent as the queue head, never steered in,
        // so `sendNow` records its notice rather than a user row.
        let sendsAsQueueHead = item.backgroundTaskWake != nil || item.interruptedTurnContinuation
        if session.canSteerRunningTurn, !item.interruptedTurnContinuation {
            steerRunningTurn(
                blocks: item.blocks, delegatedSource: item.delegatedSource,
                recordUserPrompt: !item.transcriptRecorded, normalUserTurn: normalUserTurn,
                recordedUserMessageID: recordedUserMessageID, draft: item.draft,
                onDispatchRegistered: queuedPromptDispatchRegistration(for: item.id),
                onPromptFinished: nil, recoveryQueueItem: (item, idx))
            return
        }
        if sendsAsQueueHead {
            session.queue.insert(item, at: min(idx, session.queue.count))
        }
        persistQueue()
        steer(
            blocks: item.blocks,
            delegatedSource: item.delegatedSource,
            recordUserPrompt: !item.transcriptRecorded,
            normalUserTurn: normalUserTurn,
            recordedUserMessageID: recordedUserMessageID,
            // See the matching comment in `flushQueueIfIdle`: the raw
            // optional, not the heuristic `restorableDraft`.
            draft: item.draft,
            recoveryQueueItemID: sendsAsQueueHead ? item.id : nil,
            onDispatchRegistered: queuedPromptDispatchRegistration(for: item.id)
        )
    }

    @discardableResult
    private func sendPendingQueueForceSendsAfterPersistence() -> Bool {
        guard session.pendingQueuePersistenceCount == 0,
              !pendingQueueForceSendsAfterPersistence.isEmpty
        else { return false }
        let itemIds = pendingQueueForceSendsAfterPersistence
        pendingQueueForceSendsAfterPersistence.removeAll()
        var forced = false
        for itemId in itemIds.reversed() {
            if session.queue.first(where: { $0.id == itemId })?.deliveryUncertain == true {
                _ = session.retryQueueItem(id: itemId)
            }
            forced = session.forceQueueItem(id: itemId) || forced
        }
        guard forced else { return false }
        persistQueue()
        flushQueueIfIdle()
        return true
    }

    /// Inject into the running turn where supported, otherwise interrupt and
    /// send a fresh turn. The fallback removes an ordinary cancelled queue
    /// head; a background wake stays until cancellation is durably confirmed.
    /// Every other pending item keeps its position.
    public func steer(
        blocks: [ACPContentBlock],
        delegatedSource: ACPDelegatedPromptSource? = nil,
        recordUserPrompt: Bool = true,
        normalUserTurn: Bool = true,
        recordedUserMessageID: UUID? = nil,
        draft: ACPComposerDraft? = nil,
        recoveryQueueItemID: UUID? = nil,
        onDispatchRegistered: (@Sendable () -> Void)? = nil,
        onPromptFinished: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        if session.canSteerRunningTurn, recoveryQueueItemID == nil {
            steerRunningTurn(
                blocks: blocks, delegatedSource: delegatedSource,
                recordUserPrompt: recordUserPrompt, normalUserTurn: normalUserTurn,
                recordedUserMessageID: recordedUserMessageID, draft: draft,
                onDispatchRegistered: onDispatchRegistered, onPromptFinished: onPromptFinished)
            return
        }
        // This path cancels the running turn, so refuse while it can still finish.
        if let refusal = preflightRefusal(of: blocks) {
            session.lastError = "prompt failed: \(refusal.localizedDescription)"
            onDispatchRegistered?()
            // On a later tick: the composer records its submit after this returns.
            Task { @MainActor in onPromptFinished?(false) }
            return
        }
        turnPublicationGeneration += 1
        discardPendingSuccessfulTurn("steer")
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        let interruptedBackgroundWake = session.queue.first.map {
            $0.status == .sending && $0.backgroundTaskWake != nil
        } ?? false
        session.queue.removeAll { $0.status == .sending && $0.backgroundTaskWake == nil }
        persistQueue()
        let interruptedPromptTask = activePromptID == nil ? nil : latestPromptTask
        // Invalidate the in-flight prompt NOW (before awaiting userCancel)
        // so its completion can't race the redirect during the cancel
        // round-trip. Without this, a slow `session/cancel` leaves the
        // old `activePromptID` valid; the cancelled RPC's completion
        // would then flip state to .idle, opening a window where the
        // composer could accept another submit before the redirect's
        // `sendNow` installs a new one.
        if let promptID = activePromptID {
            cancelledPromptIDs.insert(promptID)
            activePromptID = nil
        }
        // Suppress queue flushing until the redirect is installed: while
        // userCancel awaits the cancel notification, userCancel's own
        // trailing flushQueueIfIdle would otherwise be free to dispatch a
        // pending head ahead of the steer's replacement prompt.
        steerInProgress = true

        Task { [weak self, onDispatchRegistered, onPromptFinished] in
            guard let self else {
                await MainActor.run {
                    onDispatchRegistered?()
                    onPromptFinished?(false)
                }
                return
            }
            await self.userCancel()
            guard !self.stopped, self.isConnectionCurrent() else {
                await MainActor.run {
                    self.steerInProgress = false
                    self.pendingForceSendQueuedItemID = nil
                    onDispatchRegistered?()
                    onPromptFinished?(false)
                }
                return
            }
            // The redirect still owns prompt work while the cancelled RPC
            // settles. Keep cleanup observers informed before waiting on it.
            self.onPromptWorkChanged?()
            await interruptedPromptTask?.value
            if interruptedBackgroundWake {
                await self.flushPersistence()
            }
            await MainActor.run {
                // Detach and restart both invalidate this runner, but a
                // replacement may already have put the shared session back
                // in `.ready`. Check runner identity as well as visible
                // state before sending through the old connection.
                guard !self.stopped,
                      self.isConnectionCurrent(),
                      self.session.agentState == .ready
                else {
                    self.steerInProgress = false
                    self.pendingForceSendQueuedItemID = nil
                    onDispatchRegistered?()
                    onPromptFinished?(false)
                    return
                }
                if let recoveryQueueItemID {
                    guard let index = self.session.queue.firstIndex(where: { $0.id == recoveryQueueItemID }) else {
                        self.steerInProgress = false
                        onDispatchRegistered?()
                        onPromptFinished?(false)
                        return
                    }
                    var head = self.session.queue.remove(at: index)
                    head.status = .pending
                    head.lastError = nil
                    head.deliveryUncertain = false
                    self.session.queue.insert(head, at: 0)
                    guard let brokerOperationKey = self.session.markQueueHeadSending() else {
                        self.steerInProgress = false
                        onDispatchRegistered?()
                        onPromptFinished?(false)
                        return
                    }
                    self.sendQueuedHead(head, brokerOperationKey: brokerOperationKey,
                                        onPromptFinished: onPromptFinished,
                                        onDispatchSettled: { [weak self] in
                                            onDispatchRegistered?()
                                            guard let self else { return }
                                            self.steerInProgress = false
                                            if let id = self.pendingForceSendQueuedItemID {
                                                self.pendingForceSendQueuedItemID = nil
                                                self.forceSendQueuedItem(id: id)
                                            }
                                            self.flushQueueIfIdle()
                                        })
                    return
                }
                self.sendNow(
                    blocks: blocks,
                    queuedItemId: nil,
                    delegatedSource: delegatedSource,
                    recordUserPrompt: recordUserPrompt,
                    normalUserTurn: normalUserTurn,
                    recordedUserMessageID: recordedUserMessageID,
                    draft: draft,
                    onDispatchRegistered: onDispatchRegistered,
                    onPromptFinished: onPromptFinished
                )
                self.steerInProgress = false
                if let queuedID = self.pendingForceSendQueuedItemID {
                    self.pendingForceSendQueuedItemID = nil
                    self.forceSendQueuedItem(id: queuedID)
                }
            }
        }
    }

    /// The extension acknowledges delivery; the original prompt still owns
    /// completion. Preserve its tool state and every item in the queue.
    private func steerRunningTurn(
        blocks: [ACPContentBlock],
        delegatedSource: ACPDelegatedPromptSource?,
        recordUserPrompt: Bool,
        normalUserTurn: Bool,
        recordedUserMessageID: UUID?,
        draft: ACPComposerDraft?,
        onDispatchRegistered: (@Sendable () -> Void)?,
        onPromptFinished: (@MainActor (Bool) -> Void)?,
        recoveryQueueItem: (item: QueuedPrompt, index: Int)? = nil
    ) {
        clearRetryablePrompt()
        let dispatchHandoff = onDispatchRegistered.map(ACPRequestHandoff.init)
        // A force-steered item may keep provenance from an earlier failed
        // send; that dispatch does not describe this steered delivery.
        let durableQueueItem = recoveryQueueItem.map { recovery in
            var item = recovery.item
            item.dispatchedBrokerGeneration = nil
            return (item: item, index: recovery.index)
        } ?? (
            item: QueuedPrompt(blocks: blocks, draft: draft, delegatedSource: delegatedSource,
                               transcriptRecorded: !recordUserPrompt),
            index: session.queue.count)
        var pendingDelivery = durableQueueItem.item
        pendingDelivery.status = .sending
        pendingDelivery.lastError = "Follow-up delivery is awaiting confirmation. Retry if it cannot be confirmed."
        pendingDelivery.markDeliveryUncertain()
        session.queue.insert(pendingDelivery, at: min(durableQueueItem.index, session.queue.count))
        if normalUserTurn { session.normalQueuedTurnIDs.insert(pendingDelivery.id) }
        let initialRecoveryPersistence = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await withCheckedContinuation { continuation in
                self.persistQueue(completion: { continuation.resume(returning: $0) })
            }
        }
        nativeSteeringGeneration += 1
        nativeSteeringQueueItemID = durableQueueItem.item.id
        let generation = nativeSteeringGeneration
        let originalPromptTask = activePromptID == nil ? nil : latestPromptTask
        let hadOwnedPrompt = activePromptID != nil
        nativeSteeringInProgress = true
        steerInProgress = true
        steeringSawIdle = lastSteeringThreadStatus == "idle" || (!hadOwnedPrompt && !detachedSteeringTurn)
        steeringSawActive = detachedSteeringTurn && lastSteeringThreadStatus == "active"
        steeringSawActiveAfterIdle = false
        turnPublicationGeneration += 1
        discardPendingSuccessfulTurn("steerRunningTurn")
        onPromptWorkChanged?()

        Task { [weak self] in
            var recoveryPersisted = await initialRecoveryPersistence.value
            guard let self else { dispatchHandoff?.fire()
            onPromptFinished?(recoveryPersisted)
            return }
            var recordedMessageID = recordedUserMessageID
            var recordedMessagePersisted = durableQueueItem.item.transcriptRecorded
            var ownedContinuationStarted = false
            var steeringAcknowledgement: ACPDurableConsumptionAcknowledgement?
            var refusal: ACPPromptRefusal?
            let finishPrompt: @MainActor (Bool) -> Void = { [weak self] succeeded in
                if let self, !self.stopped, self.isConnectionCurrent() {
                    if succeeded {
                        if let wake = self.session.queue.first(where: {
                            $0.id == durableQueueItem.item.id && $0.backgroundTaskWake != nil
                        }) {
                            self.session.normalQueuedTurnIDs.remove(wake.id)
                            self.session.normalQueuedTurnUserMessageIDs.removeValue(forKey: wake.id)
                            self.persistBackgroundWakeAndQueue(
                                rows: self.markBackgroundWakesDelivered(for: wake), consuming: wake,
                                acknowledging: steeringAcknowledgement)
                            onPromptFinished?(true)
                            return
                        }
                        self.session.queue.removeAll { $0.id == durableQueueItem.item.id }
                        self.session.normalQueuedTurnIDs.remove(durableQueueItem.item.id)
                        self.session.normalQueuedTurnUserMessageIDs.removeValue(forKey: durableQueueItem.item.id)
                    } else if !ownedContinuationStarted {
                        var item = durableQueueItem.item
                        item.transcriptRecorded = recordedMessagePersisted
                        item.status = .pending
                        if let refusal {
                            // It never left Alas, so there is no delivery to doubt.
                            item.lastError = refusal.errorDescription
                        } else {
                            item.lastError = "Follow-up delivery was not confirmed. Retry to send it again."
                            item.markDeliveryUncertain()
                        }
                        if let index = self.session.queue.firstIndex(where: { $0.id == item.id }) {
                            self.session.queue[index] = item
                        } else {
                            self.session.queue.insert(item, at: min(durableQueueItem.index, self.session.queue.count))
                        }
                        if normalUserTurn {
                            self.session.normalQueuedTurnIDs.insert(item.id)
                            self.session.normalQueuedTurnUserMessageIDs[item.id] = recordedMessagePersisted ? recordedMessageID : nil
                        }
                    }
                    // Submission is accepted if its content is retained for
                    // retry; restoring the draft as well would duplicate it.
                    let accepted = succeeded || self.session.queue.contains { $0.id == durableQueueItem.item.id }
                    self.persistQueue(acknowledging: steeringAcknowledgement, retainOnFailure: true, completion: { persisted in
                        if !persisted, self.isConnectionCurrent(), !self.stopped {
                            self.session.lastError = "Could not save follow-up delivery confirmation."
                        }
                        if succeeded, persisted { self.flushQueueIfIdle() }
                        onPromptFinished?(accepted)
                    })
                } else {
                    // A replacement owns the persisted recovery item. Keep
                    // its submitted draft cleared without touching its state.
                    onPromptFinished?(succeeded || recoveryPersisted)
                }
            }
            do {
                guard await self.hasConfirmedLeaseForSideEffect(),
                      !self.stopped, self.isConnectionCurrent(),
                      self.nativeSteeringGeneration == generation
                else { throw CancellationError() }
                let symbolExpansion = await ACPSymbolReference.expansion(
                    of: blocks, worktreeRoot: URL(fileURLWithPath: self.worktreePath),
                    embeddedContext: self.session.promptCapabilities.embeddedContext)
                var wireBlocks = ACPSymbolReference.replacingReferences(
                    in: try await self.expandingSessionReferences(Self.hydrate(
                        blocks, promptCapabilities: self.session.promptCapabilities,
                        worktreePath: self.worktreePath, agentInfo: self.session.agentInfo,
                        attachmentsDirectory: self.session.attachmentsDirectory,
                        allowsLocalImageLinks: self.remoteHost == nil)),
                    with: symbolExpansion)
                // Before the row. Context is measured again once it is fetched:
                // that stays after the row, which must be saved before a slow
                // plugin can suspend this delivery.
                try ACPPromptSizeGuard.check(wireBlocks)
                guard await self.hasConfirmedLeaseForSideEffect(),
                      !self.stopped, self.isConnectionCurrent(),
                      self.nativeSteeringGeneration == generation
                else { throw CancellationError() }
                self.flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
                if recordUserPrompt {
                    self.flushStreamingPersist()
                    let before = self.session.transcript.messages.count
                    let titleBefore = self.session.title
                    let titleSourceBefore = self.session.titleSource
                    let completedBoundaryBefore = self.session.transcript.completedOutputBoundaryMessageIds
                    if !self.session.followsTranscriptTail {
                        self.session.followsTranscriptTail = true
                        self.onResumeTranscriptTail?()
                    }
                    let promptText = Self.textPreview(of: blocks)
                    let userMessageID = self.session.recordUserPrompt(
                        text: promptText,
                        attachments: ACPSymbolReference.attachingSnapshots(
                            to: Self.attachments(of: blocks, draft: draft), from: symbolExpansion),
                        pastedSpans: draft?.pastedTextSpans(matching: promptText) ?? [],
                        delegatedSource: delegatedSource)
                    recordedMessageID = userMessageID
                    let recordedTitle = self.session.title
                    let userIndex = self.session.transcript.messages.count - 1
                    let (boundaryDirty, rollBackBoundary) = self.beginOutputBoundary(beforeUserMessageAt: userIndex)
                    // Defer incoming mutations until commit/rollback so they
                    // cannot persist a provisional row or boundary separately.
                    self.steeringRowPersistencePending = true
                    guard await self.persistSteeringUserRow(from: before, userMessageID: userMessageID,
                                                           boundaryDirty: boundaryDirty, queueItemID: durableQueueItem.item.id) else {
                        // Invalidation cancels delivery, not rollback of this
                        // exact provisional row. A replacement connection owns
                        // its own rows and remains fenced out here.
                        if self.isConnectionCurrent(),
                           let index = self.session.transcript.messages.firstIndex(where: {
                               if case .user(let id, _, _, _, _, _) = $0 { return id == recordedMessageID }
                               return false
                           }) {
                            rollBackBoundary()
                            self.session.transcript.messages.remove(at: index)
                            // Replay output materialized before this user row
                            // belongs to the preceding turn, even if steering
                            // persistence failed. Save it independently.
                            self.persistFromIndex(before)
                            self.session.transcript.lastContentTouchIndex = nil
                            self.session.transcript.completedOutputBoundaryMessageIds = completedBoundaryBefore
                            if self.session.title == recordedTitle, self.session.titleSource == .fallback {
                                self.session.title = titleBefore
                                self.session.titleSource = titleSourceBefore
                            }
                        }
                        self.endSteeringRowPersistence()
                        recordedMessageID = nil
                        throw ACPClientError.jsonrpc(.init(code: -32000, message: "Could not save the follow-up; it was not sent.", data: nil))
                    }
                    recordedMessagePersisted = true
                    recoveryPersisted = true
                    self.endSteeringRowPersistence()
                    guard !self.stopped, self.isConnectionCurrent(), self.nativeSteeringGeneration == generation
                    else { throw CancellationError() }
                    if self.session.title != titleBefore { self.persistFallbackTitleIfStoredPlaceholder() }
                    if delegatedSource == nil {
                        self.onUserPromptRecorded?(promptText)
                    }
                } else {
                    if let recordedMessageID,
                       let index = self.session.replaceSymbolSnapshots(inUserMessage: recordedMessageID, from: symbolExpansion) {
                        self.persistIndices([index])
                    }
                    let (dirty, rollBackBoundary) = self.beginOutputBoundary(followingUserCount: 0)
                    self.steeringRowPersistencePending = true
                    let persisted = await withCheckedContinuation { continuation in
                        if !self.persistIndices(dirty, completion: { continuation.resume(returning: $0) }) {
                            continuation.resume(returning: false)
                        }
                    }
                    if !persisted, self.isConnectionCurrent() {
                        rollBackBoundary()
                    }
                    self.endSteeringRowPersistence()
                    guard persisted else {
                        throw ACPClientError.jsonrpc(.init(code: -32000, message: "Could not save the follow-up boundary; it was not sent.", data: nil))
                    }
                }
                guard await self.hasConfirmedLeaseForSideEffect(),
                      !self.stopped, self.isConnectionCurrent(),
                      self.nativeSteeringGeneration == generation
                else { throw CancellationError() }
                if recordUserPrompt, let messageID = recordedMessageID,
                   let checkpointID = await self.onCheckpointCapture?(
                       Self.textPreview(of: blocks), !Self.attachments(of: blocks).isEmpty) {
                    guard !self.stopped, self.isConnectionCurrent(),
                          self.nativeSteeringGeneration == generation
                    else { throw CancellationError() }
                    if self.session.attachCheckpoint(checkpointID, toUserMessage: messageID),
                       let index = self.session.transcript.messages.firstIndex(where: {
                           if case .user(let id, _, _, _, _, _) = $0 { return id == messageID }
                           return false
                       }) {
                        self.persistIndices([index])
                    }
                }
                guard await self.hasConfirmedLeaseForSideEffect(),
                      !self.stopped, self.isConnectionCurrent(),
                      self.nativeSteeringGeneration == generation
                else { throw CancellationError() }
                // Match normal prompts' per-dispatch context, while keeping
                // private context out of the recorded user message.
                let context = await self.pluginContext?(self.sessionId) ?? []
                wireBlocks.insert(contentsOf: context.map { .text($0) }, at: 0)
                if self.session.readOnlyRestricted, !self.session.unattendedReview {
                    wireBlocks.insert(.text(ACPSideQuestion.guidance), at: context.count)
                }
                try ACPPromptSizeGuard.check(wireBlocks)
                guard await self.hasConfirmedLeaseForSideEffect(),
                      !self.stopped, self.isConnectionCurrent(),
                      self.nativeSteeringGeneration == generation
                else { throw CancellationError() }
                guard let queueIndex = self.session.queue.firstIndex(where: { $0.id == durableQueueItem.item.id })
                else { throw CancellationError() }
                self.session.queue[queueIndex].transcriptRecorded = pendingDelivery.transcriptRecorded || recordedMessageID != nil
                if normalUserTurn { self.session.normalQueuedTurnUserMessageIDs[durableQueueItem.item.id] = recordedMessageID }
                let persisted = await withCheckedContinuation { continuation in
                    self.persistQueue(completion: { continuation.resume(returning: $0) })
                }
                guard persisted else {
                    throw ACPClientError.jsonrpc(.init(code: -32000, message: "Could not save the follow-up; it was not sent.", data: nil))
                }
                recoveryPersisted = true
                guard await self.hasConfirmedLeaseForSideEffect(),
                      !self.stopped, self.isConnectionCurrent(),
                      self.nativeSteeringGeneration == generation
                else { throw CancellationError() }
                self.session.expectSymbolExpansionEchoes(symbolExpansion.sentBlocks)
                let result = try await self.connection.steer(
                    sessionId: self.session.remoteSessionId ?? self.sessionId, blocks: wireBlocks,
                    brokerOperationKey: durableQueueItem.item.steeringBrokerOperationKey)
                steeringAcknowledgement = result.acknowledgement
                guard await self.hasConfirmedLeaseForSideEffect(),
                      !self.stopped, self.isConnectionCurrent(),
                      self.nativeSteeringGeneration == generation
                else { throw CancellationError() }
                self.flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
                switch try result.outcome.get() {
                case .injected:
                    dispatchHandoff?.fire()
                    self.session.lastError = nil
                    finishPrompt(true)
                    self.finishNativeSteering(generation: generation)
                case .startedNewTurn:
                    dispatchHandoff?.fire()
                    guard self.session.supportsCodexSteeringCompletion || self.lastSteeringThreadStatus != nil else {
                        let message = "The agent started a follow-up without a supported completion signal. Stop or restart before continuing."
                        self.session.supportsSteering = false
                        self.session.agentState = .failed(message)
                        self.session.transcript.streamingState = .awaitingInput
                        throw ACPClientError.jsonrpc(.init(code: -32000, message: message, data: nil))
                    }
                    // Codex's legacy idle fallback starts a detached prompt.
                    // Hold the queue until its thread status reports completion,
                    // including status received before this acknowledgement.
                    self.detachedSteeringTurn = true
                    self.steeringSawActive = self.steeringSawActiveAfterIdle
                    self.steeringSawIdle = true
                    self.session.allowsStreamingBoundaryCrossing = true
                    self.session.transcript.streamingState = .streaming
                    self.session.lastError = nil
                    finishPrompt(true)
                    self.finishNativeSteering(generation: generation)
                case .promptRequired:
                    // No content was consumed. Install an owned continuation
                    // before releasing the queue, without recording another row.
                    await originalPromptTask?.value
                    guard await self.hasConfirmedLeaseForSideEffect(),
                          !self.stopped, self.isConnectionCurrent(),
                          self.nativeSteeringGeneration == generation
                    else { throw CancellationError() }
                    self.detachedSteeringTurn = false
                    // An owned continuation uses the queue's normal failure
                    // handling, which retains its head before releasing output.
                    ownedContinuationStarted = true
                    self.session.queue.removeAll { $0.id == durableQueueItem.item.id }
                    var continuationItem = durableQueueItem.item
                    continuationItem.status = .pending
                    continuationItem.transcriptRecorded = continuationItem.transcriptRecorded || recordedMessageID != nil
                    continuationItem.lastError = nil
                    continuationItem.deliveryUncertain = false
                    self.session.queue.insert(continuationItem, at: 0)
                    if normalUserTurn {
                        self.session.normalQueuedTurnIDs.insert(continuationItem.id)
                        self.session.normalQueuedTurnUserMessageIDs[continuationItem.id] = recordedMessageID
                    }
                    guard let brokerOperationKey = self.session.markQueueHeadSending() else {
                        throw CancellationError()
                    }
                    self.sendQueuedHead(
                        continuationItem, brokerOperationKey: brokerOperationKey,
                        onPromptFinished: finishPrompt,
                        onDispatchSettled: { [weak self] in
                            dispatchHandoff?.fire()
                            self?.finishNativeSteering(generation: generation)
                        })
                case .failed:
                    throw ACPClientError.jsonrpc(.init(
                        code: -32000, message: "The agent could not inject the follow-up.", data: nil))
                }
            } catch {
                refusal = error as? ACPPromptRefusal
                if !self.stopped, self.isConnectionCurrent(), self.nativeSteeringGeneration == generation {
                    if case ACPClientError.jsonrpc(let rpcError) = error, rpcError.code == -32601 {
                        // Method-not-found proves the content was not consumed.
                        self.session.supportsSteering = false
                        self.nativeSteeringInProgress = false
                        self.steerInProgress = false
                        // Preserve recovery through fallback cancellation,
                        // which discards the interrupted sending queue head.
                        if let index = self.session.queue.firstIndex(where: { $0.id == durableQueueItem.item.id }) {
                            self.session.queue[index].status = .pending
                            self.persistQueue()
                        }
                        ownedContinuationStarted = true
                        self.steer(
                            blocks: blocks, delegatedSource: delegatedSource,
                            recordUserPrompt: recordedMessageID == nil && recordUserPrompt,
                            normalUserTurn: normalUserTurn, recordedUserMessageID: recordedMessageID,
                            draft: draft, recoveryQueueItemID: durableQueueItem.item.id,
                            onDispatchRegistered: { dispatchHandoff?.fire() }, onPromptFinished: finishPrompt)
                        return
                    }
                    dispatchHandoff?.fire()
                    if !(error is CancellationError) {
                        self.session.lastError = "Follow-up failed: \(error.localizedDescription)"
                    }
                    // Restore a forced queue item before releasing the barrier;
                    // it must not be dropped or automatically sent again.
                    finishPrompt(false)
                    self.finishNativeSteering(generation: generation)
                    return
                }
                // An ambiguous failure may have consumed the content. Restore
                // the caller's draft without blindly sending it again.
                dispatchHandoff?.fire()
                finishPrompt(false)
            }
        }
    }

    /// Split the live output run at a user row the agent reads mid-turn, so
    /// its later chunks land below that row. Returns the rows to persist and
    /// an undo for when they cannot be.
    private func beginOutputBoundary(
        beforeUserMessageAt userIndex: Int? = nil,
        followingUserCount: Int = 1
    ) -> (dirty: Set<Int>, rollBack: () -> Void) {
        let crossingBefore = session.allowsStreamingBoundaryCrossing
        var metadata: [(text: StreamingText, metadata: AnyCodable?)] = []
        session.allowsStreamingBoundaryCrossing = true
        let dirty = session.beginSteeringOutputBoundary(
            beforeUserMessageAt: userIndex, followingUserCount: followingUserCount
        ) { text in
            metadata.append((text, text.metadata))
        }
        return (dirty, { [session] in
            metadata.forEach { $0.text.restoreMetadata($0.metadata) }
            session.allowsStreamingBoundaryCrossing = crossingBefore
        })
    }

    private func persistSteeringUserRow(from index: Int, userMessageID: UUID, boundaryDirty: Set<Int>, queueItemID: UUID) async -> Bool {
        guard holdsLeaseForWrite(),
              let userIndex = session.transcript.messages.firstIndex(where: {
                  if case .user(let id, _, _, _, _, _) = $0 { return id == userMessageID }
                  return false
              }), userIndex >= index,
              let queueIndex = session.queue.firstIndex(where: { $0.id == queueItemID })
        else { return false }
        // Recording the prompt may first materialize held replay candidates.
        // Persist them and the identified user row in the same transaction.
        let rows: [ACPStoredMessage]
        do {
            rows = try boundaryDirty.union(index...userIndex).sorted().map { index in
                let message = session.transcript.messages[index]
                return ACPStoredMessage(id: messageRowID(index), sessionId: self.sessionId, kind: message.kind,
                                        seq: Int64(index), payload: try ACPMessageCodec.encode(message),
                                        createdAt: createdAt(forMessageAt: index))
            }
        } catch { return false }
        session.queue[queueIndex].transcriptRecorded = true
        let queueSnapshot = queueSnapshotForPersistence()
        let sessionId = sessionId
        let fence = leaseFenceProvider()
        session.pendingQueuePersistenceCount += 1
        return await withCheckedContinuation { continuation in
            enqueuePersistence({ persistence in
                let items = await queueSnapshot()
                return try await persistence.persistMessagesAndQueue(rows, sessionId: sessionId, items: items, fence: fence)
            }, completion: { persisted in
                self.session.pendingQueuePersistenceCount -= 1
                if persisted == true { self.commitPersistedMessageRows(rows) }
                continuation.resume(returning: persisted == true)
            })
        }
    }

    private func invalidateNativeSteering() {
        if !stopped, isConnectionCurrent(), holdsLeaseForWrite(),
           let id = nativeSteeringQueueItemID,
           let index = session.queue.firstIndex(where: { $0.id == id }),
           session.queue[index].status == .sending, session.queue[index].deliveryUncertain {
            // The invalidated task no longer owns recovery. Keep it actionable
            // even when an earlier queued prompt occupies the head.
            session.queue[index].status = .pending
            session.queue[index].lastError = "Follow-up delivery was interrupted. Retry if it cannot be confirmed."
            persistQueue()
        }
        nativeSteeringQueueItemID = nil
        nativeSteeringGeneration += 1
        if nativeSteeringInProgress { steerInProgress = false }
        nativeSteeringInProgress = false
        detachedSteeringTurn = false
    }

    private func finishNativeSteering(generation: Int) {
        guard nativeSteeringGeneration == generation else { return }
        nativeSteeringQueueItemID = nil
        nativeSteeringInProgress = false
        finishDetachedSteeringIfReady()
        steerInProgress = false
        applyPendingCompletedOutputBoundaryIfReady(flushQueueWhenReady: false)
        if let id = pendingForceSendQueuedItemID {
            pendingForceSendQueuedItemID = nil
            forceSendQueuedItem(id: id)
        }
        flushQueueIfIdle()
        onPromptWorkChanged?()
    }

    private func observeSteeringThreadStatus(_ info: ACPSessionInfoUpdate) {
        guard let root = info.metadata?.value as? [String: AnyCodable],
              let codex = root["codex"]?.value as? [String: AnyCodable],
              let status = codex["threadStatus"]?.value as? [String: AnyCodable],
              let type = status["type"]?.value as? String,
              ["active", "idle", "systemError"].contains(type)
        else { return }
        lastSteeringThreadStatus = type
        if nativeSteeringInProgress || detachedSteeringTurn {
            if type == "active", steeringSawIdle {
                steeringSawActive = true
                steeringSawActiveAfterIdle = true
            }
            if type == "idle" || type == "systemError" { steeringSawIdle = true }
            finishDetachedSteeringIfReady()
        }
    }

    private func finishDetachedSteeringIfReady() {
        guard detachedSteeringTurn, !nativeSteeringInProgress, steeringSawActive,
              lastSteeringThreadStatus == "idle" || lastSteeringThreadStatus == "systemError"
        else { return }
        detachedSteeringTurn = false
        if lastSteeringThreadStatus == "systemError" { session.lastError = "Steered turn failed." }
        deferCompletedOutputBoundaryUntilUpdatesDrain()
        onPromptWorkChanged?()
    }

    public var isIdleForProjectRebinding: Bool {
        !hasRetainedCleanupPromptWork && localTitleTask == nil
    }

    public var hasRetainedCleanupPromptWork: Bool {
        steerInProgress
            || detachedSteeringTurn
            || !deferredQueueAcknowledgements.isEmpty
            || activePromptID != nil
            || session.transcript.streamingState != .idle
            || (session.pendingQueuePersistenceCount > 0 && !session.queue.isEmpty)
    }

    public var hasRetainedCleanupSteerWork: Bool {
        steerInProgress || detachedSteeringTurn
    }

    public var hasRetainedCleanupForkBarrierWork: Bool {
        nativeForkBarrierActive
    }

    /// Direct prompt RPC path. `queuedItemId` is set when called by the
    /// flusher; nil when called from the user-typed-and-submitted path.
    /// `onPromptFinished` fires when the active turn ends (success or
    /// cancel/failure) and lets the composer reconcile its persisted
    /// draft. Stale completions (steer cancelled us; another sendNow
    /// took ownership) skip the callback so the composer stays in sync
    /// with the SUCCESSOR turn only.
    public func sendNow(
        blocks: [ACPContentBlock],
        queuedItemId: UUID?,
        delegatedSource: ACPDelegatedPromptSource? = nil,
        brokerOperationKey: String? = nil,
        recordUserPrompt: Bool = true,
        normalUserTurn: Bool = true,
        recordedUserMessageID: UUID? = nil,
        draft: ACPComposerDraft? = nil,
        onDispatchRegistered: (@Sendable () -> Void)? = nil,
        beforeRequestHandoff: (@Sendable (ACPBrokerGeneration?) async throws -> Void)? = nil,
        onRequestHandoffDidOccur: (@Sendable () throws -> Void)? = nil,
        onPromptFinished: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        discardPendingSuccessfulTurn("sendNow")
        flushPendingIncomingUpdates()
        let preflight = preflightRefusal(of: blocks)
        let promptID = session.allocatePromptID()
        // Register ownership SYNCHRONOUSLY, before the Task spawn. Without
        // this, `detach.invalidateActivePrompt()` (or another concurrent
        // cancel) could land between the increment above and the Task's
        // first `MainActor.run`, see no active prompt to invalidate, and
        // the Task would then run normally, fail on `connection.shutdown`,
        // and persist `lastError` on the queue head — defeating the
        // detach-clears-cleanly fix from the previous commit.
        if let previous = activePromptID { promptLifecycle.forget(previous) }
        promptLifecycle.submit(promptID)
        activePromptID = promptID
        // The error showing when this prompt was sent; its success makes it
        // stale, but not one raised while the turn ran.
        let lastErrorAtSend = session.lastError
        let connectionIsCurrent = isConnectionCurrent
        let queueDispatchHandoffTracker = self.queueDispatchHandoffTracker
        latestPromptTask = Task {
            [weak self, onDispatchRegistered, beforeRequestHandoff, onRequestHandoffDidOccur,
             onPromptFinished, connectionIsCurrent, queuedItemId, queueDispatchHandoffTracker] in
            guard let self else {
                await MainActor.run {
                    onDispatchRegistered?()
                    if connectionIsCurrent() {
                        onPromptFinished?(false)
                    }
                }
                return
            }
            defer {
                if let queuedItemId {
                    queueDispatchHandoffTracker.finish(queuedItemId)
                }
            }
            let abandonUnrecordedPrompt = { @MainActor in
                self.promptLifecycle.forget(promptID)
                // Losing the lease stands this runner down inside the
                // check itself, so `stopped` is already true by the time
                // we get here. That teardown belongs to THIS prompt, not a
                // successor: when the connection still belongs to this
                // attempt and no newer prompt has taken over, the
                // submitter must learn the send failed — otherwise the
                // composer and remote gateways wait forever on a
                // completion that never fires. A replaced connection or a
                // newer active prompt keeps the callback (its successor
                // turn owns the outcome).
                let canFinishPrompt = self.isConnectionCurrent() &&
                    !self.steerInProgress &&
                    (self.activePromptID == nil || self.activePromptID == promptID)
                if self.activePromptID == promptID {
                    self.activePromptID = nil
                }
                self.cancelledPromptIDs.remove(promptID)
                // Even when a successor owns the outcome, this prompt's card
                // will never land, so its loading row must not linger.
                self.session.endPreparingAppAction(deliveredBy: delegatedSource)
                onDispatchRegistered?()
                if canFinishPrompt {
                    onPromptFinished?(false)
                }
            }
            guard await self.hasConfirmedLeaseForSideEffect() else {
                await abandonUnrecordedPrompt()
                return
            }
            let symbolExpansion = await ACPSymbolReference.expansion(
                of: blocks, worktreeRoot: URL(fileURLWithPath: self.worktreePath),
                embeddedContext: self.session.promptCapabilities.embeddedContext)
            // Resolution suspends for file reads, so a takeover can land
            // meanwhile. Confirm the lease again before recording anything.
            guard await self.hasConfirmedLeaseForSideEffect() else {
                await abandonUnrecordedPrompt()
                return
            }
            // Hydrated off-main, before the row, the checkpoint and the title:
            // resending a refused prompt must not show it twice. What is only
            // known once the row exists, like plugin context, is guarded after it.
            var refusal = preflight
            var hydratedBlocks: [ACPContentBlock] = []
            if refusal == nil, self.activePromptID == promptID {
                do throws(ACPPromptRefusal) {
                    let hydrated = try await Self.hydrate(
                        blocks,
                        promptCapabilities: self.session.promptCapabilities,
                        worktreePath: self.worktreePath,
                        agentInfo: self.session.agentInfo,
                        attachmentsDirectory: self.session.attachmentsDirectory,
                        allowsLocalImageLinks: self.remoteHost == nil
                    )
                    hydratedBlocks = ACPSymbolReference.replacingReferences(
                        in: await self.expandingSessionReferences(hydrated),
                        with: symbolExpansion)
                    try ACPPromptSizeGuard.check(hydratedBlocks)
                } catch {
                    refusal = error
                }
                guard await self.hasConfirmedLeaseForSideEffect() else {
                    await abandonUnrecordedPrompt()
                    return
                }
            }
            // A prompt no longer current falls through to the checks below,
            // which end it without touching state.
            if let refusal, self.activePromptID == promptID, !self.stopped, self.isConnectionCurrent() {
                // As a failed turn does, so a wait and the sidebar see it.
                self.session.turnFailure = refusal.localizedDescription
                if queuedItemId != nil {
                    self.session.setQueueHeadError(refusal.localizedDescription)
                    self.persistQueue()
                } else {
                    self.session.lastError = "prompt failed: \(refusal.localizedDescription)"
                }
                await abandonUnrecordedPrompt()
                self.onPromptWorkChanged?()
                self.flushQueueIfIdle()
                return
            }
            let checkpointPrompt = Self.textPreview(of: blocks)
            let checkpointHasAttachments = !Self.attachments(of: blocks).isEmpty
            let promptRecording = await MainActor.run { () -> (proceeded: Bool, messageID: UUID?, fileChangeReportRequestId: String?, predictedPromptRequestID: String?) in
                // Stopped, or its connection replaced, while symbol mentions
                // resolved: this prompt is over and must not be recorded.
                if self.activePromptID == promptID, self.stopped || !self.isConnectionCurrent() {
                    abandonUnrecordedPrompt()
                    return (false, nil, nil, nil)
                }
                // If we were cancelled while this Task was being scheduled,
                // exit without touching transcript or state. The connection
                // may already be torn down by detach, and recording the
                // user prompt now would leak transcript writes into a
                // detached session.
                if self.activePromptID != promptID {
                    self.cancelledPromptIDs.remove(promptID)
                    self.session.endPreparingAppAction(deliveredBy: delegatedSource)
                    onDispatchRegistered?()
                    if self.isConnectionCurrent(), !self.stopped,
                       !self.steerInProgress, self.activePromptID == nil {
                        onPromptFinished?(false)
                    }
                    return (false, nil, nil, nil)
                }
                // Only now that nothing can refuse it before the row: a refused
                // prompt starts no turn, so the Retry of an earlier failed one stands.
                self.session.clearRetryStatus()
                self.clearRetryablePrompt()
                // A queued prompt whose turn already started (its user prompt
                // is recorded) keeps that start: this is a resend of the same
                // turn, e.g. after a relaunch re-attached to a broker that
                // kept it running. Reporting the resend time instead would
                // treat a delegated child's mid-turn report as stale.
                let queuedTurnStartedAt = queuedItemId.flatMap { qid in
                    self.session.queue.first(where: { $0.id == qid && $0.transcriptRecorded })?.turnStartedAt
                }
                self.activePromptStartedAt = queuedTurnStartedAt ?? Int64(Date().timeIntervalSince1970 * 1000)
                self.activePromptStreamStart = self.connection.client.yieldedUpdateCount
                self.activePromptDelegatedSource = delegatedSource
                // Captured before the user prompt is recorded below, so the
                // floor points at this turn's own first transcript entry.
                self.activePromptTranscriptFloor = self.session.transcript.messages.count
                // Re-allow streaming boundary crossings now that we are inside
                // the Task and have confirmed this prompt is still active. The
                // RPC is sent below, so any agent chunk that follows is genuine
                // new output — N+1 bubble creation is correct from here on.
                self.session.allowsStreamingBoundaryCrossing = true
                // A queued id was decided and saved when the head was marked.
                // A direct send has no reused key, so a fresh id is always safe.
                let fileChangeReportRequestId: String? = if let queuedItemId {
                    self.session.queue.first { $0.id == queuedItemId }?.fileChangeReportRequestId
                } else if self.session.agentFileChangeReport != nil, recordUserPrompt || recordedUserMessageID != nil {
                    ACPAgentFileChangeReportRequest.newRequestId()
                } else {
                    nil
                }
                // Only a user's own turn can offer a suggestion when it ends,
                // so only it asks the agent for one. Any prompt spends the
                // previous turn's prediction.
                let predictedPromptRequestID: String? = if normalUserTurn, delegatedSource == nil,
                    self.session.forkRecord?.contextDeliveryPending != true,
                    self.session.supportsPredictedPrompt, self.requestsPredictedPrompt() {
                    ACPPredictedPrompt.newRequestID()
                } else {
                    nil
                }
                if let predictedPromptRequestID {
                    self.session.agentPrediction.expect(promptID: promptID, requestID: predictedPromptRequestID)
                } else {
                    self.session.agentPrediction.reset()
                }
                // Record the user prompt BEFORE awaiting `session/prompt`.
                // The agent streams `session/update` notifications through
                // `incomingUpdates` while the RPC is in flight, so if we
                // recorded after the await an agent_message_chunk could
                // land first and the transcript would render answer-
                // before-question. Skip for a queued retry whose prompt
                // is already in the transcript from the previous attempt.
                let shouldRecord: Bool = {
                    guard recordUserPrompt else { return false }
                    if let qid = queuedItemId,
                       let idx = self.session.queue.firstIndex(where: { $0.id == qid }),
                       self.session.queue[idx].transcriptRecorded {
                        return false
                    }
                    return true
                }()
                let interruptedTurnContinuation = queuedItemId.flatMap { qid in
                    self.session.queue.first(where: { $0.id == qid })?.interruptedTurnContinuation
                } ?? false
                if interruptedTurnContinuation {
                    self.session.expectInterruptedTurnContinuationEcho()
                }
                if shouldRecord, interruptedTurnContinuation, let qid = queuedItemId,
                   let idx = self.session.queue.firstIndex(where: { $0.id == qid }) {
                    let before = self.session.transcript.messages.count
                    if !self.session.followsTranscriptTail {
                        self.session.followsTranscriptTail = true
                        self.onResumeTranscriptTail?()
                    }
                    self.session.recordInterruptedTurnContinuation()
                    self.persistFromIndex(before)
                    self.session.queue[idx].transcriptRecorded = true
                    self.session.queue[idx].turnStartedAt = self.activePromptStartedAt
                    self.persistQueue()
                    self.resetStreamingPersistBuffer()
                    self.session.transcript.streamingState = .sending
                    return (true, nil, fileChangeReportRequestId, predictedPromptRequestID)
                }
                if shouldRecord {
                    let before = self.session.transcript.messages.count
                    let titleBefore = self.session.title
                    if !self.session.followsTranscriptTail {
                        self.session.followsTranscriptTail = true
                        self.onResumeTranscriptTail?()
                    }
                    let promptText = Self.textPreview(of: blocks)
                    // On the row from its first write: a checkpoint attaches in a
                    // later one, too late for a report that overtakes it.
                    let reportReference = fileChangeReportRequestId.map { [ACPMessage.Attachment.fileChangeReportReference(requestId: $0)] } ?? []
                    let messageID = self.session.recordUserPrompt(text: promptText,
                                                                  attachments: ACPSymbolReference.attachingSnapshots(
                                                                      to: Self.attachments(of: blocks, draft: draft),
                                                                      from: symbolExpansion) + reportReference,
                                                                  pastedSpans: draft?.pastedTextSpans(matching: promptText) ?? [],
                                                                  delegatedSource: delegatedSource)
                    self.persistFromIndex(before)
                    if self.session.title != titleBefore {
                        self.persistFallbackTitleIfStoredPlaceholder()
                    }
                    if !self.localTitleAttempted, delegatedSource == nil,
                       (!self.session.restoredFromPersistence || before == 0),
                       !self.session.transcript.messages.dropLast().contains(where: {
                           if case .user(_, _, let text, _, let source, _) = $0, source == nil {
                               return ACPLocalTitleGenerator.candidate(from: text) != nil
                           }
                           return false
                       }) {
                        self.generateLocalTitle(for: Self.textPreview(of: blocks))
                    }
                    if delegatedSource == nil {
                        self.onUserPromptRecorded?(promptText)
                    }
                    if let qid = queuedItemId,
                       let idx = self.session.queue.firstIndex(where: { $0.id == qid }) {
                        self.session.queue[idx].transcriptRecorded = true
                        self.session.queue[idx].turnStartedAt = self.activePromptStartedAt
                        if normalUserTurn {
                            self.session.normalQueuedTurnUserMessageIDs[qid] = messageID
                        }
                        self.persistQueue()
                    }
                    self.resetStreamingPersistBuffer()
                    self.session.transcript.streamingState = .sending
                    return (true, messageID, fileChangeReportRequestId, predictedPromptRequestID)
                }
                let recordedID = recordedUserMessageID
                    ?? queuedItemId.flatMap { self.session.normalQueuedTurnUserMessageIDs[$0] }
                if let recordedID {
                    var changed = Set<Int>()
                    if let index = self.session.replaceSymbolSnapshots(inUserMessage: recordedID, from: symbolExpansion) {
                        changed.insert(index)
                    }
                    if let fileChangeReportRequestId,
                       let index = self.session.bindFileChangeReportRequest(fileChangeReportRequestId, toUserMessage: recordedID) {
                        changed.insert(index)
                    }
                    if !changed.isEmpty {
                        self.persistIndices(changed)
                    }
                }
                self.resetStreamingPersistBuffer()
                self.session.transcript.streamingState = .sending
                return (true, nil, fileChangeReportRequestId, predictedPromptRequestID)
            }
            guard promptRecording.proceeded else { return }
            if let messageID = promptRecording.messageID,
               let checkpointID = await self.onCheckpointCapture?(checkpointPrompt, checkpointHasAttachments) {
                await MainActor.run {
                    guard self.session.attachCheckpoint(checkpointID, toUserMessage: messageID),
                          let index = self.session.transcript.messages.firstIndex(where: { message in
                              guard case .user(let id, _, _, _, _, _) = message else { return false }
                              return id == messageID
                          }) else { return }
                    self.persistIndices([index])
                }
            }
            do {
                let remoteId = self.session.remoteSessionId ?? self.sessionId
                let pendingPreamble = self.session.pendingMCPPreamble
                let pendingForkContext: String? = {
                    guard let fork = self.session.forkRecord,
                          fork.phase == .ready,
                          fork.mechanism == .transcriptTransfer,
                          fork.contextDeliveryPending
                    else { return nil }
                    return ACPTranscriptMarkdown.forkContext(
                        sourceAgentID: fork.sourceAgentID,
                        messages: Array(self.session.transcript.messages.prefix(fork.inheritedMessageCount))
                    )
                }()
                var wireBlocks = hydratedBlocks
                // Wire-only context is prepended for the agent and never part
                // of the recorded transcript — recording above used `blocks`.
                var privateBlocks: [ACPContentBlock] = []
                if let pendingPreamble { privateBlocks.append(.text(pendingPreamble)) }
                if let pendingForkContext { privateBlocks.append(.text(pendingForkContext)) }
                for context in await self.pluginContext?(self.sessionId) ?? [] { privateBlocks.append(.text(context)) }
                // An unattended reviewer's prompt goes out verbatim; it says what to do itself.
                if self.session.readOnlyRestricted, !self.session.unattendedReview {
                    privateBlocks.append(.text(ACPSideQuestion.guidance))
                }
                wireBlocks.insert(contentsOf: privateBlocks, at: 0)
                do {
                    try ACPPromptSizeGuard.check(wireBlocks, forkContext: pendingForkContext)
                } catch {
                    onDispatchRegistered?()
                    throw error
                }
                // A queued turn is found at launch by its `.sending` row, saved
                // before dispatch; a direct one needs its marker saved just as
                // durably before the prompt can reach the agent. Set after the
                // preflight work, so an exit during it leaves no stale marker.
                var markedDirectTurn = false
                if queuedItemId == nil {
                    let markerWrite = await MainActor.run { () -> Task<Void, Never>? in
                        guard self.activePromptID == promptID else { return nil }
                        self.setDirectTurnInFlight(true)
                        return self.persistenceTail
                    }
                    markedDirectTurn = markerWrite != nil
                    await markerWrite?.value
                }
                // Invalidated before the request went out: a turn that was never
                // sent must not be continued. A newer prompt owns its own marker.
                let releaseUnsentMarker = { @MainActor in
                    guard markedDirectTurn, self.activePromptID == nil || self.activePromptID == promptID else { return }
                    self.setDirectTurnInFlight(false)
                }
                guard await self.hasConfirmedLeaseForSideEffect() else {
                    await releaseUnsentMarker()
                    onDispatchRegistered?()
                    throw CancellationError()
                }
                // Hydration suspends for file I/O. A steer can invalidate this
                // prompt while that work is in progress, so verify ownership
                // again before sending a stale RPC.
                guard await MainActor.run(body: {
                    guard self.activePromptID == promptID else {
                        releaseUnsentMarker()
                        return false
                    }
                    // Usage starts when the prompt goes out, after checkpoints, attachments and context providers.
                    // An autonomous cycle's cost not reported yet is what arrived before it.
                    self.reportAutonomousUsage(cost: nil)
                    self.takeOverRunningCycles()
                    let sentAt = self.nextSentAt()
                    // Updates sent during that work belong to what came before.
                    self.activePromptStreamStart = self.connection.client.yieldedUpdateCount
                    self.unreportedPrompts[promptID] = (
                        self.activePromptStartedAt ?? sentAt, sentAt, self.activePromptStreamStart, self.session.currentModel, false)
                    self.noteSent(promptID, streamStart: self.activePromptStreamStart)
                    self.session.expectSymbolExpansionEchoes(symbolExpansion.sentBlocks)
                    // ponytail: a prompt whose result never arrives (a lost connection) leaves its entry; keep a few.
                    // The oldest is reported without tokens before it goes, so every sent turn still gets a row.
                    // Usage it holds counts too, or a result that never comes would hold every later turn's.
                    if self.unreportedPrompts.count + self.heldUsage.count > 8,
                       let oldest = self.unreportedPrompts.keys.min() {
                        // One that never reached the transport is no turn, and only goes.
                        if self.promptHandoffs.contains(oldest) {
                            self.reportSupersededTurnUsage(oldest, quota: nil)
                        } else {
                            self.unreportedPrompts[oldest] = nil
                            self.reportHeldUsage()
                        }
                    }
                    return true
                }) else {
                    onDispatchRegistered?()
                    throw CancellationError()
                }
                let promptOutcome = try await self.connection.prompt(
                    sessionId: remoteId,
                    blocks: wireBlocks,
                    brokerOperationKey: brokerOperationKey,
                    acknowledgeDurableConsumption: queuedItemId == nil && pendingForkContext == nil,
                    fileChangeReportRequestId: promptRecording.fileChangeReportRequestId,
                    predictedPromptRequestID: promptRecording.predictedPromptRequestID,
                    onRequestHandoff: onDispatchRegistered,
                    onTransportHandoff: { [weak self, promptHandoffs] in
                        promptHandoffs.mark(promptID)
                        Task { @MainActor in
                            guard let self, !self.stopped, self.isConnectionCurrent(),
                                  self.activePromptID == promptID,
                                  self.session.transcript.streamingState == .sending
                            else { return }
                            self.session.transcript.streamingState = .streaming
                        }
                    },
                    beforeRequestHandoff: beforeRequestHandoff,
                    onRequestHandoffDidOccur: onRequestHandoffDidOccur
                )
                let reportsFailure = promptOutcome.failure.isPresent
                if reportsFailure {
                    // A failure's row belongs after the updates sent before it.
                    await self.waitForPromptUpdateDelivery(promptID: promptID)
                }
                await MainActor.run {
                    guard self.isConnectionCurrent() else { return }
                    let isActivePrompt = self.activePromptID == promptID
                    let hasNewerActivePrompt = self.activePromptID != nil && !isActivePrompt
                    // Read-only here (not `.remove`): `deferCompletedOutputBoundaryUntilUpdatesDrain`'s
                    // `successfulTurn` closure below also checks `cancelledPromptIDs.contains(promptID)`
                    // and needs the id still present when it runs. The actual removal happens once,
                    // after the `isActivePrompt` block, mirroring the pre-existing cleanup point.
                    let wasCancelled = self.cancelledPromptIDs.contains(promptID)
                    let completionResult: ACPTurnCompletion.Result = wasCancelled
                        ? .cancelled : promptOutcome.stopReason.v1Result(failure: promptOutcome.failure)
                    var promptAcknowledgement = !reportsFailure ? promptOutcome.acknowledgement : self.applyResponseFailure(
                        promptOutcome.failure,
                        promptID: promptID,
                        endedTurn: isActivePrompt && Self.recordEndedTurn(promptOutcome, wasCancelled: wasCancelled),
                        acknowledging: promptOutcome.acknowledgement)
                    // A retried item or a wake records no user row, so its result
                    // has to close the failure it follows. A superseded prompt's
                    // result says nothing about the last turn.
                    if isActivePrompt, completionResult.closesEarlierTurnFailure {
                        promptAcknowledgement = self.persistIncidentRows(
                            self.session.clearTrailingTurnFailures(), acknowledging: promptAcknowledgement)
                    }
                    // A failed turn delivered its one-time context only if it shows
                    // model work; otherwise the next prompt carries it again.
                    // Read here: the floor goes when the turn ends.
                    let modelWorkShown = isActivePrompt && self.activeTurnShowedModelWork()
                    let retainsContext = reportsFailure && completionResult.isFailedOrLimited && !modelWorkShown
                    // A cancelled/superseded prompt's response can still
                    // arrive after a successor has started or finished.
                    // Its tokens are real spend, so always fold them into
                    // the session total, but only overwrite "last turn"
                    // when this response still belongs to the active
                    // prompt — otherwise it would show stale usage as
                    // current, or clear a newer prompt's just-recorded one.
                    self.session.recordPromptQuota(promptOutcome.quota, updatesLastTurn: isActivePrompt)
                    if !isActivePrompt {
                        self.reportSupersededTurnUsage(promptID, quota: promptOutcome.quota, result: completionResult)
                    }
                    let deliveredForkContext = pendingForkContext != nil && !retainsContext
                    // The agent received the preamble whenever the RPC above
                    // succeeded, regardless of whether this prompt is still
                    // "active" by the time we get back on the main actor —
                    // guard against a racing change (e.g. a new preamble
                    // queued mid-flight) before clearing.
                    if !retainsContext, let pendingPreamble, self.session.pendingMCPPreamble == pendingPreamble {
                        self.session.pendingMCPPreamble = nil
                        self.session.mcpPreambleSent = true
                        self.persistMCPPreambleSent()
                    }
                    if deliveredForkContext,
                       var fork = self.session.forkRecord,
                       fork.contextDeliveryPending {
                        fork.contextDeliveryPending = false
                        self.session.forkRecord = fork
                    }
                    if deliveredForkContext {
                        if queuedItemId == nil {
                            self.persistForkContextDelivered(acknowledging: promptAcknowledgement)
                        } else if !isActivePrompt {
                            self.persistForkContextDelivered(acknowledging: promptAcknowledgement)
                        }
                    }
                    let typedUsageLimit = isActivePrompt && completionResult == .limited
                        ? self.typedUsageLimit(promptOutcome.failure) : nil
                    if let typedUsageLimit {
                        self.session.clearRetryStatus()
                        // A direct prompt's fork context and acknowledgement were
                        // handled above; a queued one's wait for this queue write.
                        self.applyUsageLimit(
                            typedUsageLimit,
                            failedQueuedItemId: queuedItemId,
                            deliveredForkContext: queuedItemId != nil && deliveredForkContext,
                            acknowledging: queuedItemId != nil ? promptAcknowledgement : nil
                        )
                        self.activePromptID = nil
                        self.emitTurnCompleted(.limited, promptID: promptID, quota: promptOutcome.quota)
                        self.deferCompletedOutputBoundaryUntilUpdatesDrain()
                        self.onPromptWorkChanged?()
                    } else if isActivePrompt {
                        self.session.clearRetryStatus()
                        let completionUserMessageID = promptRecording.messageID
                            ?? recordedUserMessageID
                            ?? queuedItemId.flatMap { self.session.normalQueuedTurnUserMessageIDs[$0] }
                        // Only a turn that reported its failure; `.failed` means nothing else here.
                        let failureMessage: String? = if reportsFailure, case .failed(let message) = completionResult {
                            message
                        } else {
                            nil
                        }
                        // Some failed heads keep their place for a manual retry. Consuming
                        // a resume would leave the session Limited with nothing to resume;
                        // a wake that shows no model work is hidden, so the agent would
                        // never learn its job finished. Either blocks what follows on its
                        // own, like any failed head.
                        let keepsFailedHead = failureMessage != nil && queuedItemId != nil
                            && self.session.queue.first?.id == queuedItemId
                            && (self.session.queue.first?.usageLimit != nil
                                || (self.session.queue.first?.backgroundTaskWake != nil && !modelWorkShown))
                        // Ahead of the consumption below, whose write stores the hold.
                        let heldNext = failureMessage != nil && !keepsFailedHead
                            && self.session.holdNextQueuedPrompt(after: queuedItemId)
                        // Read before the consumption below. A kept head has its own
                        // Retry, and a wake or a resume is not the user's prompt.
                        let failedItem = queuedItemId.flatMap { id in self.session.queue.first { $0.id == id } }
                        let isUserPrompt = normalUserTurn && delegatedSource == nil && !keepsFailedHead
                            && failedItem?.backgroundTaskWake == nil && failedItem?.usageLimit == nil
                        if failureMessage != nil, isUserPrompt, case .record(let record) = promptOutcome.failure {
                            let failure = ACPRetryableFailure(incidentId: record.id, promptID: promptID)
                            self.retryablePrompt = (failure, blocks, draft)
                            self.session.setRetryableFailure(failure)
                        }
                        if keepsFailedHead, let failureMessage {
                            // A retry under the same key would replay this failure
                            // from the broker instead of reaching the agent.
                            self.session.setQueueHeadError(
                                failureMessage,
                                advancesBrokerOperationAttempt: brokerOperationKey != nil
                            )
                            if deliveredForkContext {
                                self.persistForkContextDeliveredAndQueue(acknowledging: promptAcknowledgement)
                            } else {
                                self.persistQueue(acknowledging: promptAcknowledgement)
                            }
                        } else if let queuedItemId {
                            let completedItem = self.session.queue.first
                            let wakeRows = completedItem.map { self.markBackgroundWakesDelivered(for: $0) } ?? []
                            self.session.normalQueuedTurnIDs.remove(queuedItemId)
                            self.session.normalQueuedTurnUserMessageIDs.removeValue(forKey: queuedItemId)
                            if let completedItem, completedItem.backgroundTaskWake != nil {
                                self.persistBackgroundWakeAndQueue(rows: wakeRows, consuming: completedItem,
                                    deliveredForkContext: deliveredForkContext, acknowledging: promptAcknowledgement)
                            } else {
                                _ = self.session.popQueueHead()
                                if deliveredForkContext {
                                    self.persistForkContextDeliveredAndQueue(acknowledging: promptAcknowledgement)
                                } else {
                                    self.persistQueue(acknowledging: promptAcknowledgement)
                                }
                            }
                        } else if heldNext {
                            self.persistQueue()
                        }
                        if !wasCancelled, failureMessage == nil, self.session.usageLimit != nil || self.session.usageLimitResumeItem != nil {
                            self.session.usageLimit = nil
                            self.persistUsageLimit()
                            if self.session.removeUsageLimitResume() {
                                self.persistQueue()
                            }
                        }
                        self.activePromptID = nil
                        if !wasCancelled, failureMessage == nil, self.session.lastError == lastErrorAtSend { self.session.lastError = nil }
                        // An unreadable record has no row to show it.
                        if let failureMessage, case .unreadable = promptOutcome.failure {
                            self.session.lastError = "prompt failed: \(failureMessage)"
                        }
                        self.emitTurnCompleted(
                            completionResult, promptID: promptID, quota: promptOutcome.quota, reportsAtBoundary: true)
                        self.deferCompletedOutputBoundaryUntilUpdatesDrain(
                            successfulTurn: completionUserMessageID.flatMap { userMessageID in
                                guard completionResult == .completed,
                                      normalUserTurn,
                                      delegatedSource == nil,
                                      pendingForkContext == nil,
                                      !self.cancelledPromptIDs.contains(promptID)
                                else {
                                    nextPromptLogger.notice("prompt \(promptID) not a suggestion candidate: normalUserTurn=\(normalUserTurn) delegated=\(delegatedSource != nil) forkContext=\(pendingForkContext != nil) cancelled=\(self.cancelledPromptIDs.contains(promptID))")
                                    return nil
                                }
                                return NextPromptCompletedTurn(
                                    sessionID: self.sessionId,
                                    incarnation: self.session.incarnation,
                                    promptID: promptID,
                                    userMessageID: userMessageID,
                                    transcriptRevision: self.session.transcript.conversationRevision
                                )
                            }
                        )
                        if completionUserMessageID == nil {
                            nextPromptLogger.notice("prompt \(promptID) not a suggestion candidate: no recorded user message")
                        }
                        self.onPromptWorkChanged?()
                    } else {
                        nextPromptLogger.notice("prompt \(promptID) not a suggestion candidate: no longer the active prompt (newerActive=\(hasNewerActivePrompt), cancelled=\(wasCancelled))")
                    }
                    // `ACPConnection.prompt` left this ack to us. A queued active
                    // prompt and a delivered fork marker handed it to their writes.
                    if reportsFailure,
                       !(isActivePrompt && queuedItemId != nil),
                       !(deliveredForkContext && (queuedItemId == nil || !isActivePrompt)) {
                        self.acknowledgeBehindQueuedPersistence(promptAcknowledgement)
                    }
                    self.cancelledPromptIDs.remove(promptID)
                    self.promptLifecycle.forget(promptID)
                    if !hasNewerActivePrompt {
                        onPromptFinished?(true)
                    }
#if DEBUG
                    self.onPromptResponseProcessedForTesting?(promptID)
#endif
                }
            } catch {
                self.markUnsentUnlessAgentAnswered(promptID, error)
                await self.waitForPromptUpdateDelivery(promptID: promptID)
                await MainActor.run {
                    guard self.isConnectionCurrent() else { return }
                    self.forgetUsageUnlessAgentAnswered(promptID, error)
                    let wasCancelled = self.cancelledPromptIDs.remove(promptID) != nil
                    let isActivePrompt = self.activePromptID == promptID
                    let hasNewerActivePrompt = self.activePromptID != nil && !isActivePrompt
                    if !isActivePrompt {
                        self.reportSupersededTurnUsage(promptID, quota: nil,
                            result: wasCancelled ? .cancelled : .failed(error.localizedDescription))
                    }
                    // A prompt stopped by a usage limit reached the agent and a
                    // continue is scheduled, so the composer must not restore it.
                    var deliveredBeforeUsageLimit = false
                    if isActivePrompt {
                        self.session.clearRetryStatus()
                        self.flushStreamingPersist()
                        let usageLimit: ACPUsageLimit? = {
                            guard !wasCancelled, ACPAuthFailure.message(from: error) == nil else { return nil }
                            let bufferedText = self.bufferedAgentText()
                            // Join a flushed prefix with its buffered suffix, but also
                            // recognize a complete buffered limit after ordinary output.
                            let candidates = [
                                [self.currentTurnLastAgentText(), bufferedText].compactMap { $0 }.joined(),
                                bufferedText,
                            ].compactMap { $0 }
                            let now = Date()
                            return candidates.lazy.compactMap { text in
                                ACPUsageLimitDetector.detect(
                                    error: error,
                                    turnAgentText: text,
                                    claudeRateLimit: self.session.latestClaudeRateLimit,
                                    now: now,
                                    resettableUnlessClaude: self.session.agentId != ACPManagedAdapterDescriptor.claude.agentID
                                )
                            }.first
                        }()
                        if let usageLimit {
                            deliveredBeforeUsageLimit = true
                            self.applyUsageLimit(usageLimit, failedQueuedItemId: queuedItemId)
                            self.activePromptID = nil
                            self.emitTurnCompleted(.limited, promptID: promptID)
                            self.deferCompletedOutputBoundaryUntilUpdatesDrain()
                            self.onPromptWorkChanged?()
                        } else {
                            let authReason = wasCancelled ? nil : ACPAuthFailure.message(from: error)
                            let errorMessage = authReason ?? error.localizedDescription
                            if queuedItemId != nil, !wasCancelled, authReason == nil {
                                // Queued send failed naturally — leave the item
                                // at the head with lastError so the bubble shows
                                // Retry. Cancelled queued sends had the item
                                // discarded elsewhere (steer) and don't surface.
                                let terminalBrokerFailure: Bool = {
                                    guard brokerOperationKey != nil else { return false }
                                    if case ACPClientError.jsonrpc = error {
                                        return true
                                    }
                                    return false
                                }()
                                self.session.setQueueHeadError(
                                    errorMessage,
                                    advancesBrokerOperationAttempt: terminalBrokerFailure
                                )
                                self.persistQueue()
                            } else if queuedItemId != nil, authReason != nil {
                                self.session.restoreQueue(self.session.queue)
                                self.persistQueue()
                            } else if queuedItemId == nil, !wasCancelled, authReason == nil {
                                self.session.lastError = "prompt failed: \(errorMessage)"
                            }
                            if let authReason {
                                self.enterAuthRequired(reason: authReason)
                            }
                            self.activePromptID = nil
                            self.emitTurnCompleted(wasCancelled ? .cancelled : .failed(errorMessage), promptID: promptID)
                            self.deferCompletedOutputBoundaryUntilUpdatesDrain()
                            self.onPromptWorkChanged?()
                        }
                    }
                    if !hasNewerActivePrompt {
                        onPromptFinished?(wasCancelled || deliveredBeforeUsageLimit)
                    }
                    self.promptLifecycle.forget(promptID)
#if DEBUG
                    self.onPromptResponseProcessedForTesting?(promptID)
#endif
                }
            }
        }
    }

    @discardableResult
    public func sendRecoveryContext(
        _ prompt: String,
        flushQueueOnCompletion: Bool = true,
        onCompleted: (@MainActor (_ delivered: Bool) -> Void)? = nil
    ) -> Bool {
        guard !nativeForkBarrierActive, !session.holdsPromptsForDelegatedSelection else { return false }
        guard (try? ACPPromptSizeGuard.check([.text(prompt)])) != nil else {
            session.contextRecoveryStatus = .failed("The conversation is too large to send as context.")
            return false
        }
        turnPublicationGeneration += 1
        discardPendingSuccessfulTurn("sendRecoveryContext")
        flushPendingIncomingUpdates()
        clearRetryablePrompt()
        let promptID = session.allocatePromptID()
        if let previous = activePromptID { promptLifecycle.forget(previous) }
        activePromptID = promptID
        let connectionIsCurrent = isConnectionCurrent
        latestPromptTask = Task { [weak self, onCompleted, connectionIsCurrent] in
            guard let self else {
                await MainActor.run {
                    if connectionIsCurrent() {
                        onCompleted?(false)
                    }
                }
                return
            }
            let proceeded = await MainActor.run { () -> Bool in
                if self.activePromptID != promptID {
                    self.cancelledPromptIDs.remove(promptID)
                    return false
                }
                guard connectionIsCurrent(), !self.stopped else {
                    self.cancelledPromptIDs.remove(promptID)
                    return false
                }
                self.session.allowsStreamingBoundaryCrossing = true
                self.resetStreamingPersistBuffer()
                self.session.transcript.streamingState = .sending
                // A recovery prompt is usage of its own, reported with its result (never as a turn completion).
                self.reportAutonomousUsage(cost: nil)
                self.takeOverRunningCycles()
                let sentAt = self.nextSentAt()
                self.unreportedPrompts[promptID] = (
                    sentAt, sentAt, self.connection.client.yieldedUpdateCount, self.session.currentModel, true)
                self.noteSent(promptID, streamStart: self.connection.client.yieldedUpdateCount)
                return true
            }
            guard proceeded else {
                await MainActor.run {
                    if connectionIsCurrent() {
                        onCompleted?(false)
                    }
                }
                return
            }
            do {
                let remoteId = self.session.remoteSessionId ?? self.sessionId
                let promptOutcome = try await self.connection.prompt(
                    sessionId: remoteId, blocks: [.text(prompt)],
                    onTransportHandoff: { [promptHandoffs] in promptHandoffs.mark(promptID) })
                if promptOutcome.failure.isPresent {
                    await self.waitForPromptUpdateDelivery(promptID: promptID)
                }
                await MainActor.run {
                    guard connectionIsCurrent() else { return }
                    let wasCancelled = self.cancelledPromptIDs.remove(promptID) != nil
                    let isActivePrompt = self.activePromptID == promptID
                    if promptOutcome.failure.isPresent {
                        self.acknowledgeBehindQueuedPersistence(self.applyResponseFailure(
                            promptOutcome.failure,
                            promptID: promptID,
                            endedTurn: isActivePrompt && Self.recordEndedTurn(promptOutcome, wasCancelled: wasCancelled),
                            acknowledging: promptOutcome.acknowledgement))
                    }
                    // See the matching comment in sendNow: always accumulate
                    // into the session total, only overwrite "last turn"
                    // when this response still belongs to the active prompt.
                    self.session.recordPromptQuota(promptOutcome.quota, updatesLastTurn: isActivePrompt)
                    if isActivePrompt {
                        self.activePromptID = nil
                        self.deferCompletedOutputBoundaryUntilUpdatesDrain(
                            flushQueueWhenReady: flushQueueOnCompletion
                        )
                        self.onPromptWorkChanged?()
                    }
                    // Always resolve the recovery status, even when a newer
                    // prompt (e.g. the user steered) has taken over the
                    // transport. Unlike `sendNow`, whose completion legitimately
                    // hands UI state to its successor turn, this callback is the
                    // ONLY thing that clears the "Restoring…" spinner — skipping
                    // it on supersession strands the spinner forever.
                    let result: ACPTurnCompletion.Result = wasCancelled
                        ? .cancelled : promptOutcome.stopReason.v1Result(failure: promptOutcome.failure)
                    self.reportSupersededTurnUsage(promptID, quota: promptOutcome.quota, result: result)
                    onCompleted?(isActivePrompt && !wasCancelled && !result.isFailedOrLimited)
#if DEBUG
                    self.onPromptResponseProcessedForTesting?(promptID)
#endif
                }
            } catch {
                self.markUnsentUnlessAgentAnswered(promptID, error)
                await MainActor.run {
                    guard connectionIsCurrent() else { return }
                    self.forgetUsageUnlessAgentAnswered(promptID, error)
                    _ = self.cancelledPromptIDs.remove(promptID)
                    let isActivePrompt = self.activePromptID == promptID
                    if isActivePrompt {
                        self.flushStreamingPersist()
                        self.activePromptID = nil
                        self.session.transcript.streamingState = .idle
                        self.onPromptWorkChanged?()
                    }
                    self.reportSupersededTurnUsage(
                        promptID, quota: nil, result: .failed(error.localizedDescription))
                    // See the success path above: the recovery status must
                    // resolve regardless of supersession or the spinner strands.
                    onCompleted?(false)
#if DEBUG
                    self.onPromptResponseProcessedForTesting?(promptID)
#endif
                }
            }
        }
        return true
    }

    /// First text block as the user-facing preview. Used when recording
    /// the queued item's bubble in the transcript on flush. Concatenating
    /// every text block matches the wire shape we already send.
    public static func textPreview(of blocks: [ACPContentBlock]) -> String {
        blocks.compactMap { b -> String? in
            if case .text(let s) = b { return s }
            return nil
        }.joined()
    }

    /// Attachments derived from the prompt blocks for the user-bubble UI:
    /// resource links plus deferred image blocks (which still carry the staged
    /// file uri). Mirrors the shape `recordUserPrompt` expects (which
    /// previously came from the composer-level attachments array). Inline-
    /// hydrated images (uri == nil) are intentionally skipped — they have no
    /// file to point the thumbnail at and only appear post-`hydrate`.
    ///
    /// `blocks` always flattens an image's original mid-sentence position —
    /// `Self.blocks(text:attachments:)` emits one leading text block followed
    /// by every attachment in order, so the composer's interleaving is gone
    /// by the time it gets here. `draft`, when supplied, is the structured
    /// `ACPComposerDraft` captured at submit time (still ordered, still
    /// interleaved); its image segments are matched to this call's image
    /// blocks by position to recover each one's `textOffset`. Omitted
    /// (`nil`) for callers with no draft on hand (checkpoint bookkeeping,
    /// delegated/commentary content) — every image attachment they produce
    /// simply carries no offset.
    public static func attachments(
        of blocks: [ACPContentBlock],
        draft: ACPComposerDraft? = nil
    ) -> [ACPMessage.Attachment] {
        var offsets = ArraySlice(draft?.imageTextOffsets() ?? [])
        return blocks.compactMap { b -> ACPMessage.Attachment? in
            if case .resourceLink(let uri, let name) = b {
                return ACPMessage.Attachment(uri: uri, name: name)
            }
            if case .resource(let uri, _, _) = b {
                return ACPMessage.Attachment(uri: uri, name: URL(string: uri)?.lastPathComponent)
            }
            if case .blobResource(let uri, _, _) = b {
                return ACPMessage.Attachment(uri: uri, name: URL(string: uri)?.lastPathComponent)
            }
            if case .image(_, let uri, let mime) = b, let uri {
                let name = URL(string: uri)?.lastPathComponent
                let offset = offsets.isEmpty ? nil : offsets.removeFirst()
                return ACPMessage.Attachment(uri: uri, name: name, mimeType: mime ?? "image/png", textOffset: offset)
            }
            return nil
        }
    }

    private func deferCompletedOutputBoundaryUntilUpdatesDrain(
        flushQueueWhenReady: Bool = true,
        successfulTurn: NextPromptCompletedTurn? = nil
    ) {
        let target = connection.client.yieldedUpdateCount
        pendingCompletedOutputBoundary = (
            updateCount: max(pendingCompletedOutputBoundary?.updateCount ?? target, target),
            successfulTurn: successfulTurn
        )
        applyPendingCompletedOutputBoundaryIfReady(flushQueueWhenReady: flushQueueWhenReady)
    }

    private func reportTurnCompletionAwaitingDrain() {
        guard let completion = turnCompletionAwaitingDrain else { return }
        turnCompletionAwaitingDrain = nil
        onTurnCompleted?(completion)
    }

    private func applyPendingCompletedOutputBoundaryIfReady(flushQueueWhenReady: Bool) {
        guard !nativeSteeringInProgress, !detachedSteeringTurn,
              let boundary = pendingCompletedOutputBoundary,
              appliedUpdateCount >= boundary.updateCount
        else {
            if let turn = pendingCompletedOutputBoundary?.successfulTurn {
                nextPromptLogger.debug("prompt \(turn.promptID) waiting: steering=\(self.nativeSteeringInProgress || self.detachedSteeringTurn) updatesApplied=\(self.appliedUpdateCount)/\(self.pendingCompletedOutputBoundary?.updateCount ?? 0)")
            }
            return
        }
        pendingCompletedOutputBoundary = nil
        flushStreamingPersist()
        // markCompletedOutputBoundary() materialises any held replay candidate
        // (a stranded final chunk); persist the appended rows so they survive
        // detach/reopen — no `ACPSessionUpdate` carries them here.
        let before = session.transcript.messages.count
        session.markCompletedOutputBoundary()
        if session.transcript.messages.count > before {
            persistFromIndex(before)
        }
        reportTurnCompletionAwaitingDrain()
        guard activePromptID == nil else {
            if let turn = boundary.successfulTurn { nextPromptLogger.notice("prompt \(turn.promptID) dropped at boundary: another prompt is active") }
            return
        }
        // The turn's updates have drained: its echoes have all arrived.
        session.endPromptEchoTurn()
        if session.settlesAtResult {
            // A child's permission or question parked during the turn
            // outlives its result: the turn ending must not hide it.
            session.settleWaitingState(foregroundTurnActive: false)
        } else {
            session.transcript.streamingState = .idle
        }
        guard flushQueueWhenReady else {
            if let turn = boundary.successfulTurn { nextPromptLogger.notice("prompt \(turn.promptID) dropped at boundary: queue flush deferred") }
            return
        }
        flushQueueIfIdle()
        guard let turn = boundary.successfulTurn else { return }
        if let blocker = successfulTurnBlocker() {
            nextPromptLogger.notice("prompt \(turn.promptID) dropped at boundary: \(blocker, privacy: .public)")
            return
        }
        let publicationGeneration = turnPublicationGeneration
        let publicationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.flushPersistence()
            if self.turnPublicationGeneration != publicationGeneration {
                nextPromptLogger.notice("prompt \(turn.promptID) dropped before publishing: superseded")
                return
            }
            if self.session.nextPromptID != turn.promptID + 1 {
                nextPromptLogger.notice("prompt \(turn.promptID) dropped before publishing: a newer prompt was allocated")
                return
            }
            if let blocker = self.successfulTurnBlocker() {
                nextPromptLogger.notice("prompt \(turn.promptID) dropped before publishing: \(blocker, privacy: .public)")
                return
            }
            self.onSuccessfulTurn(NextPromptCompletedTurn(
                sessionID: turn.sessionID,
                incarnation: turn.incarnation,
                promptID: turn.promptID,
                userMessageID: turn.userMessageID,
                transcriptRevision: self.session.transcript.conversationRevision
            ))
        }
#if DEBUG
        turnPublicationTasksForTesting?[turn.promptID] = publicationTask
#endif
    }

    /// Append a system notice to the session AND persist it. Use this
    /// instead of `session.appendSystemNotice` directly so the message
    /// survives a session reload.
    public func appendAndPersistSystemNotice(_ text: String) {
        let before = session.transcript.messages.count
        session.appendSystemNotice(text)
        persistFromIndex(before)
    }

    /// Append an outcome card and persist it. False on a read-only mirror,
    /// which leaves the transcript alone.
    public func appendAndPersistOutcomeCard(_ card: ACPOutcomeCard) -> Bool {
        guard holdsLeaseForWrite() else { return false }
        recordOutcomeCard(card)
        return true
    }

    /// Like an answered question: mid-turn, the card splits the running
    /// output, explicit message ids included, so later chunks land below it.
    private func recordOutcomeCard(_ card: ACPOutcomeCard) {
        guard !steeringRowPersistencePending else {
            deferredHistoryRows.append(.outcomeCard(card))
            return
        }
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        flushStreamingPersist()
        let before = session.transcript.messages.count
        session.appendOutcomeCard(card)
        let index = session.transcript.messages.count - 1
        var dirty: Set<Int> = []
        if session.foregroundTurnActive() || session.transcript.streamingState == .sending {
            dirty = beginOutputBoundary(beforeUserMessageAt: index, followingUserCount: 0).dirty
        }
        persistIndices(dirty.union(before...index))
    }

    /// Drain pre-answer output before adding the permanent question record.
    public func recordQuestionAnswer(_ answer: ACPAnsweredQuestion) {
        guard !steeringRowPersistencePending else {
            deferredHistoryRows.append(.question(answer))
            return
        }
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        flushStreamingPersist()
        let before = session.transcript.messages.count
        session.appendQuestionAnswer(answer)
        let index = session.transcript.messages.count - 1
        var dirty: Set<Int> = []
        if session.foregroundTurnActive() || session.transcript.streamingState == .sending {
            // An answer splits narration, but introduces no provider user message.
            dirty = beginOutputBoundary(beforeUserMessageAt: index, followingUserCount: 0).dirty
        }
        persistIndices(dirty.union(before...index))
    }

    /// Record an answered optional question as the user row the adapter
    /// replays for it. The agent reads the answer mid-turn, like a native
    /// steer, so the row splits the running output the same way; it is not a
    /// prompt, so nothing else about the turn changes.
    ///
    /// While a steering row is still persisting, its rollback could remove
    /// the row under the answer, so the answer waits until it settles. At
    /// idle there is no running output to split: opening the boundary would
    /// reopen the late-replay guard and tag the finished turn's rows.
    public func recordOptionalAnswer(_ text: String) {
        guard !steeringRowPersistencePending else {
            deferredHistoryRows.append(.optionalReply(text))
            return
        }
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        flushStreamingPersist()
        let before = session.transcript.messages.count
        let index = session.appendAnswerRow(text: text)
        var dirty: Set<Int> = []
        // Only a live turn has a running message to split; a session parked
        // on a permission or blocking question with no foreground turn has
        // finished its output, like an idle one.
        if session.foregroundTurnActive() || session.transcript.streamingState == .sending {
            dirty = beginOutputBoundary(beforeUserMessageAt: index).dirty
        }
        persistIndices(dirty.union(before...index))
    }

    /// Settle a steering row write: apply the updates it held back, then
    /// record any history row that arrived meanwhile.
    private func endSteeringRowPersistence() {
        steeringRowPersistencePending = false
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false, treatBufferedUpdatesAsPromptOwned: stopped)
        let rows = deferredHistoryRows
        deferredHistoryRows.removeAll()
        for row in rows {
            switch row {
            case .question(let question): recordQuestionAnswer(question)
            case .optionalReply(let text): recordOptionalAnswer(text)
            case .outcomeCard(let card): recordOutcomeCard(card)
            }
        }
    }

    /// Append a system notice and report whether it actually reached the
    /// store, unlike the fire-and-forget `appendAndPersistSystemNotice`.
    /// A caller that holds the only other durable copy — the delegated
    /// message inbox — needs the real answer, because it deletes that copy
    /// on success and would otherwise lose the notice entirely when the
    /// write is rejected by the lease fence or fails in SQLite.
    ///
    /// Deliberately goes through the same fire-and-forget path rather than
    /// writing directly, so the notice keeps its place in the serialized
    /// persistence queue, and reads the outcome from a recorded row id
    /// rather than awaiting a completion: `enqueuePersistence` skips its
    /// completion when the task is cancelled, so a continuation waiting on
    /// it could hang forever.
    ///
    /// The answer has to name THIS row. `persistedMessageCount` is a global
    /// high-water mark that any later index can advance — a queued agent
    /// update committing while this flush awaits, or the streaming path,
    /// which raises it optimistically at enqueue time — so it reports
    /// success for a notice whose own write was rejected by the fence or
    /// failed in SQLite, and the caller then deletes the inbox row that was
    /// the notice's only other copy. `confirmedAwaitedWrites` is
    /// populated solely by `commitPersistedMessageRows`, which runs only on
    /// a confirmed write of this exact row payload, so an unwritten notice
    /// always reports `false` and is retried from the inbox.
    public func appendAndPersistSystemNoticeAwaitingResult(_ text: String) async -> Bool {
        guard holdsLeaseForWrite() else { return false }
        let before = session.transcript.messages.count
        session.appendSystemNotice(text)
        return await awaitingWrite(ofRowAt: session.transcript.messages.count - 1) {
            persistFromIndex(before)
        }
    }

    /// Enqueue a write of the row at `index` through `enqueue` and report
    /// whether a confirmed write stored that row with the payload it holds
    /// NOW. Matching the payload, not just the row id, keeps an earlier write
    /// of the same row — still in flight when the row was mutated — from
    /// confirming this one. Registering happens before any suspension point,
    /// so no commit can slip in between the mutation and the registration.
    private func awaitingWrite(ofRowAt index: Int, enqueue: () -> Void) async -> Bool {
        guard session.transcript.messages.indices.contains(index),
              let payload = try? ACPMessageCodec.encode(messageForPersistence(session.transcript.messages[index]))
        else { return false }
        let token = UUID()
        awaitedWrites[token] = AwaitedWrite(rowID: messageRowID(index), payload: payload)
        defer {
            awaitedWrites[token] = nil
            confirmedAwaitedWrites.remove(token)
        }
        enqueue()
        await flushPersistence()
        return confirmedAwaitedWrites.contains(token)
    }

    /// Append a file-edit card to the session AND persist it.
    public func appendAndPersistFileEdit(_ edit: ACPMessage.FileEdit) {
        let before = session.transcript.messages.count
        session.appendFileEdit(edit)
        persistFromIndex(before)
    }

    /// Append a visual aid and report whether its row reached the store, the
    /// way `appendAndPersistSystemNoticeAwaitingResult` does: `visual_show`
    /// tells the agent the visual is shown only once it would survive a reload.
    ///
    /// Rows are keyed by position, so a failed card never shifts the rows behind it: a shifted
    /// row's old and new positions cannot both be kept consistent in the store if the rewrite fails
    /// too, and a lost message is worse than a ghost card.
    /// - Last row: nothing follows it and its own row was never stored, so it is removed, and the
    ///   agent's retry cannot leave a second card next to a ghost that a reload would lose.
    /// - Rows were appended behind it while its write was in flight: it stays, and its single row is
    ///   written once more. If that lands the card is stored and the call succeeds; if not, the card
    ///   stays in memory unstored (a reload drops it) and the call fails.
    public func appendAndPersistVisualAidAwaitingResult(_ visual: ACPVisualAid) async -> Bool {
        guard holdsLeaseForWrite() else { return false }
        let before = session.transcript.messages.count
        unconfirmedVisualAids[visual.id] = []
        failedFirstWriteVisualAidIDs.remove(visual.id)
        session.appendVisualAid(visual)
        var written = await awaitingWrite(ofRowAt: session.transcript.messages.count - 1) {
            persistFromIndex(before)
        }
        if !written, let index = session.transcript.messages.firstIndex(where: {
            if case .visualAid(let existing) = $0 { return existing.id == visual.id }
            return false
        }) {
            written = await resolveFailedFirstWrite(ofRowAt: index) {
                _ = session.removeVisualAid(id: visual.id)
            }
        }
        if !written { failedFirstWriteVisualAidIDs.insert(visual.id) }
        for waiter in unconfirmedVisualAids.removeValue(forKey: visual.id) ?? [] {
            waiter.resume(returning: written)
        }
        return written
    }

    /// Waits until the visual's first write is resolved and reports whether it was stored, or, once it
    /// is resolved, whether the card is in the transcript and its first write did not fail. An answer must not start earlier: the card
    /// appears in the transcript before that write is confirmed, and if it then fails at the tail the
    /// card is removed, which would also remove the row an already-queued answer had stored.
    public func awaitVisualAidFirstWrite(id visualId: UUID) async -> Bool {
        guard unconfirmedVisualAids[visualId] != nil else {
            return !failedFirstWriteVisualAidIDs.contains(visualId) && session.transcript.visualAid(id: visualId) != nil
        }
        return await withCheckedContinuation { continuation in
            unconfirmedVisualAids[visualId]?.append(continuation)
        }
    }

    /// Replace the visual aid with the same id in place and report whether
    /// that row reached the store. The in-memory change happens before the
    /// first suspension point, so a second answer already sees this one.
    public func replaceAndPersistVisualAidAwaitingResult(_ visual: ACPVisualAid) async -> Bool {
        guard holdsLeaseForWrite(),
              let index = session.transcript.messages.firstIndex(where: {
                  if case .visualAid(let existing) = $0 { return existing.id == visual.id }
                  return false
              })
        else { return false }
        session.transcript.replaceMessage(at: index, with: .visualAid(visual))
        return await awaitingWrite(ofRowAt: index) {
            persistIndices([index])
        }
    }

    /// Record a published artifact Version and report whether its row reached the store. A path
    /// keeps one card per turn: a republish before the next user message replaces that card in
    /// place, keeping its id. The row is always written, even when it already holds this
    /// reference: an earlier write of it may have failed, and only a confirmed write may answer true.
    /// A failed first write of an appended card is handled like a failed visual card.
    public func recordArtifactAwaitingResult(_ reference: ACPArtifactReference) async -> Bool {
        guard holdsLeaseForWrite() else { return false }
        switch ACPArtifactCardPlacement.of(path: reference.path, in: session.transcript.messages) {
        case .replace(let index, let id):
            session.transcript.replaceMessage(at: index, with: .artifact(reference.withID(id)))
            return await awaitingWrite(ofRowAt: index) {
                persistIndices([index])
            }
        case .append:
            let before = session.transcript.messages.count
            session.appendArtifact(reference)
            let index = session.transcript.messages.count - 1
            let written = await awaitingWrite(ofRowAt: index) {
                persistFromIndex(before)
            }
            guard !written else { return true }
            // A republish may have replaced the card (same id) while this write was in flight, and
            // awaits its own write of that row. Only the exact card appended here is ours to clean up.
            guard session.transcript.messages.indices.contains(index),
                  session.transcript.messages[index] == .artifact(reference)
            else { return false }
            return await resolveFailedFirstWrite(ofRowAt: index) {
                session.transcript.messages.remove(at: index)
            }
        }
    }

    /// After an appended card's first write failed. Rows are keyed by position, so a failed card
    /// never shifts the rows behind it. As the last row it was never stored, so `remove` drops it and
    /// the caches stop claiming anything at or after its index; with rows appended behind it, its
    /// single row is written once more. True when that second write lands.
    private func resolveFailedFirstWrite(ofRowAt index: Int, remove: () -> Void) async -> Bool {
        guard index == session.transcript.messages.count - 1 else {
            return await awaitingWrite(ofRowAt: index) {
                persistIndices([index])
            }
        }
        remove()
        // Nothing was stored at or after this index, so the caches must not claim otherwise.
        persistedMessageCount = min(persistedMessageCount, index)
        lastPersistedPayloads = lastPersistedPayloads.filter { $0.key < index }
        return false
    }

    /// Persist the row of a visual aid already changed in the transcript with
    /// the payload it holds now, and report whether that exact payload was
    /// committed. False without the lease, where nothing is written.
    public func persistVisualAidRowAwaitingResult(id visualId: UUID) async -> Bool {
        guard holdsLeaseForWrite(),
              let index = session.transcript.messages.firstIndex(where: {
                  if case .visualAid(let existing) = $0 { return existing.id == visualId }
                  return false
              })
        else { return false }
        return await awaitingWrite(ofRowAt: index) {
            persistIndices([index])
        }
    }
}

extension ACPSessionRunner {
    /// The runner's half of the policy's input. It cannot see `isMirror`, which
    /// the manager fills in, and a runner is never a peer's.
    public func failureActionContext(incidentId: String) -> ACPFailureActionContext {
        let needsAuth = if case .needsAuth = session.setupState { true } else { false }
        return ACPFailureActionContext(
            // Keyed on the prompt this runner holds: the session outlives its runner.
            isRetryTarget: session.retryableFailure?.incidentId == incidentId
                && session.retryableFailure == retryablePrompt?.failure,
            agentReady: session.agentState == .ready && !needsAuth && !stopped && isConnectionCurrent()
                && !backgroundCancellationInProgress && !nativeForkBarrierActive
                && !session.holdsPromptsForDelegatedSelection,
            promptActive: hasRunningPromptWork,
            holdsWriteLease: holdsLeaseForWrite(),
            isMirror: false,
            hasUncertainDelivery: session.queue.contains(where: \.deliveryUncertain) || session.directTurnInFlight,
            isPeer: false,
            hasBackgroundWork: session.activity.backgroundWorking
        )
    }

    /// An explicit click only. Sends the failed prompt again as a new turn under a
    /// new operation key, so a broker cannot replay the failure. It records a new
    /// user row and leaves the queue alone: a held successor stays held.
    @discardableResult
    public func retryFailedPrompt(incidentId: String) -> Bool {
        guard let index = session.transcript.failureIncidentIndex(id: incidentId),
              case .failureIncident(_, let incident) = session.transcript.messages[index],
              ACPFailureActionPolicy.visibleActions(
                rawActions: incident.record.actions, context: failureActionContext(incidentId: incidentId)
              ).contains(.retry),
              let prompt = retryablePrompt
        else { return false }
        clearRetryablePrompt()
        sendNow(
            blocks: prompt.blocks,
            queuedItemId: nil,
            brokerOperationKey: "failure-retry-\(UUID().uuidString)",
            recordUserPrompt: true,
            normalUserTurn: true,
            draft: prompt.draft
        )
        return true
    }

    /// Enters the auth flow the way a JSON-RPC auth error does. Ignored while work
    /// runs, for a click that lands as it starts: the flow stands the runner down,
    /// which kills running children and restores a `.sending` head as plain
    /// pending, so the delivered prompt would go out again on reconnect.
    public func requestSignIn(reason: String) {
        guard !hasRunningPromptWork, !session.activity.backgroundWorking else { return }
        enterAuthRequired(reason: reason)
    }

    /// A `.sending` head counts before `activePromptID` does: its `sendNow` runs
    /// only once its queue write lands.
    private var hasRunningPromptWork: Bool {
        activePromptID != nil || session.transcript.streamingState != .idle || steerInProgress || detachedSteeringTurn
            || session.transcript.hasBlockingUserInput || session.queue.first?.status == .sending
    }

    private func enterAuthRequired(reason: String) {
        session.setupState = .needsAuth(methods: session.authMethods, reason: reason)
        session.agentState = .failed(reason)
        Task { @MainActor in
            await self.onAuthRequired?(self, reason)
        }
    }

    private func clearRetryablePrompt() {
        retryablePrompt = nil
        session.clearRetryableFailure()
    }

    /// True when this runner may write — it still holds the session lease.
    /// When `ownerInstanceId` is nil (tests that construct a runner directly
    /// without a lease), gating is disabled and writes always proceed.
    private func holdsLeaseForWrite() -> Bool {
        canWrite()
    }

    /// Names the first condition that keeps a finished turn from being offered a next-prompt suggestion.
    private func successfulTurnBlocker() -> String? {
        if stopped { return "runner stopped" }
        if !holdsLeaseForWrite() { return "write lease not held" }
        if session.agentState != .ready { return "agent not ready" }
        if activePromptID != nil { return "another prompt is active" }
        if !session.queue.isEmpty { return "queue not empty" }
        if session.transcript.pendingPermission != nil { return "pending permission" }
        if session.transcript.pendingQuestion != nil { return "pending question" }
        if session.transcript.pendingPlan != nil { return "pending plan" }
        if session.transcript.hasBlockingUserInput { return "pending user input" }
        if steerInProgress { return "steer in progress" }
        if nativeForkBarrierActive { return "native fork barrier" }
        return nil
    }

    private func discardPendingSuccessfulTurn(_ reason: String) {
        if let turn = pendingCompletedOutputBoundary?.successfulTurn {
            nextPromptLogger.notice("prompt \(turn.promptID) discarded: \(reason, privacy: .public)")
        }
        pendingCompletedOutputBoundary?.successfulTurn = nil
    }

    /// Cached authority is enough for in-memory updates and persistence fences,
    /// but RPCs and process/file side effects must confirm the token against
    /// SQLite immediately before they run.
    private func hasConfirmedLeaseForSideEffect() async -> Bool {
        guard holdsLeaseForWrite() else { return false }
        return await validateLease()
    }

    private func shouldBatchStreamingPersist(
        for update: ACPSessionUpdate,
        isPromptOwnedBufferedUpdate: Bool,
        hasUnderLeaseBufferedStreamingWrites: Bool
    ) -> Bool {
        guard activePromptID != nil
            || isPromptOwnedBufferedUpdate
            || hasUnderLeaseBufferedStreamingWrites
        else { return false }
        switch session.transcript.streamingState {
        case .sending, .streaming:
            break
        case .idle, .awaitingPermission, .awaitingInput:
            return false
        }
        switch update {
        case .agentMessageChunk, .agentThoughtChunk, .toolCallUpdate, .compactionSummaryChunk:
            return true
        case .userMessageChunk, .toolCall, .compactionUpdate,
             .plan, .availableModelsUpdate,
             .currentModeUpdate, .currentModelUpdate, .sessionInfoUpdate,
             .sessionConfigOptionsUpdate, .availableCommandsUpdate,
             .usageUpdate, .notice, .subagentSpawned, .subagentStateUpdate, .asyncTask, .cursorUpdate, .cursorCleared, .unknown,
             .planUpdate, .planRemoved:
            return false
        }
    }

    private func scheduleStreamingPersist(
        _ indices: Set<Int>,
        mayCapturePersistedBases: Bool = true,
        durableConsumptionAcknowledgement: ACPDurableConsumptionAcknowledgement? = nil
    ) {
        guard !indices.isEmpty else {
            durableConsumptionAcknowledgement?()
            return
        }
        // Per-chunk work is intentionally cheap: record the dirty indices and
        // arm the debounce. Encoding the (growing) message and reading its
        // stored payload happen once per debounce window in the flush, not
        // once per streamed chunk.
        //
        // One exception: an already-persisted row this runner has not written
        // yet (loaded from disk, or trimmed from the cache) has no compare-and-
        // swap base. Capture its stored payload NOW — the caller reaches here
        // only after confirming we hold the lease, so this reads our own view,
        // not a future owner's. Deferring to the stand-down freeze would be too
        // late (the row could hold a new owner's payload by then), and skipping
        // it would silently drop a legitimate under-lease update. This reads at
        // most once per such row, never on the hot streaming-tail path (a new
        // trailing row is not yet persisted, so it is written, not read).
        if mayCapturePersistedBases {
            for i in indices {
                capturePersistedBaseIfNeeded(at: i)
            }
        }
        pendingStreamingPersistIndices.formUnion(indices)
        if let durableConsumptionAcknowledgement {
            pendingStreamingPersistAcknowledgements.append(durableConsumptionAcknowledgement)
        }
        for index in indices {
            pendingStreamingPersistRevisions[index, default: 0] += 1
        }
        guard streamingPersistTask == nil else { return }
        streamingPersistTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.streamingPersistDebounceNanos)
            guard !Task.isCancelled else { return }
            self.flushStreamingPersist()
        }
    }

    private func capturePersistedBaseIfNeeded(at index: Int) {
        guard index < persistedMessageCount,
              lastPersistedPayloads[index] == nil,
              !capturingPersistedBaseIndices.contains(index),
              let fence = leaseFenceProvider()
        else { return }
        capturingPersistedBaseIndices.insert(index)
        let id = messageRowID(index)
        enqueuePersistence({ persistence in
            try await persistence.loadMessagePayload(id: id, fence: fence)
        }, completion: { [weak self] payload in
            guard let self else { return }
            self.capturingPersistedBaseIndices.remove(index)
            guard let payload = payload ?? nil else { return }
            self.lastPersistedPayloads[index] = payload
            if self.streamingLeaseLost {
                self.freezeStreamingPersistSnapshots()
                self.persistStreamingPersistSnapshots()
            }
        })
    }

    private func flushStreamingPersist() {
        flushStreamingPersist(requiresLease: true)
    }

    /// Clear streaming-persist buffer state carried over from a prior stream.
    /// A taken-over stream leaves frozen snapshots and a set latch behind; if
    /// this runner later reacquires the lease and sends a fresh prompt, those
    /// stale rows must not resurrect.
    private func resetStreamingPersistBuffer() {
        guard streamingLeaseLost else { return }
        streamingLeaseLost = false
        pendingStreamingPersistIndices.removeAll()
        pendingStreamingPersistRevisions.removeAll()
        streamingPersistInFlightIndices.removeAll()
        pendingStreamingPersistSnapshots.removeAll()
        pendingStreamingPersistAcknowledgements.removeAll()
    }

    /// Bound the compare-and-swap base cache to the recent tail so it can't
    /// grow without limit over a long session.
    private func trimLastPersistedPayloads() {
        let keepFrom = persistedMessageCount - Self.lastPersistedPayloadsWindow
        guard keepFrom > 0, lastPersistedPayloads.count > Self.lastPersistedPayloadsWindow else { return }
        lastPersistedPayloads = lastPersistedPayloads.filter { $0.key >= keepFrom }
    }

    private func flushStreamingPersistOnStop() {
        // During takeover, the lease row may already point at the new owner
        // by the time stand-down stops this runner. Flush once so the debounce
        // buffer is not the only copy of the tail chunks.
        flushStreamingPersist(requiresLease: false)
    }

    /// Flush the buffered streaming rows.
    ///
    /// - If a takeover was already detected mid-stream, only the frozen
    ///   snapshots are safe to write, and only via compare-and-swap.
    /// - Otherwise the live transcript is authoritative: try a lease-gated
    ///   write. If that reveals the lease has since moved, freeze the buffered
    ///   rows so a later stand-down can CAS-write them; when this *is* the
    ///   stand-down flush (`requiresLease == false`), CAS-write them now.
    private func flushStreamingPersist(requiresLease: Bool) {
        streamingPersistTask?.cancel()
        streamingPersistTask = nil
        if streamingLeaseLost {
            persistStreamingPersistSnapshots()
            return
        }
        let indices = pendingStreamingPersistIndices.subtracting(streamingPersistInFlightIndices)
        guard !indices.isEmpty else { return }
        let revisions = Dictionary(uniqueKeysWithValues: indices.map {
            ($0, pendingStreamingPersistRevisions[$0, default: 0])
        })
        let acknowledgements = pendingStreamingPersistAcknowledgements
        pendingStreamingPersistAcknowledgements.removeAll(keepingCapacity: true)
        streamingPersistInFlightIndices.formUnion(indices)
        // This flush's own completion is not part of any subagent lifecycle
        // batch — an unrelated earlier failure must not report a spurious
        // `false` here, which would be misread below as the write lease
        // having moved and stop scheduling the rest of this prompt's output.
        if persistIndices(
            indices, requiresLease: true, participatesInLifecycleBatch: false,
            completion: { [weak self] succeeded in
                guard let self else { return }
                self.streamingPersistInFlightIndices.subtract(indices)
                if succeeded {
                    for acknowledgement in acknowledgements {
                        acknowledgement()
                    }
                    for index in indices where self.pendingStreamingPersistRevisions[index] == revisions[index] {
                        self.pendingStreamingPersistIndices.remove(index)
                        self.pendingStreamingPersistRevisions.removeValue(forKey: index)
                    }
                    if !self.pendingStreamingPersistIndices.isEmpty, !self.streamingLeaseLost {
                        self.flushStreamingPersist()
                    }
                    return
                }
                self.freezeStreamingPersistSnapshots()
                self.streamingLeaseLost = true
                self.persistStreamingPersistSnapshots()
            }
        ) {
            return
        }
        streamingPersistInFlightIndices.subtract(indices)
        // The lease moved between the last chunk and this flush. Freeze the
        // buffered rows' current state — every chunk so far arrived while we
        // held the lease — for the stand-down CAS write.
        freezeStreamingPersistSnapshots()
        streamingLeaseLost = true
        persistStreamingPersistSnapshots()
    }

    /// Encode the buffered streaming rows from the live transcript into
    /// compare-and-swap snapshots. Called exactly once, at the moment a
    /// takeover is detected, so the payloads capture the last transcript
    /// state produced while we still held the lease.
    private func freezeStreamingPersistSnapshots() {
        let messages = session.transcript.messages
        for i in pendingStreamingPersistIndices {
            guard i >= 0, i < messages.count else { continue }
            let message = messageForPersistence(messages[i])
            guard let payload = try? ACPMessageCodec.encode(message) else { continue }
            let basePayload: Data?
            // A row may have been created by an earlier queued persistence
            // operation even when `persistedMessageCount` has not caught up.
            // Only a payload captured under our token may authorize a CAS
            // update after takeover; otherwise this remains insert-only.
            if let base = lastPersistedPayloads[i] {
                basePayload = base
            } else if i < persistedMessageCount {
                // Never read a missing base after takeover: that could capture
                // the new owner's payload and make a stale CAS destructive.
                continue
            } else {
                basePayload = nil
            }
            pendingStreamingPersistSnapshots[i] = .init(kind: message.kind, payload: payload, basePayload: basePayload)
        }
    }

    private func persistStreamingPersistSnapshots() {
        guard !pendingStreamingPersistSnapshots.isEmpty else { return }
        let snapshots = pendingStreamingPersistSnapshots
        for i in snapshots.keys.sorted() {
            guard let snapshot = snapshots[i] else { continue }
            let id = messageRowID(i)
            // Both writes below are best-effort salvage attempts that can
            // legitimately lose the race — a CAS whose base payload no
            // longer matches, or an insert onto a row the new owner already
            // wrote. onMessageActivity must only fire once the completion
            // confirms the write actually landed; onPersist keeps firing
            // unconditionally, matching its established cross-process/lease
            // notification contract.
            if let basePayload = snapshot.basePayload {
                let payload = snapshot.payload
                let sid = sessionId
                enqueuePersistence({ persistence in
                    try await persistence.compareAndSwapMessagePayload(
                        id: id,
                        sessionId: sid,
                        payload: payload,
                        expectedPayload: basePayload
                    )
                }, completion: { [weak self] succeeded in
                    if succeeded == true {
                        self?.onMessageActivity?()
                    }
                })
            } else {
                let row = ACPStoredMessage(
                    id: id,
                    sessionId: sessionId,
                    kind: snapshot.kind,
                    seq: Int64(i),
                    payload: snapshot.payload,
                    createdAt: createdAt(forMessageAt: i)
                )
                enqueuePersistence({ persistence in
                    try await persistence.insertMessageIfMissing(row)
                }, completion: { [weak self] inserted in
                    if inserted == true {
                        self?.onMessageActivity?()
                    }
                })
                persistedMessageCount = max(persistedMessageCount, i + 1)
            }
            lastPersistedPayloads[i] = snapshot.payload
            pendingStreamingPersistIndices.remove(i)
            pendingStreamingPersistRevisions.removeValue(forKey: i)
            pendingStreamingPersistSnapshots.removeValue(forKey: i)
        }
        trimLastPersistedPayloads()
        onPersist?()
    }

    /// Persist the specific message rows touched by an `apply()` call.
    /// Use this instead of `persistFromIndex` when the caller can name
    /// exactly which indices changed — a plan or tool-call update may
    /// mutate a row anywhere in the transcript, not just the trailing
    /// one, so the count-delta heuristic in `persistFromIndex` would
    /// write back the wrong row.
    @discardableResult
    public func persistIndices(
        _ indices: Set<Int>,
        requiresLease: Bool = true,
        participatesInLifecycleBatch: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        streamingPersistTask?.cancel()
        streamingPersistTask = nil
        guard !requiresLease || holdsLeaseForWrite() else { return false }
        guard !indices.isEmpty else {
            completion?(true)
            return true
        }
        let messages = session.transcript.messages
        var rows: [ACPStoredMessage] = []
        for i in indices.sorted() {
            guard i >= 0, i < messages.count else { continue }
            let m = messageForPersistence(messages[i])
            guard let payload = try? ACPMessageCodec.encode(m) else { continue }
            let id = messageRowID(i)
            rows.append(ACPStoredMessage(
                id: id,
                sessionId: sessionId,
                kind: m.kind,
                seq: Int64(i),
                payload: payload,
                createdAt: createdAt(forMessageAt: i)
            ))
        }
        let fence = requiresLease ? leaseFenceProvider() : nil
        if !rows.isEmpty {
            let messageRows = rows
            enqueuePersistence({ persistence in
                try await persistence.persistMessages(messageRows, fence: fence)
            }, completion: { [weak self] persisted in
                guard let self else { return }
                // This write's own bookkeeping — what Alas now believes is
                // actually on disk — reflects ONLY this write's own outcome,
                // regardless of any other write's combined `succeeded` below.
                if persisted == true {
                    self.commitPersistedMessageRows(messageRows)
                }
                // `lastQueuedPersistenceSucceeded` combining exists to
                // couple an OpenCode-normalized dual-write batch (a spawn
                // with no ack of its own, followed by a trailing update
                // that carries the real one) — live or replayed. A caller
                // whose write has nothing to do with that batch, like
                // `flushStreamingPersist`'s own non-durable completion on
                // every streaming flush, opts out via
                // `participatesInLifecycleBatch: false`: an unrelated
                // EARLIER batch's transient failure must not make THIS
                // write's own success report back as `false`, which
                // `flushStreamingPersist` reads as its write lease having
                // moved and stops scheduling further output.
                guard participatesInLifecycleBatch else {
                    completion?(persisted == true)
                    return
                }
                // See the matching comment in `persistSubagentIndices`:
                // combine with the preceding write's outcome rather than
                // record only this one, so a batch's earlier failure isn't
                // erased by a later write's own success — but reset once a
                // write that carries the caller's own completion concludes
                // (the batch's acknowledgement boundary), so a transient
                // failure can't block every later, unrelated batch forever.
                let succeeded = persisted == true && self.lastQueuedPersistenceSucceeded
                self.lastQueuedPersistenceSucceeded = completion == nil ? succeeded : true
                completion?(succeeded)
            })
        } else {
            completion?(true)
        }
        return true
    }

    private func messageForPersistence(_ message: ACPMessage) -> ACPMessage {
        message
    }

    package func createdAt(forMessageAt index: Int) -> Int64 {
        Int64(session.transcript.createdAt(forMessageAt: index)?.timeIntervalSince1970
            ?? Date().timeIntervalSince1970)
    }

    /// The store's row id for the message at `index`. Single source of truth:
    /// `awaitedWrites` matches on this, so a divergence between how a
    /// row is written and how its write is confirmed would silently report
    /// every awaited write as unwritten.
    private func messageRowID(_ index: Int) -> String {
        "msg-\(sessionId)-\(index)"
    }

    private func commitPersistedMessageRows(_ rows: [ACPStoredMessage]) {
        for row in rows {
            let index = Int(row.seq)
            persistedMessageCount = max(persistedMessageCount, index + 1)
            lastPersistedPayloads[index] = row.payload
            for (token, awaited) in awaitedWrites where awaited.rowID == row.id && awaited.payload == row.payload {
                confirmedAwaitedWrites.insert(token)
            }
        }
        trimLastPersistedPayloads()
        onPersist?()
        onMessageActivity?()
    }

    /// The path to read for a plan review, nil unless the negotiated payload
    /// is well formed and names this review's own inline plan text: the
    /// agent chooses the path, and only a file the card would offer is read.
    private func planReviewFilePath(_ params: ACPPermissionRequestParams) -> String? {
        guard params.toolCall.isPlanReview, session.planFile != nil,
              let payload = ACPPlanFilePayload.from(metadata: params.toolCall.metadata), payload.isWellFormed,
              let path = payload.path,
              let text = ACPPlanReviewPresentation.planText(params),
              payload.sha256 == ACPPlanReviewPresentation.sha256Hex(text)
        else { return nil }
        return path
    }

    /// Reads the plan file a parked plan review names, at exactly its
    /// payload path, and records the outcome only while that review is still
    /// the one parked.
    private func refreshPlanReviewFile(id: JSONRPCID, toolCallId: String, path: String, generation: Int) async {
        let result = await planFileReader.read(path: path, host: effectiveRemoteHost())
        guard generation == planFileReadGeneration, policy.pendingPermissionRequestID == id,
              session.transcript.pendingPermission?.params.toolCall.toolCallId == toolCallId
        else { return }
        session.planReviewFiles[toolCallId] = result
    }

    private func effectiveRemoteHost() -> String? {
        remoteHost ?? (usesRemoteHostRegistry ? RemoteHostRegistry.shared.host(forPath: worktreePath) : nil)
    }

    /// Persist messages from the apply() boundary. Three cases:
    ///   1. apply() appended N >= 1 new messages: persist them as new rows.
    ///   2. apply() mutated the trailing message in place (chunk-merge,
    ///      tool-call update, plan update): persist that trailing row.
    ///   3. apply() did nothing (e.g. availableModelsUpdate): nothing to do.
    ///
    /// `from` is the message count CAPTURED BEFORE apply(); compare it
    /// against the current count to figure out which case we're in. The
    /// previous version dropped case 2 silently — chunk-merged agent
    /// text was visible in memory but never written, so reopening a
    /// session lost most of the conversation.
    public func persistFromIndex(_ from: Int) {
        flushStreamingPersist()
        guard holdsLeaseForWrite() else { return }
        let messages = session.transcript.messages
        guard messages.count > 0 else { return }

        let lowerBound: Int
        if from < messages.count {
            // New messages appended (possibly with the trailing one
            // also mutated as a side effect of the same apply()).
            lowerBound = from
        } else if from == messages.count {
            // No new entries — the trailing one was mutated. Re-persist it.
            lowerBound = messages.count - 1
        } else {
            return
        }

        var rows: [ACPStoredMessage] = []
        for i in lowerBound..<messages.count {
            let m = messages[i]
            guard let payload = try? ACPMessageCodec.encode(m) else { continue }
            let id = messageRowID(i)
            rows.append(ACPStoredMessage(
                id: id,
                sessionId: sessionId,
                kind: m.kind,
                seq: Int64(i),
                payload: payload,
                createdAt: createdAt(forMessageAt: i)
            ))
        }
        let fence = leaseFenceProvider()
        if !rows.isEmpty {
            let messageRows = rows
            enqueuePersistence({ persistence in
                try await persistence.persistMessages(messageRows, fence: fence)
            }, completion: { [weak self] persisted in
                guard let self, persisted == true else { return }
                self.commitPersistedMessageRows(messageRows)
            })
        }
    }
}

extension ACPSessionRunner {
    /// Reconcile only after a successful attach. A disconnected socket alone
    /// does not establish that the adapter, or any process it started, died.
    public func reconcileBackgroundTasks(adapterSurvived: Bool, previousTaskIds: Set<String>) async {
        guard isConnectionCurrent(), holdsLeaseForWrite() else { return }
        // The attach response can arrive before updatesTask has dequeued its
        // replay. Drain the captured client watermark before deciding which
        // tasks the replacement adapter failed to reannounce.
        let updateWatermark = connection.client.yieldedUpdateCount
        flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        while appliedUpdateCount < updateWatermark {
            guard !stopped, !Task.isCancelled, isConnectionCurrent(), holdsLeaseForWrite(),
                  session.agentState != .disconnected else { return }
            await Task.yield()
            flushPendingIncomingUpdates(flushQueueWhenBoundaryReady: false)
        }
        guard !stopped, !Task.isCancelled, isConnectionCurrent(), holdsLeaseForWrite() else { return }
        var dirty: Set<Int> = []
        if !adapterSurvived {
            for var task in session.backgroundTasks where previousTaskIds.contains(task.id)
                && !observedBackgroundTaskIds.contains(task.id) && task.isActive {
                task.loseObservation()
                dirty.formUnion(session.saveBackgroundTask(task))
            }
            // Children of the replaced adapter died with it. One persisted as
            // running, or resurrected by replay, would otherwise keep the
            // session's background work open forever.
            dirty.formUnion(session.markSubagentsDisconnected())
        }
        // Recover both pending completions and obsolete loss wakes after a
        // crash between the task snapshot write and its queue update.
        let wakeTasks = session.backgroundTasks.filter { $0.needsWake || ($0.isActive && $0.wakeId != nil) }
        for task in wakeTasks {
            if let index = session.transcript.toolCallIndex(toolCallId: task.id) { dirty.insert(index) }
        }
        let wakeIds = Set(wakeTasks.compactMap(\.wakeId))
        persistIndices(dirty, completion: { [weak self] persisted in
            if persisted { self?.enqueuePendingBackgroundWakes(persistedWakeIds: wakeIds) }
        })
    }

    private func enqueuePendingBackgroundWakes(persistedWakeIds: Set<UUID>) {
        guard isConnectionCurrent(), !stopped, !suppressingLoadReplay, holdsLeaseForWrite() else { return }
        let reobservedTaskIds = Set(session.backgroundTasks.filter { task in
            task.isActive && task.wakeId.map { persistedWakeIds.contains($0) } == true
        }.map(\.id))
        let queueChanged = retireReobservedBackgroundWakes(taskIds: reobservedTaskIds)
        let pending = pendingBackgroundWakeTasks(persistedWakeIds: persistedWakeIds)
        guard !pending.isEmpty || queueChanged else { return }
        for task in pending {
            enqueueBackgroundWake(for: task)
        }
        persistQueue(completion: { [weak self] persisted in
            guard let self, self.isConnectionCurrent() else { return }
            if persisted {
                self.flushQueueIfIdle()
            } else {
                self.markBackgroundWakeEnqueueFailed(tasks: pending)
            }
        })
    }

    private func retireReobservedBackgroundWakes(taskIds: Set<String>) -> Bool {
        var changed = false
        for index in Array(session.queue.indices.reversed()) where session.queue[index].canBatchBackgroundTaskWake {
            guard session.queue[index].backgroundTaskWakes.contains(where: {
                taskIds.contains($0.taskId)
            }) else { continue }
            var item = session.queue[index]
            guard item.removeBackgroundTaskWakes(taskIds: taskIds) else { continue }
            changed = true
            if item.backgroundTaskWakes.isEmpty {
                session.queue.remove(at: index)
            } else {
                session.queue[index] = item
            }
        }
        return changed
    }

    private func pendingBackgroundWakeTasks(persistedWakeIds: Set<UUID>) -> [ACPBackgroundTask] {
        session.backgroundTasks.filter { task in
            guard task.needsWake, let id = task.wakeId, persistedWakeIds.contains(id) else { return false }
            guard let item = session.queue.first(where: {
                $0.containsBackgroundTaskWake(taskId: task.id, wakeId: id)
            }) else { return true }
            return item.canBatchBackgroundTaskWake
        }
    }

    private func enqueueBackgroundWake(for task: ACPBackgroundTask) {
        guard let id = task.wakeId else { return }
        let block = ACPContentBlock.text(task.wakeText)
        if let index = session.queue.firstIndex(where: {
            $0.containsBackgroundTaskWake(taskId: task.id, wakeId: id)
        }) {
            _ = session.queue[index].upsertBackgroundTaskWake(
                taskId: task.id, wakeId: id, block: block)
            return
        }
        removeUndispatchedBackgroundWakes(taskId: task.id)
        let insertAt = session.queue.firstIndex {
            $0.status == .pending && ($0.scheduledAt != nil || $0.isHeld(by: session.usageLimit))
        } ?? session.queue.endIndex
        if insertAt > session.queue.startIndex,
           session.queue[insertAt - 1].canBatchBackgroundTaskWake {
            _ = session.queue[insertAt - 1].upsertBackgroundTaskWake(
                taskId: task.id, wakeId: id, block: block)
        } else {
            session.queue.insert(.init(id: id, blocks: [block],
                backgroundTaskWake: task.id, transcriptRecorded: true), at: insertAt)
        }
    }

    private func removeUndispatchedBackgroundWakes(taskId: String) {
        for index in Array(session.queue.indices.reversed())
            where session.queue[index].canBatchBackgroundTaskWake
                && session.queue[index].backgroundTaskWakes.contains(where: { $0.taskId == taskId }) {
            var item = session.queue[index]
            _ = item.removeBackgroundTaskWakes(taskIds: [taskId])
            if item.backgroundTaskWakes.isEmpty {
                session.queue.remove(at: index)
            } else {
                session.queue[index] = item
            }
        }
    }

    private func markBackgroundWakeEnqueueFailed(tasks: [ACPBackgroundTask]) {
        for task in tasks {
            guard let wakeId = task.wakeId,
                  let index = session.queue.firstIndex(where: {
                      $0.containsBackgroundTaskWake(taskId: task.id, wakeId: wakeId)
                  }) else { continue }
            session.queue[index].lastError =
                "Could not save background work notification; retry to deliver it."
        }
    }

    private func markBackgroundWakesDelivered(for item: QueuedPrompt) -> Set<Int> {
        var rows: Set<Int> = []
        for wake in item.backgroundTaskWakes {
            guard var task = session.backgroundTasks.first(where: { $0.id == wake.taskId }) else { continue }
            if task.wakeId == wake.wakeId, !task.wakeDelivered {
                task.wakeDelivered = true
                rows.formUnion(session.saveBackgroundTask(task))
            } else if let index = session.transcript.toolCallIndex(toolCallId: task.id) {
                // Confirming an older snapshot must preserve newer task facts,
                // including when their earlier write failed.
                rows.insert(index)
            }
        }
        return rows
    }

    private func restoreBackgroundWakesAfterFailedConfirmation(_ item: QueuedPrompt) -> Set<Int> {
        var restoredRows: Set<Int> = []
        for wake in item.backgroundTaskWakes {
            guard var task = session.backgroundTasks.first(where: {
                $0.id == wake.taskId && $0.wakeId == wake.wakeId
            }) else { continue }
            task.wakeDelivered = false
            restoredRows.formUnion(session.saveBackgroundTask(task))
        }
        return restoredRows
    }

    private func removeConfirmedBackgroundWake(_ item: QueuedPrompt) {
        session.queue.removeAll {
            $0.id == item.id && $0.brokerOperationAttempt == item.brokerOperationAttempt
        }
    }

    private func persistBackgroundWakeAndQueue(
        rows: Set<Int>, consuming item: QueuedPrompt, deliveredForkContext: Bool = false,
        acknowledging acknowledgement: ACPDurableConsumptionAcknowledgement? = nil
    ) {
        guard holdsLeaseForWrite() else { return }
        if let acknowledgement {
            backgroundWakeAcknowledgements[item.id, default: []].append(acknowledgement)
        }
        guard backgroundWakeConfirmations[item.id] == nil else { return }
        backgroundWakeConfirmations[item.id] = item.brokerOperationAttempt
        let messages = rows.sorted().compactMap { index -> ACPStoredMessage? in
            guard let payload = try? ACPMessageCodec.encode(session.transcript.messages[index]) else { return nil }
            return .init(id: messageRowID(index), sessionId: self.sessionId,
                kind: session.transcript.messages[index].kind, seq: Int64(index),
                payload: payload, createdAt: createdAt(forMessageAt: index))
        }
        let queueSnapshot = queueSnapshotForPersistence(consuming: item)
        let sessionId = sessionId
        let fence = leaseFenceProvider()
        session.pendingQueuePersistenceCount += 1
        enqueuePersistence({ persistence in
            let items = await queueSnapshot()
            return try await persistence.persistBackgroundWakeAndQueue(
                sessionId: sessionId, messages: messages, items: items,
                deliveredForkContext: deliveredForkContext, fence: fence)
        }, completion: { persisted in
            defer { self.backgroundWakeConfirmations.removeValue(forKey: item.id) }
            let acknowledgements = self.backgroundWakeAcknowledgements.removeValue(forKey: item.id) ?? []
            self.session.pendingQueuePersistenceCount -= 1
            if persisted == true {
                self.commitPersistedMessageRows(messages)
                // Committed delivery survives teardown; a newer retry under
                // the same wake ID still owns its separate attempt.
                self.removeConfirmedBackgroundWake(item)
                acknowledgements.forEach { $0() }
                guard self.isConnectionCurrent(), !self.stopped else { return }
                self.onPromptWorkChanged?()
                if !self.sendPendingQueueForceSendsAfterPersistence() { self.flushQueueIfIdle() }
            } else {
                guard let index = self.session.queue.firstIndex(where: {
                    $0.id == item.id && $0.brokerOperationAttempt == item.brokerOperationAttempt
                }) else { return }
                self.session.queue[index].status = .pending
                self.session.queue[index].lastError =
                    "Could not save background work delivery confirmation. Retry may repeat the notification."
                self.session.queue[index].deliveryUncertain = true
                let restoredRows = self.restoreBackgroundWakesAfterFailedConfirmation(item)
                if deliveredForkContext, var fork = self.session.forkRecord {
                    fork.contextDeliveryPending = true
                    self.session.forkRecord = fork
                }
                guard self.isConnectionCurrent(), !self.stopped, self.holdsLeaseForWrite() else { return }
                self.persistIndices(restoredRows)
                self.persistQueue(completion: { _ in self.onPromptWorkChanged?() })
            }
        })
    }

    /// Fetched on demand when the context popover opens. Mid-turn it asks for
    /// the local `summary` estimate: Claude serializes SDK control requests, so
    /// the slower `full` count would delay an interrupt sent meanwhile.
    public func contextBreakdown() async -> ACPContextBreakdown? {
        guard isConnectionCurrent(), session.supportsContextBreakdown else { return nil }
        let detail = session.transcript.streamingState == .idle ? "full" : "summary"
        return try? await connection.contextBreakdown(
            sessionId: session.remoteSessionId ?? sessionId, detail: detail)
    }

    @discardableResult
    public func stopBackgroundTask(id: String) async -> Bool {
        guard isConnectionCurrent(), session.backgroundTaskStopSupported,
              let task = session.backgroundTasks.first(where: { $0.id == id }),
              task.isActive, task.canStop, !backgroundStopRequests.contains(id) else { return false }
        backgroundStopRequests.insert(id)
        defer { backgroundStopRequests.remove(id) }
        guard await hasConfirmedLeaseForSideEffect(), isConnectionCurrent() else { return false }
        var reachedAgent = false
        let errorMessage: String?
        do {
            // Both adapters keep the control runtime on the ROOT session even
            // when a notification is routed to a native child transcript.
            let stopped = try await connection.stopBackgroundTask(
                sessionId: session.remoteSessionId ?? sessionId, asyncTaskId: task.asyncTaskId)
            reachedAgent = true
            errorMessage = stopped ? nil : "The adapter did not stop this task."
            guard isConnectionCurrent(), holdsLeaseForWrite() else { return reachedAgent }
            if stopped, var current = session.backgroundTasks.first(where: { $0.id == id }), current.isActive {
                current.merge(.init(sessionUpdate: "async_task_state_update", asyncTaskId: current.asyncTaskId,
                    state: "stopped"), wakeOnCompletion: false)
                persistIndices(session.saveBackgroundTask(current))
                // The cycle ends here; its own stopped notice, applied later, finds it inactive and reports nothing.
                if current.ownerSessionId == (session.remoteSessionId ?? sessionId) {
                    noteAutonomousCycle(identity: id, wasKnown: true, wasActive: true)
                }
            }
        } catch {
            errorMessage = "Could not stop task: \(error.localizedDescription)"
        }
        guard isConnectionCurrent(), holdsLeaseForWrite(),
              var current = session.backgroundTasks.first(where: { $0.id == id }),
              current.isActive else { return reachedAgent }
        current.stopError = errorMessage
        persistIndices(session.saveBackgroundTask(current))
        return reachedAgent
    }
}
