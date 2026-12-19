import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasACP

private let sessionFailureLogger = Logger(subsystem: "io.nlopez.alas", category: "acp-session-failure")
private let fileChangeReportLogger = Logger(subsystem: "io.nlopez.alas", category: "acp-file-change-report")

/// Narrow observable holder for the rapidly-mutating composer draft.
/// Keystrokes update this object instead of `ACPSession` so the transcript
/// pane is not invalidated while the user types in long sessions.
@MainActor
public final class ACPComposerState: ChangeTracking {
    nonisolated(unsafe) public let willChange = ChangeSignal<Void>()
    public var onNextPromptActivity: (() -> Void)?
    public private(set) var draft: ACPComposerDraft = .empty
    public private(set) var revision: Int = 0

    public func replaceDraft(_ draft: ACPComposerDraft) {
        onNextPromptActivity?()
        willChange.send()
        self.draft = draft
        revision += 1
    }

    public init() {}
}

@MainActor
public final class ACPSession: ChangeTracking, Identifiable {
    nonisolated(unsafe) public let willChange = ChangeSignal<Void>()
    public typealias ID = String

    nonisolated public let id: ID
    nonisolated public let incarnation = UUID()
    /// Synchronous runtime invalidation, independent of persistence and UI observation.
    public let nextPromptActivity = ChangeSignal<Void>()
    /// Presentation-only visibility changes suspend suggestions without consuming their turn.
    public let nextPromptVisibilityChanged = ChangeSignal<Bool>()
    public let nextPromptTeardown = ChangeSignal<Void>()
    /// Manager work may await before it reaches the runner or queue.
    public var nextPromptWorkCount = 0 { willSet { nextPromptActivity.send() } }
    public var hasPendingDelegatedMessages = false { willSet { nextPromptActivity.send() } }
    /// Runner replacements share this counter while this session object lives.
    /// A consumed turn ID must not be reused after reconnect.
    public private(set) var nextPromptID = 0
    /// Only newly queued ordinary user turns can publish a completion event.
    /// Restored queue rows have no runtime origin, so they stay ineligible.
    public var normalQueuedTurnIDs: Set<UUID> = []
    /// The user row recorded on a queued attempt survives a failed RPC retry.
    public var normalQueuedTurnUserMessageIDs: [UUID: UUID] = [:]
    /// Unsent visual-aid answers by visual id. See `visualAidForm(for:)`.
    private var visualAidForms: [UUID: ACPUserInputFormState] = [:]
    private var visualAidSendStatuses: [UUID: ACPVisualAidSendStatus] = [:]

    public func allocatePromptID() -> Int {
        nextPromptActivity.send()
        defer { nextPromptID += 1 }
        return nextPromptID
    }
    nonisolated public let runtimeKind: ACPSessionRuntimeKind
    nonisolated public let agentId: String
    nonisolated public let worktreeId: String
    /// Where this session's attachments are staged. Staging and send share it,
    /// because send only embeds a PDF found directly in here.
    nonisolated public var attachmentsDirectory: URL { Paths.acpAttachmentsDir(forWorktreeId: worktreeId) }
    /// The durable owner of this session. `worktreeId` remains the historical
    /// compatibility field used by the SQLite schema and wire protocol.
    nonisolated public let owner: SessionOwnerID
    nonisolated public let createdAt: Date
    nonisolated public let restoredFromPersistence: Bool
    public private(set) var v2Projection: ACPV2SessionProjection.State?
    private(set) var v2ProjectionEpoch: UUID?
    private var legacyProjectors: Set<UUID> = []

    func validateFreshV2ProjectionDestination() throws {
        guard v2ProjectionEpoch == nil, legacyProjectors.isEmpty, transcript.messages.isEmpty else { throw ACPV2SessionProjection.Failure.invalidDestination }
    }

    func reserveV2Projection(epoch: UUID) throws {
        guard v2ProjectionEpoch == nil, legacyProjectors.isEmpty else { throw ACPV2SessionProjection.Failure.invalidDestination }
        v2ProjectionEpoch = epoch
    }

    func storeV2Projection(_ value: ACPV2SessionProjection.State, authorize: () -> Bool) -> Bool {
        guard authorize() else { return false }
        willChange.send()
        guard authorize() else { return false }
        v2Projection = value
        return true
    }

    func releaseV2Projection(epoch: UUID) {
        guard v2ProjectionEpoch == epoch else { return }
        v2ProjectionEpoch = nil
        willChange.send()
        // An observer can install a successor while the old reservation is
        // released. Never overwrite its display state on return.
        guard v2ProjectionEpoch == nil, v2Projection?.epoch == epoch else { return }
        v2Projection?.isObserving = false
        v2Projection?.foreground = .unknown
    }

    func reserveLegacyProjection(epoch: UUID) -> Bool {
        guard v2ProjectionEpoch == nil else { return false }
        legacyProjectors.insert(epoch)
        return true
    }

    func releaseLegacyProjection(epoch: UUID) { legacyProjectors.remove(epoch) }

    public let transcript = ACPTranscript()
    public let composer = ACPComposerState()
    public let terminalHost: ACPTerminalHost = ACPTerminalHost(sessionCwd: "/", sessionEnv: [:])

    @Tracked public var title: String
    @Tracked public var titleSource: ACPSessionTitleSource
    public private(set) var origin: ACPSessionOrigin
    @Tracked public var availableModels: [ACPModelInfo] = []
    @Tracked public var availableModes: [ACPModeInfo] = []
    @Tracked public var availableConfigOptions: [ACPConfigOption] = [] {
        didSet {
            availableConfigOptionsRevision += 1
            hasReceivedConfigOptions = true
        }
    }
    public private(set) var availableConfigOptionsRevision = 0
    public private(set) var hasReceivedConfigOptions = false
    private var userConfigOptionEditRevisions: [String: UInt64] = [:]

    public func markUserConfigOptionEdit(for id: String) {
        userConfigOptionEditRevisions[id, default: 0] &+= 1
    }

    public func userConfigOptionEditRevision(for id: String) -> UInt64 {
        userConfigOptionEditRevisions[id, default: 0]
    }

    public func userConfigOptionEditRevisionsSnapshot() -> [String: UInt64] {
        userConfigOptionEditRevisions
    }
    public var isRestoringPersistedConfigOptions = false
    private var pendingConfigOptionRestorations: [String: (value: ACPConfigValue, loadedValue: ACPConfigValue?)] = [:]

    public func retainConfigOptionRestoration(_ value: ACPConfigValue, loadedValue: ACPConfigValue?, for id: String) {
        pendingConfigOptionRestorations[id] = (value, loadedValue)
    }

    public func clearPendingConfigOptionRestoration(for id: String) {
        pendingConfigOptionRestorations[id] = nil
    }

    public func configOptionValuesForPersistence() -> [String: ACPConfigValue] {
        var values = ACPConfigOption.currentValues(in: availableConfigOptions)
        var obsoleteIDs: [String] = []
        for (id, restoration) in pendingConfigOptionRestorations {
            guard let option = availableConfigOptions.first(where: { $0.id == id }),
                  option.currentValue == restoration.loadedValue,
                  option.acceptsPersistedValue(restoration.value)
            else {
                obsoleteIDs.append(id)
                continue
            }
            values[id] = restoration.value
        }
        for id in obsoleteIDs {
            pendingConfigOptionRestorations[id] = nil
        }
        return values
    }

    /// Runtime-only provider state learned from the adapter on each attach.
    @Tracked public var providerCapabilities: EmptyObject?
    @Tracked public var goalCapability: ACPGoalCapability?
    @Tracked public var availableProviders: [ACPProviderInfo] = []
    @Tracked public var currentModel: String?
    @Tracked public var contextUsage: ACPUsageInfo?
    /// The root's own plan review counters. Runtime only.
    @Tracked private var planReviewCounters = ACPPlanReviewCounters()
    /// Each child's plan review counters, from its live updates. Runtime only.
    @Tracked private var childPlanReviewCounters: [String: ACPPlanReviewCounters] = [:]
    /// The root's `ACPPlanReviewCounters.planRevisions`.
    public var planRevisions: [String: Int] { planReviewCounters.planRevisions }
    /// The root's `ACPPlanReviewCounters.contextResetCount`.
    public var contextResetCount: Int { planReviewCounters.contextResetCount }
    /// The `.plan` row each `plan_update` checklist id owns, so a snapshot
    /// replaces only its own checklist and `plan_removed` can clear it.
    /// Runtime only: rebuilt from replayed `plan_update`s on load.
    private var checklistRowIds: [String: UUID] = [:]
    /// Latest Claude rate-limit info seen on `usage_update`; read by usage-limit
    /// detection for a structured reset time. Runtime only.
    @Tracked public private(set) var latestClaudeRateLimit: ACPClaudeRateLimit?
    /// Per-model token usage from the most recent `session/prompt` result's
    /// `_meta.quota` (claude-agent-acp ≥ 0.71, codex-acp, Gemini). Runtime
    /// only: re-derived on each prompt response, never persisted.
    @Tracked public private(set) var lastTurnQuota: ACPPromptQuota?
    /// Running sum of every turn's `lastTurnQuota` for the lifetime of this
    /// in-memory `ACPSession` object, per model. `_meta.quota` reports each
    /// turn's own usage rather than a running total, so this is accumulated
    /// client-side — see `ACPPromptQuota.accumulating(_:with:)`. Runtime
    /// only, like `lastTurnQuota`, and *not* reset on reconnect —
    /// `ACPSessionManager.reattach` reuses the existing `ACPSession`
    /// instance, so this keeps growing across a flaky connection's retries.
    /// It resets only when a fresh `ACPSession` is constructed (a true app
    /// restart, or a session reloaded from persistence after eviction), so
    /// it starts at nil and never reconstructs from the persisted
    /// transcript — the UI labels it accordingly rather than claiming the
    /// whole session's usage.
    @Tracked public private(set) var sessionQuotaTotal: ACPPromptQuota?
    /// The account's quota pools, from `quota/status` and its updates.
    /// Runtime only; kept across a reconnect until the agent reports again.
    @Tracked public var accountQuota: ACPQuotaStatus?
    /// The settings files the agent refused to start on, from the last
    /// failed attach; nil once one succeeds. Runtime only.
    @Tracked public var settingsFailure: ACPAgentSettingsFailure?
    /// Set when the last attach failed because another live process holds
    /// the session; nil once one succeeds. Runtime only.
    @Tracked public var heldElsewhere: ACPSessionHeld?
    /// While another process holds the session, its history as the agent's
    /// `_session/read` reports it: an in-memory copy that is never
    /// persisted, so this session's own transcript stays as it was.
    @Tracked public var followedView: ACPSession?
    @Tracked public var currentMode: String?
    @Tracked public var goalDraft: String = ""
    /// Summaries read the objective, status, and budget, so only those changes reach the
    /// activity observers; telemetry (tokens, time, iterations) must not consume a suggestion.
    @Tracked public var currentGoal: ACPGoalState? {
        willSet {
            let old = currentGoal, new = newValue
            if old?.objective != new?.objective || old?.status != new?.status
                || old?.tokenBudget != new?.tokenBudget {
                nextPromptActivity.send()
            }
            if new == nil, let old { clearedGoalObjective = old.objective }
            else if new != nil { clearedGoalObjective = nil }
        }
    }
    /// The objective of the goal most recently cleared, so its `/goal clear`
    /// confirmation is recognized after `currentGoal` is already nil.
    private var clearedGoalObjective: String?
    @Tracked public var promptSuggestions: [ACPPromptSuggestion] = []
    @Tracked public var autoRunEnabled: Bool = false { willSet { nextPromptActivity.send() } }
    /// A hidden `/btw` side session: only read-only tools run (see
    /// `ACPSideQuestionPermissionRule`), and the agent launches without the
    /// project's bypass-permissions flag. In-memory only; side sessions never
    /// outlive the app.
    @Tracked public var readOnlyRestricted = false
    /// Tool calls the read-only gate rejected, for the side card.
    @Tracked public private(set) var readOnlyBlockedTools: [ACPBlockedToolCall] = []
    /// A hidden reviewer session that runs unattended
    /// (`ACPSessionManager.runReviewTurn`): nobody answers its permission
    /// requests, so the read-only gate decides every one without asking.
    /// In-memory only, like `readOnlyRestricted`.
    public var unattendedReview = false
    /// Where this session's agent runs when not its manager's worktree: the
    /// throwaway checkout of a reviewer whose read-only mode Alas can't
    /// enforce. Its `session/new` cwd and its runner's terminal and file
    /// root. In-memory only, like `unattendedReview`.
    public var workingDirectory: String?
    /// The model a reviewer session was asked to run (nil: the agent's
    /// default), so a later round with a different choice starts a new
    /// reviewer instead of reusing this one. In-memory only.
    public var reviewModelID: String?

    public func recordReadOnlyBlock(_ title: String) {
        readOnlyBlockedTools.append(.init(title: title, messageIndex: transcript.messages.count))
    }
    @Tracked public var setupState: SetupState = .checking { willSet { nextPromptActivity.send() } }
    @Tracked public var lastError: String?
    /// Runtime-only state reported by Codex while its current turn retries.
    @Tracked public private(set) var retryStatus: ACPRetryStatus? { willSet { nextPromptActivity.send() } }
    /// The incident whose failed prompt can be sent again by an explicit click.
    /// Runtime only: set by the runner that holds the prompt, never persisted.
    @Tracked public private(set) var retryableFailure: ACPRetryableFailure?
    @Tracked public var contextRestoreWarning: ContextRestoreWarning? { willSet { nextPromptActivity.send() } }
    @Tracked public var contextRecoveryStatus: ContextRecoveryStatus? { willSet { nextPromptActivity.send() } }
    /// Runtime-only loading state of an Alas action's prompt card (Ship) that
    /// is still resolving before its prompt reaches this session. The
    /// transcript shows it with a spinner in the card's own row: the recorded
    /// prompt takes over its id, so the card replaces it in place.
    @Tracked public var preparingAppAction: PreparingAppAction?
    /// Runtime-only ACP `notice` update — a fire-and-forget out-of-band
    /// event (MCP server dropped, rate limit, model fallback…). Live state
    /// only: never written into the persisted transcript, never restored
    /// from `session/load` replay, and does not affect `streamingState`.
    /// Surfaced as a transient banner above the composer.
    @Tracked public private(set) var activeNotice: ACPSessionNotice?
    /// Runtime-only transcript scroll intent. When true, the ACP message
    /// list follows new content and restores to the latest bottom after
    /// returning to this session. Set false when the user scrolls upward.
    @Tracked public var followsTranscriptTail: Bool = true
    /// Lifecycle state of the agent process backing this session.
    /// Single source of truth for the composer, header pill, and runner
    /// registry checks.
    /// Note: `AgentState.idle` means "no runner spawned yet" (process
    /// lifecycle), distinct from `StreamingState.idle` which means
    /// "runner is attached but not currently mid-prompt" (turn lifecycle).
    @Tracked public var agentState: AgentState = .idle {
        willSet { nextPromptActivity.send() }
        didSet {
            if agentState == .spawning {
                if oldValue != .spawning {
                    connectionAttemptStartedAt = Date()
                }
            } else {
                connectionAttemptStartedAt = nil
            }
        }
    }
    @Tracked public private(set) var connectionAttemptStartedAt: Date?
    /// True while a user-triggered restart or retry is replacing the active
    /// connection. Views use it to keep recovery visible without offering a
    /// second action against the same session.
    @Tracked public var connectionRestartInProgress = false
    /// Runtime-only state for the current unexpected connection loss.
    /// Nil outside a recovery incident.
    @Tracked public private(set) var connectionRecoveryState: ACPConnectionRecoveryState? { willSet { nextPromptActivity.send() } }
    /// Prompt content capabilities learned from ACP `initialize`.
    /// Runtime-only: re-learned on each attach, never persisted. Drives
    /// send-time hydration in `ACPSessionRunner.hydrate`.
    @Tracked public var promptCapabilities: ACPInitializeResult.ACPPromptCapabilities = .init()
    /// The adapter's self-report from `initialize`. Capabilities cannot tell
    /// Claude from Codex; see `ACPEmbeddedPDFSupport`.
    @Tracked public var agentInfo: ACPImplementationInfo?
    /// Relearned on attach; adapters must explicitly advertise this extension.
    @Tracked public var supportsSteering = false
    public var supportsCodexSteeringCompletion = false
    /// Relearned on attach: the adapter serves `_alas/context_usage`.
    @Tracked public var supportsContextBreakdown = false
    /// The adapter settles foreground turns at their result while background
    /// children continue. Runtime only; relearned on attach.
    @Tracked public var settlesAtResult = false
    /// Where the adapter can cut a fork at an earlier message, from its
    /// `forkPoint` advertisement. Runtime only; relearned on attach.
    @Tracked public var forkPoint: ACPForkPointCapability?
    /// Whether the adapter attaches exact git patches to edits, from its
    /// `diffPatch` advertisement. Runtime only; relearned on attach.
    @Tracked public var diffPatch: ACPDiffPatchCapability?
    /// Whether the adapter names the approved plan's file, from its
    /// `planFile` advertisement. Runtime only; relearned on attach.
    @Tracked public var planFile: ACPPlanFileCapability?
    /// Whether the current connection's agent sent the `sessionFailure`
    /// advertisement. Runtime only; relearned on attach.
    @Tracked public var sessionFailure: ACPSessionFailureCapability?
    /// Whether the current connection's agent sent the `agentFileChangeReport`
    /// advertisement. Runtime only; relearned on attach.
    @Tracked public var agentFileChangeReport: ACPAgentFileChangeReportCapability?
    /// Whether a prompt can ask the current connection's agent for its turn's
    /// predicted follow-up prompt. Runtime only; relearned on attach.
    @Tracked public var supportsPredictedPrompt = false
    /// The agent's predicted follow-up prompt of the latest prompt that asked.
    public let agentPrediction = NextPromptAgentPrediction()
    /// The pending plan review's plan file, as read on the session's host,
    /// keyed by the request's `toolCallId`. Runtime only; cleared when the
    /// review is answered or cancelled.
    @Tracked public var planReviewFiles: [String: ACPPlanFileReadResult] = [:]
    /// The well-formed `_meta.planFile` of each plan review that parked, by
    /// `toolCallId`, so the approved plan finds its file even when its tool
    /// call row carried none. Runtime only.
    private var reviewedPlanFiles: [String: ACPPlanFilePayload] = [:]
    /// Whether a foreground turn is running. Installed by the session's
    /// runner; a turn that settled at its result no longer counts, even while
    /// its children still run.
    public var foregroundTurnActive: @MainActor () -> Bool = { false }
    /// The id of the foreground prompt the session's runner owns, or nil.
    /// Installed by the runner; optional questions expire with the prompt
    /// they arrived under.
    public var activeForegroundPromptID: @MainActor () -> Int? = { nil }

    /// Recomputes the streaming state from what still waits on the user, once
    /// a permission, question or plan resolves. Children can ask after their
    /// parent's turn settled, so the state is derived rather than restored.
    /// Questions asked during a turn leave it streaming; only plans and
    /// permissions take it over.
    public func settleWaitingState(foregroundTurnActive foreground: Bool? = nil) {
        guard transcript.streamingState != .sending else { return }
        let foreground = foreground ?? foregroundTurnActive()
        let settled: StreamingState
        if transcript.pendingPermission != nil {
            settled = .awaitingPermission
        } else if transcript.pendingPlan != nil || (!foreground && transcript.hasBlockingUserInput) {
            settled = .awaitingInput
        } else {
            settled = foreground ? .streaming : .idle
        }
        if transcript.streamingState != settled { transcript.streamingState = settled }
    }

    /// Applies the turn state a broker reports. A prompt being sent or
    /// cancelled owns the state. For an adapter that settles turns at their
    /// result, the waits still pending here win: an older broker reports
    /// awaiting input for a child's request outside any turn and never clears
    /// it, and reports completion over requests still open. `promptInFlight`
    /// says whether the broker still holds an unanswered `session/prompt`;
    /// with one, or a turn the runner still runs (a page may arrive without
    /// the broker's prompt snapshot), awaiting input is the turn's own wait
    /// and shows as such.
    /// Other adapters keep the broker's word: there, awaiting input with no
    /// prompt is a steering turn held for recovery.
    public func applyBrokerTurnState(_ turnState: ACPBrokerTurnState, promptInFlight: Bool) {
        let foreground: Bool
        switch turnState {
        case .sending, .cancelling:
            transcript.streamingState = .sending
            return
        case .streaming:
            foreground = true
        case .awaitingInput:
            guard settlesAtResult, !(promptInFlight || foregroundTurnActive()) else {
                // A turn really waits on the user; a question asked during it
                // must still raise "needs input". A parked permission wins.
                transcript.streamingState = settlesAtResult && transcript.pendingPermission != nil
                    ? .awaitingPermission : .awaitingInput
                return
            }
            foreground = false
        case .idle, .completed, .ambiguous, .unknown:
            foreground = false
        }
        guard settlesAtResult else {
            transcript.streamingState = foreground ? .streaming : .idle
            return
        }
        if transcript.streamingState == .sending {
            transcript.streamingState = foreground ? .streaming : .idle
        }
        settleWaitingState(foregroundTurnActive: foreground)
    }

    public var canSteerRunningTurn: Bool {
        agentState == .ready && supportsSteering
            && transcript.streamingState != .idle && transcript.streamingState != .sending
    }
    /// Session capabilities learned from ACP `initialize`.
    /// Runtime-only: re-learned on each attach and used to select a fork
    /// mechanism for this session.
    @Tracked public var sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?
    /// Persisted fork lineage hydrated with the session. A nil value means
    /// this session was not created as a fork.
    @Tracked public var forkRecord: ACPSessionForkRecord? { willSet { nextPromptActivity.send() } }
    /// The current attachment's ephemeral hook review. Never persisted as consent.
    @Tracked public var codexHooksReview: ACPCodexHooksReviewCoordinator?
    /// Auth methods learned from ACP `initialize`.
    /// Runtime-only: re-learned on each attach and used when an agent asks
    /// the client to authenticate before ACP can continue.
    @Tracked public var authMethods: [ACPInitializeResult.ACPAuthMethod] = []
    /// Latest auth status pushed by the `_auth/status_update` ACP
    /// extension (claude-agent-acp >= 0.75, codex-acp >= 1.9). Nil for
    /// adapters that don't advertise the extension, or before the first
    /// notification of a fresh attach arrives.
    /// Runtime-only: re-learned on each attach, never persisted.
    @Tracked public var authStatus: ACPAuthStatus?
    /// Runtime-only MCP attachment result for the most recent attach. It
    /// contains no resolved commands, environment values, or headers.
    @Tracked public var mcpAttachmentSummary: MCPAttachmentSummary?
    /// MCP context preamble queued for the next prompt of a freshly created
    /// remote session. Wire-only: prepended to the outgoing blocks by the
    /// runner, never recorded in the transcript. Cleared after the first
    /// successful `session/prompt`. Persisted so an app restart before the
    /// first prompt does not lose it.
    @Tracked public var pendingMCPPreamble: String?
    /// Whether this session's MCP preamble was delivered in a prompt.
    @Tracked public var mcpPreambleSent: Bool = false
    /// Runtime-only status for adapters that ignore ACP MCP config
    /// (`ACPMCPInjectionSupport.external`): how Alas tools and user MCP
    /// servers actually reach this agent. Recomputed on every attach.
    @Tracked public var mcpExternalStatus: ACPMCPExternalStatus?
    /// Registration state of the built-in "alas" MCP server for the current
    /// attach. Drives the MCP status control's warning + transport-switch action.
    @Tracked public var builtInMCPRegistration: MCPServerRegistration = .unknown
    /// Whether the current attach adopted an already-running agent whose
    /// stdio built-in server started before this attach, so it won't send a
    /// new hello. See `MCPRegistrationDecision`.
    public var builtInMCPReattachedToRunningServer = false
    /// Whether only a fresh hello proves the current attach: an adopted agent
    /// fell back to `session/new`, so its earlier server may still be sending
    /// requests. See `MCPRegistrationDecision.resolve`.
    public var builtInMCPRequiresFreshHello = false
    /// Whether the attached adapter advertised HTTP MCP support on `initialize`.
    /// Learned on each attach. Gates the "switch to HTTP transport" action: an
    /// adapter without HTTP MCP falls back to stdio, so offering the switch
    /// would loop back to a `.notRegistered` stdio server.
    @Tracked public var adapterSupportsHTTPMCP: Bool = false
    /// The managed policy that keeps the built-in server out of the attached
    /// agent, or nil. Learned on each attach, from Codex's requirements or a
    /// Claude notice; with `.notRegistered` it replaces the generic warning.
    @Tracked public var builtInMCPPolicyBlock: BuiltInMCPPolicyBlock?
    /// Called when a notice showed that the agent's policy refused the
    /// built-in server, so the manager can point the preamble at the CLI.
    public var onBuiltInMCPPolicyBlock: (() -> Void)?
    /// Runtime-only auth method selected by the user in the sign-in banner.
    /// The next attach consumes it by calling ACP `authenticate` after
    /// initialize and before session creation/loading.
    public var pendingAuthMethodId: String?
    /// Runtime-only first-run attach phase for the brief window between
    /// opening a brand-new ACP chat and receiving the ready remote session.
    /// This is never persisted; restored sessions derive their UI from
    /// persisted session fields instead.
    @Tracked public var firstRunConnectingPhase: ACPFirstRunConnectingPhase?
    /// Native subagents (child ACP sessions) spawned during this session,
    /// keyed by child session id. Each parent-transcript subagent row reads
    /// its live child transcript from here; `subagentOrder` keeps spawn
    /// order for the rare consumer that wants the list rather than a row.
    @Tracked public private(set) var subagents: [String: ACPSubagentRun] = [:]
    /// Children still running or blocked on the user.
    @Tracked public private(set) var liveSubagentCount = 0
    /// True only while `markSubagentsDisconnected` drops the live children,
    /// so an observer of `liveSubagentCount` can tell a lost connection
    /// from children finishing their work.
    @Tracked public private(set) var disconnectingSubagents = false
    @Tracked public var backgroundTasks: [ACPBackgroundTask] = []
    @Tracked public var backgroundTaskStopSupported = false
    /// The user's explicit collapse choice for the background task tray; nil follows the default.
    @Tracked public var backgroundTrayExpanded: Bool?
    private var subagentOrder: [String] = []
    /// Every delegation message seen so far, both views merged, keyed by
    /// message id. The runs hold (and persist) the links naming them.
    private var delegationLinks: [String: ACPDelegationLink] = [:]
    /// The keys of `delegationLinks` in arrival order, so a child announced
    /// after its links adopts them in the order they were sent.
    private var delegationLinkOrder: [String] = []
    /// True while a `session/load` replay that is NOT suppressed (nothing
    /// was hydrated to reconcile against) flows through the live apply
    /// paths. What it resends is still history, so the child observations
    /// it carries must not be confirmed. Raised by the runner around each
    /// such update.
    var isApplyingUnsuppressedLoadReplay = false

    private static let metadataPreviewLimit = 4096
    private var contextRecoveryExpiryTask: Task<Void, Never>?
    private var noticeAutoDismissTask: Task<Void, Never>?
    /// Single-slot queue for a notice that arrived while a pinned
    /// `warning`/`error` notice was active and undismissed. See
    /// `applyNotice`/`advanceNoticeQueue`.
    private var pendingNotice: ACPSessionNotice?

    /// When false, `appendStreaming` discards chunks that would cross a
    /// completed-output boundary (i.e. create a duplicate agent message bubble).
    /// The runner sets this false when load-replay suppression ends and true
    /// when the next prompt starts, preventing late replay frames from creating
    /// duplicate bubbles while still letting fresh in-progress continuation
    /// chunks through (those target non-completed messages, so the boundary
    /// check is never reached).
    public var allowsStreamingBoundaryCrossing: Bool = true {
        didSet { streamingBoundaryGeneration &+= 1 }
    }
    /// Bumped on every write to `allowsStreamingBoundaryCrossing`, so an
    /// operation that opened it can tell whether anything set it since.
    public private(set) var streamingBoundaryGeneration = 0

    /// Running text of streaming chunks that arrived with an unrecognised
    /// `messageId` while `allowsStreamingBoundaryCrossing` was false and
    /// still look like a late load-replay (their accumulated text is
    /// contained in an already-present message). Keyed by kind + messageId
    /// (ids are kind-scoped elsewhere — see `messageIndex` and `stableId` —
    /// so a thought and an agent chunk that reuse the same id must not share
    /// a candidate). Held rather than dropped so that if the stream diverges
    /// — i.e. it is genuine new output whose leading fragment merely
    /// coincided with an earlier message — the full text can be materialised
    /// without losing the leading characters. Cleared once the window ends.
    private var pendingReplayCandidates: [ReplayCandidateKey: ReplayCandidate] = [:]
    /// Monotonic counter stamping each candidate with its arrival order, so a
    /// flush materialises them in the order their first chunk arrived rather
    /// than by the opaque `messageId` (which need not sort chronologically).
    private var replayCandidateArrivalCounter: Int = 0

    private struct ReplayCandidateKey: Hashable {
        let kind: TextMessageKind
        let messageId: String

        public init(kind: TextMessageKind, messageId: String) {
            self.kind = kind
            self.messageId = messageId
        }
    }

    /// Two views of the accumulated replay text plus its arrival order.
    /// `display` carries the sentence-boundary separators a live stream
    /// injects (used when the text turns out to be genuine new output and is
    /// materialised); `raw` is the plain concatenation used for matching, so
    /// a replay that splits at a boundary the original stream did not is still
    /// recognised (the injected `\n` would otherwise cause a false mismatch).
    /// `arrivalOrder` preserves first-seen order across the buffer.
    private struct ReplayCandidate {
        var display: String
        var raw: String
        var arrivalOrder: Int
        var phase: ACPMessagePhase?
        var metadata: AnyCodable?

        public init(display: String, raw: String, arrivalOrder: Int, phase: ACPMessagePhase? = nil, metadata: AnyCodable? = nil) {
            self.display = display
            self.raw = raw
            self.arrivalOrder = arrivalOrder
            self.phase = phase
            self.metadata = metadata
        }
    }

    /// Blocks sent in place of symbol mentions during the active turn,
    /// across its prompt and any steers. Agents that echo a prompt as
    /// `user_message_chunk` send them back too; they are wire-only, so the
    /// echo is dropped instead of merged into the recorded message, like a
    /// session link's echo (see `ACPSessionReference.agentSentAttachments`).
    private var expectedSymbolExpansionEchoes: [ACPContentBlock] = []

    /// Expect the agent to echo `blocks`, sent in place of symbol mentions,
    /// until the turn ends. A steer adds to a prompt's expectations, so the
    /// prompt's echo arriving after the steer is still dropped.
    public func expectSymbolExpansionEchoes(_ blocks: [ACPContentBlock]) {
        expectedSymbolExpansionEchoes.append(contentsOf: blocks)
    }

    /// The turn ended: a later user chunk is never an echo of its prompt.
    public func endPromptEchoTurn() {
        expectedSymbolExpansionEchoes.removeAll()
        expectedContinuationEcho = nil
    }

    /// The part of a restart continuation's echo not seen yet this turn. An
    /// agent may stream the echo in fragments, none equal to the full text.
    private var expectedContinuationEcho: Substring?

    /// Expect the agent to echo a restart continuation until the turn ends.
    /// Armed on every dispatch: a resend has no notice to record again.
    public func expectInterruptedTurnContinuationEcho() {
        expectedContinuationEcho = Substring(QueuedPrompt.interruptedTurnContinueText)
    }

    /// Whether `text` is (the next fragment of) a restart continuation's echo,
    /// consuming it from the expectation. Whitespace between fragments is part
    /// of the echo. A chunk that diverges ends the expectation, so a later
    /// prompt's echo that happens to share a prefix is never swallowed.
    private func consumeContinuationEcho(_ text: String) -> Bool {
        text == QueuedPrompt.interruptedTurnContinueText || Self.consume(text, from: &expectedContinuationEcho)
    }

    /// Consumes `text` from the front of `expected`, ignoring whitespace
    /// around fragments. A fully consumed `expected` stays empty rather than
    /// nil, so trailing whitespace is still consumed; the first text that
    /// diverges clears it.
    private static func consume(_ text: String, from expected: inout Substring?) -> Bool {
        guard let rest = expected?.drop(while: \.isWhitespace) else { return false }
        let fragment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if fragment.isEmpty { return true }
        guard rest.hasPrefix(fragment) else {
            expected = nil
            return false
        }
        expected = rest.dropFirst(fragment.count)
        return true
    }

    /// The rest of a replayed restart continuation echo, while the replay
    /// cursor sits just past its notice.
    private var replayedContinuationEcho: Substring?

    private var reconciledLocalUserPromptMessageIds: Set<String> = []
    private var reconciledLegacyLocalUserPromptIds: Set<UUID> = []
    private var liveUserChunkMessageIds: Set<String> = []
    private var legacyUserChunkMessageIds: Set<UUID> = []
    private var replayCreatedMetadataTerminalIds: Set<String> = []
    /// Array position suppressed-replay reconciliation has reached, in
    /// chronological order — advanced past whichever row every reconciled
    /// update (matched OR recovered) resolves to. A row recovered because
    /// it's genuinely missing (a subagent spawn whose own write never
    /// reached SQLite) is INSERTED here rather than appended, so it lands
    /// relative to its chronological neighbours instead of always at the
    /// tail. See `applySuppressedReplaySideEffects`/`registerSubagent`.
    private var suppressedReplayInsertionCursor = 0
    /// The user row the suppressed replay last matched, and the agent's id for
    /// the message it replayed there. Its cursor follows it.
    private var suppressedReplayUserRow: (messageId: String, row: UUID)?

    /// The positions the agent announced for a fork or a rewind.
    public private(set) var cursors = ACPSessionCursors()

    /// Runtime-only marker for a forced queue item parked behind the current
    /// `.sending` head. If that head fails, it moves behind this item so the
    /// explicit force-send remains next.
    private var forceSendAfterSendingHeadId: UUID?

    public var imageInputSupported: Bool { promptCapabilities.image }
    public var embeddedContextSupported: Bool { promptCapabilities.embeddedContext }

    /// Display name for the active model: resolves `currentModel` (an id) against
    /// `availableModels`, falling back to the raw id when unknown.
    public var currentModelDisplayName: String? {
        guard let id = currentModel else { return nil }
        return availableModels.first { $0.id == id }?.name ?? id
    }

    /// The provider pill is informational, so it only earns composer space when
    /// the adapter actually offers a choice. A lone active provider — required
    /// or not, and ignoring any disabled ones sitting alongside it — tells the
    /// user nothing they can act on, so it stays hidden.
    public var currentProviderDisplayName: String? {
        guard agentState == .ready, providerCapabilities != nil else { return nil }
        let currentProviders = availableProviders.filter { $0.current != nil }
        guard currentProviders.count > 1 else { return nil }
        let names = currentProviders.map { $0.name ?? $0.providerId }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    public enum AgentState: Equatable, Sendable {
        case idle
        case spawning
        case ready
        case disconnected
        case failed(String)
    }
    /// Tracks whether the session's persisted state (messages, queue, draft,
    /// row fields) has been loaded from SQLite. `.loading` is the initial
    /// state for sessions returned by `placeholderSession`; `.ready` is the
    /// initial state for sessions returned by `createSession`. `.failed`
    /// surfaces a hydration error to the view.
    @Tracked public var hydrationState: HydrationState { willSet { nextPromptActivity.send() } }
    /// ACP session id assigned by the agent on `session/new` (or the
    /// id we passed to `session/load`). Used for every subsequent
    /// protocol call (`session/prompt`, `session/cancel`, etc).
    /// Distinct from `id`, which is our locally-generated UUID used
    /// as the persistence key in `ACPSessionStore`.
    /// Persisted in `ACPSessionStore` and refreshed on each successful
    /// `session/new` or `session/load`.
    public var remoteSessionId: String?
    @Tracked public var queue: [QueuedPrompt] = [] { willSet { nextPromptActivity.send() } }

    /// The captions of this session's turn changes cards by answer index, as Remote clients get them:
    /// the saved ones, read when a client first follows the session, and each one written since.
    @Tracked public var turnCaptions: [Int: String] = [:]
    /// Whether the saved captions were read into `turnCaptions`, or are being read.
    public var savedTurnCaptionsRequested = false

    /// Set while a provider usage limit has stopped this session; cleared by
    /// the next turn that completes. See `ACPUsageLimitResumePolicy`.
    @Tracked public var usageLimit: ACPUsageLimit?

    /// Error message of the last turn when it failed; cleared by the next
    /// turn that ends any other way. Runtime only, like the sidebar badge it
    /// drives.
    @Tracked public var turnFailure: String?

    public var usageLimitResumeItem: QueuedPrompt? {
        queue.first { $0.usageLimit != nil }
    }
    public var pendingQueuePersistenceCount = 0 { willSet { nextPromptActivity.send() } }

    /// Where a delegated child stands on its requested model/reasoning.
    /// `.pending` holds every prompt in the queue, including ones typed in
    /// the composer, until the selection is acknowledged or the child fails.
    /// `.released` is terminal for this session object, so an attach that
    /// read a stale `starting` phase cannot re-arm a hold nothing would
    /// clear. Runtime only: each attach re-derives it from the delegation.
    public enum DelegatedSelectionHold: Equatable, Sendable {
        case none
        case pending
        case released
    }
    @Tracked public private(set) var delegatedSelectionHold: DelegatedSelectionHold = .none {
        willSet { nextPromptActivity.send() }
    }

    public var holdsPromptsForDelegatedSelection: Bool { delegatedSelectionHold == .pending }

    /// Returns whether the hold is now pending.
    @discardableResult
    public func holdPromptsForDelegatedSelection() -> Bool {
        if delegatedSelectionHold == .none { delegatedSelectionHold = .pending }
        return delegatedSelectionHold == .pending
    }

    /// Returns whether a pending hold was lifted.
    @discardableResult
    public func releaseDelegatedSelectionHold() -> Bool {
        let wasPending = delegatedSelectionHold == .pending
        delegatedSelectionHold = .released
        return wasPending
    }

    public struct ContextRestoreWarning: Equatable, Sendable {
        public var message: String
        public var canSendTranscript: Bool

        public init(message: String, canSendTranscript: Bool) {
            self.message = message
            self.canSendTranscript = canSendTranscript
        }
    }

    public enum ContextRecoveryStatus: Hashable, Sendable {
        case restoring
        case sendingTranscript
        case restored
        case failed(String)
    }

    public struct PreparingAppAction: Hashable, Sendable {
        /// The prompt card's transcript message id, and the `messageId` of
        /// the delegated source its prompt is sent with.
        public let id: UUID
        public let status: String

        public init(id: UUID, status: String) {
            self.id = id
            self.status = status
        }

        /// The transcript row id the card lands under.
        public var stableId: String { ACPMessage.stableId(for: .userUUID(id)) }

        public func isDelivered(by source: ACPDelegatedPromptSource?) -> Bool {
            source?.messageId == id.uuidString
        }
    }

    /// Ends an app action's loading state when the prompt delivering its
    /// card was dropped before it was recorded.
    public func endPreparingAppAction(deliveredBy source: ACPDelegatedPromptSource?) {
        guard let preparing = preparingAppAction, preparing.isDelivered(by: source) else { return }
        preparingAppAction = nil
    }

    public var hasConversationTranscript: Bool {
        transcript.messages.contains { message in
            switch message {
            case .user(_, _, let text, _, _, _):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .agent(_, _, let buffer):
                return !buffer.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default:
                return false
            }
        }
    }

    public var composerDraft: ACPComposerDraft { composer.draft }
    public var composerDraftRevision: Int { composer.revision }

    public func canForkMessage(at index: Int) -> Bool {
        forkEligibility()(index)
    }

    /// The agent's cursor before the user message `id`: where a fork or a
    /// rewind that edits the message acts. Nil when it announced none.
    public func cursor(beforeUserMessage id: UUID) -> ACPSessionCursor? {
        cursors.isEmpty ? nil : cursors.cursor(beforeUserRow: id, in: cursorRows())
    }

    /// The fork cursor the agent announced before the next user message
    /// after the fork boundary `boundary`, if any: forking there holds the
    /// conversation through the boundary's turn.
    public func forkCursor(after boundary: ACPForkMessageBoundary) -> ACPSessionCursor? {
        let messages = transcript.messages
        guard !cursors.isEmpty,
              let index = messages.firstIndex(where: { $0.stableId == boundary.stableID && $0.forkBoundaryKind == boundary.kind }),
              let next = messages[(index + 1)...].first(where: { if case .user = $0 { true } else { false } }),
              case .user(let id, _, _, _, _, _) = next,
              let cursor = cursor(beforeUserMessage: id), cursor.canFork
        else { return nil }
        return cursor
    }

    /// Removes the user message `id` and every row after it: the agent
    /// rewound its conversation to the cursor before that message. Returns the
    /// transcript index of the first removed row, counted from the start of
    /// the stored transcript, or nil when the message is not held.
    @discardableResult
    public func truncateTranscript(fromUserMessage id: UUID) -> Int? {
        guard let index = transcript.messages.firstIndex(where: {
            if case .user(id, _, _, _, _, _) = $0 { true } else { false }
        }), let globalIndex = transcript.globalIndex(forLocalIndex: index) else { return nil }
        flushPendingReplayCandidates()
        cursors.removeCursors(atOrAfterRow: index, in: cursorRows())
        let removed = transcript.messages[index...]
        let kept = Array(transcript.messages[..<index])
        let createdAts = kept.indices.compactMap { transcript.createdAt(forMessageAt: $0) }
        transcript.completedOutputBoundaryMessageIds.removeAll()
        replaceTranscriptMessages(
            kept,
            createdAts: createdAts.count == kept.count ? createdAts : nil,
            messageIndexOffset: transcript.messageIndexOffset)

        // What the session keeps beside the removed rows.
        var removedToolCalls: Set<String> = []
        var removedSubagents: Set<String> = []
        for message in removed {
            switch message {
            case .toolCall(let call):
                removedToolCalls.insert(call.toolCallId)
                if let child = ACPSubagentRowDescriptor(toolCall: call)?.subagentSessionId {
                    removedSubagents.insert(child)
                }
            case .visualAid(let visual):
                visualAidForms[visual.id] = nil
                visualAidSendStatuses[visual.id] = nil
            case .user(let row, _, _, _, _, _):
                // Keyed by queue item; the value is its recorded user row.
                normalQueuedTurnUserMessageIDs = normalQueuedTurnUserMessageIDs.filter { $0.value != row }
            default:
                break
            }
        }
        if !removedSubagents.isEmpty {
            subagents = subagents.filter { !removedSubagents.contains($0.key) }
            subagentOrder.removeAll(where: removedSubagents.contains)
        }
        if backgroundTasks.contains(where: { removedToolCalls.contains($0.id) }) {
            backgroundTasks.removeAll { removedToolCalls.contains($0.id) }
        }
        let keptRows = Set(kept.compactMap { if case .plan(let row, _) = $0 { row } else { nil } })
        checklistRowIds = checklistRowIds.filter { keptRows.contains($0.value) }
        if turnCaptions.keys.contains(where: { $0 >= globalIndex }) {
            turnCaptions = turnCaptions.filter { $0.key < globalIndex }
        }
        return globalIndex
    }

    private func cursorRows() -> [ACPSessionCursorRow] {
        // A message that a steer split continues in a later row under an
        // `alas-steering:` id. The agent knows both rows by the one id, and
        // anchors a cursor after the message as a whole.
        var providerIds: [String: String] = [:]
        func providerId(_ messageId: String, _ text: StreamingText) -> String {
            let id = providerIds[messageId] ?? messageId
            if let metadata = text.metadata?.value as? [String: AnyCodable],
               let next = metadata[Self.steeringContinuationMetadataKey]?.value as? String {
                providerIds[next] = id
            }
            return id
        }
        return transcript.messages.map { message in
            switch message {
            case .user(let id, let messageId, _, _, _, _): .user(id: id, messageId: messageId)
            case .agent(_, let messageId?, let text): .entity(.agentMessage(providerId(messageId, text)))
            case .thought(_, let messageId?, let text): .entity(.agentThought(providerId(messageId, text)))
            case .toolCall(let call): .entity(.toolCall(call.toolCallId))
            default: .other
            }
        }
    }

    private func recordCursor(_ cursor: ACPSessionCursor, userRow: UUID? = nil) {
        var cursor = cursor
        // A compaction is a tool call row here.
        if case .compaction(let id) = cursor.anchor.entity {
            cursor = .init(
                cursorId: cursor.cursorId,
                anchor: .init(entity: .toolCall(Self.contextCompactionToolCallId(id)), position: cursor.anchor.position),
                canFork: cursor.canFork,
                canRewind: cursor.canRewind)
        }
        // Bound to the row it is for now: a later steer adds a user row
        // after the same anchor. Unbound when the row is not here yet.
        cursors.record(cursor, userRow: userRow ?? cursors.userRow(anchoredBy: cursor, in: cursorRows()))
    }

    /// `canForkMessage(at:)` for many rows at once: the transcript state it
    /// depends on is read once, not once per row.
    public func forkEligibility() -> (Int) -> Bool {
        let messages = transcript.messages
        let streamingAgentIndex = transcript.streamingState == .idle ? nil : lastAgent()
        return { index in
            guard messages.indices.contains(index) else { return false }
            switch messages[index] {
            case .user(_, _, let text, _, _, _):
                return Self.hasVisibleText(text)
            case .agent(_, _, let buffer):
                return Self.hasVisibleText(buffer.value) && streamingAgentIndex != index
            default:
                return false
            }
        }
    }

    /// Stops at the first visible character. Every transcript update asks
    /// this of every row, so trimming (which copies the text) adds up.
    private static func hasVisibleText(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    public func replaceComposerDraft(_ draft: ACPComposerDraft) {
        composer.replaceDraft(draft)
    }

    public enum HydrationState: Equatable, Sendable {
        case loading
        case ready
        case failed(String)
    }
    public enum StreamingState: String, Codable, Equatable, Sendable { case idle, sending, streaming, awaitingPermission, awaitingInput }
    public enum SetupState: Equatable, Sendable {
        case checking
        case ready
        case needsSetup(reason: String)
        case setupError(reason: String)
        case needsAuth(methods: [ACPInitializeResult.ACPAuthMethod], reason: String?)
    }
    public struct PendingPermission: Identifiable, Equatable, Sendable {
        public let id: JSONRPCID
        public let params: ACPPermissionRequestParams

        public init(id: JSONRPCID, params: ACPPermissionRequestParams) {
            self.id = id
            self.params = params
        }
    }
    public struct PendingQuestion: Identifiable, Equatable, Sendable {
        public let id: JSONRPCID
        public let params: ACPQuestionRequestParams

        public init(id: JSONRPCID, params: ACPQuestionRequestParams) {
            self.id = id
            self.params = params
        }
    }
    public struct PendingPlan: Identifiable, Equatable, Sendable {
        public let id: JSONRPCID
        public let params: ACPCursorCreatePlanParams

        public init(id: JSONRPCID, params: ACPCursorCreatePlanParams) {
            self.id = id
            self.params = params
        }
    }

    public init(id: ID, agentId: String, worktreeId: String, title: String,
         runtimeKind: ACPSessionRuntimeKind = .v1,
         owner: SessionOwnerID? = nil,
         titleSource: ACPSessionTitleSource = .placeholder,
         origin: ACPSessionOrigin = .alasCreated,
         createdAt: Date = Date(),
         hydrationState: HydrationState = .ready,
         restoredFromPersistence: Bool = false) {
        self.id = id
        self.runtimeKind = runtimeKind
        self.agentId = agentId
        self.worktreeId = worktreeId
        self.owner = owner ?? .worktree(worktreeId)
        self.title = title
        self.titleSource = titleSource
        self.origin = origin
        self.createdAt = createdAt
        self.hydrationState = hydrationState
        self.restoredFromPersistence = restoredFromPersistence
        composer.onNextPromptActivity = { [weak self] in self?.nextPromptActivity.send() }
        transcript.onNextPromptActivity = { [weak self] in self?.nextPromptActivity.send() }
    }

    deinit {
        contextRecoveryExpiryTask?.cancel()
        noticeAutoDismissTask?.cancel()
        // Foundation cannot await main-actor methods from deinit; dispatch.
        let host = terminalHost
        Task { @MainActor in host.killAll() }
    }

    public func markAsAgentForked() {
        origin = .agentForked
    }

    public func recordUserPrompt(
        text: String,
        attachments: [ACPMessage.Attachment],
        pastedSpans: [ACPPastedTextSpan] = [],
        delegatedSource: ACPDelegatedPromptSource? = nil
    ) -> UUID {
        // Materialise any held replay candidate before the new prompt so
        // stranded live text from the just-ended turn keeps its place ahead
        // of the user message instead of being dropped. The runner persists
        // from the pre-call message count, so the flushed rows are saved too.
        _ = flushPendingReplayCandidates()
        // Echoes from here on belong to this prompt, not a restart continuation.
        expectedContinuationEcho = nil
        // An app action's card takes over its loading row's id, in the same
        // update that removes that row, so the row turns into the card.
        let id: UUID
        if let preparing = preparingAppAction, preparing.isDelivered(by: delegatedSource) {
            id = preparing.id
            preparingAppAction = nil
        } else {
            id = UUID()
        }
        transcript.appendMessage(.user(
            id: id,
            messageId: nil,
            text: text,
            attachments: attachments,
            delegatedSource: delegatedSource,
            pastedSpans: pastedSpans
        ))
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
        if titleSource == .placeholder {
            let candidate = Self.removingAlasWorkspaceContext(from: text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .newlines)
                .joined(separator: " ")
            let trimmed = String(candidate.prefix(60))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                title = trimmed
                titleSource = .fallback
            }
        }
        return id
    }

    /// Append the user row of an answered optional question, as the adapter
    /// replays it. The answer is not a new prompt, so unlike
    /// `recordUserPrompt` it never retitles the session or touches echo and
    /// output-boundary state. Held replay candidates are materialised first
    /// so the agent text they carry keeps its place above the answer.
    /// Returns the row's index.
    public func appendAnswerRow(text: String) -> Int {
        _ = flushPendingReplayCandidates()
        transcript.appendMessage(.user(
            id: UUID(),
            messageId: nil,
            text: text,
            attachments: [],
            delegatedSource: nil,
            pastedSpans: []
        ))
        didAppendTranscriptMessage()
        return transcript.messages.count - 1
    }

    nonisolated static let steeringContinuationMetadataKey = "_alas/steeringContinuationMessageId"
    private static let steeringFollowingUsersMetadataKey = "_alas/steeringFollowingUserCount"

    /// Split live text items at a follow-up without changing existing row IDs.
    /// Persist the next segment's ID on its predecessor so subsequent chunks
    /// keep the same binding after rehydration, including repeated steering.
    public func beginSteeringOutputBoundary(
        beforeUserMessageAt end: Int? = nil,
        followingUserCount: Int = 1,
        beforeRebinding: ((StreamingText) -> Void)? = nil
    ) -> Set<Int> {
        var dirty = flushPendingReplayCandidates()
        let end = end ?? transcript.messages.count
        let previousUser = transcript.messages[..<end].lastIndex {
            if case .user = $0 { return true }
            return false
        }
        let start = (previousUser ?? -1) + 1
        if followingUserCount > 0 {
            // Consecutive follow-ups may arrive before the previous segment
            // emits any text. Carry its unresolved binding across the next
            // user boundary instead of leaving it scoped to the prior row.
            for index in 0..<start {
                let text: StreamingText
                let kind: ACPTranscript.TextMessageKind
                switch transcript.messages[index] {
                case .agent(_, _, let value): text = value
                kind = .agent
                case .thought(_, _, let value): text = value
                kind = .thought
                default: continue
                }
                guard let metadata = text.metadata?.value as? [String: AnyCodable],
                      let next = metadata[Self.steeringContinuationMetadataKey]?.value as? String,
                      next.hasPrefix("alas-steering:"),
                      UUID(uuidString: String(next.dropFirst("alas-steering:".count))) != nil,
                      transcript.messageIndex(messageId: next, kind: kind) == nil
                else { continue }
                let users = transcript.messages[(index + 1)..<end].filter {
                    if case .user = $0 { return true }
                    return false
                }.count
                guard users == (metadata[Self.steeringFollowingUsersMetadataKey]?.value as? Int ?? 1) else { continue }
                beforeRebinding?(text)
                text.adopt(phase: nil, metadata: AnyCodable([
                    Self.steeringFollowingUsersMetadataKey: AnyCodable(users + followingUserCount),
                ]))
                transcript.noteStreamingChange(at: index)
                dirty.insert(index)
            }
        }
        for index in start..<end {
            switch transcript.messages[index] {
            case .agent(_, .some, let text), .thought(_, .some, let text):
                beforeRebinding?(text)
                let continuation = "alas-steering:\(UUID().uuidString)"
                text.adopt(phase: nil, metadata: AnyCodable([
                    Self.steeringContinuationMetadataKey: AnyCodable(continuation),
                    Self.steeringFollowingUsersMetadataKey: AnyCodable(followingUserCount),
                ]))
                transcript.noteStreamingChange(at: index)
                dirty.insert(index)
            default:
                break
            }
        }
        transcript.lastContentTouchIndex = nil
        return dirty
    }

    private func steeringMessageBinding(_ messageId: String?, kind: ACPTranscript.TextMessageKind) -> (id: String?, crossesBoundary: Bool) {
        // Reattached turns have no local prompt task. Resolve only the saved
        // steering chain whose final segment still belongs to the latest user
        // boundary; a normal turn must not reactivate a historical binding.
        guard allowsStreamingBoundaryCrossing || transcript.streamingState == .streaming,
              var resolved = messageId else { return (messageId, allowsStreamingBoundaryCrossing) }
        var visited: Set<String> = []
        var lastBindingIndex: Int?
        var followingUsers = 1
        while visited.insert(resolved).inserted,
              let index = transcript.messageIndex(messageId: resolved, kind: kind) {
            let text: StreamingText
            switch transcript.messages[index] {
            case .agent(_, _, let value), .thought(_, _, let value): text = value
            default: return (messageId, false)
            }
            guard let metadata = text.metadata?.value as? [String: AnyCodable],
                  let next = metadata[Self.steeringContinuationMetadataKey]?.value as? String,
                  next.hasPrefix("alas-steering:"),
                  UUID(uuidString: String(next.dropFirst("alas-steering:".count))) != nil
            else { break }
            lastBindingIndex = index
            followingUsers = metadata[Self.steeringFollowingUsersMetadataKey]?.value as? Int ?? 1
            resolved = next
        }
        guard let lastBindingIndex else { return (messageId, allowsStreamingBoundaryCrossing) }
        if let index = transcript.messageIndex(messageId: resolved, kind: kind) {
            guard !hasUserAfterMessage(at: index),
                  !transcript.completedOutputBoundaryMessageIds.contains(transcript.messages[index].stableId)
            else { return (messageId, false) }
        } else {
            // A binding can precede its first continuation chunk. Count users
            // after its predecessor so pagination and regenerated local UUIDs
            // do not change its scope. Recorded-row retries add no user row.
            let users = transcript.messages[(lastBindingIndex + 1)...].filter {
                if case .user = $0 { return true }
                return false
            }.count
            guard users == followingUsers else { return (messageId, false) }
        }
        return (resolved, true)
    }

    @discardableResult
    public func attachCheckpoint(_ checkpointID: CheckpointID, toUserMessage id: UUID) -> Bool {
        guard let index = transcript.messages.firstIndex(where: {
            guard case .user(let messageID, _, _, _, _, _) = $0 else { return false }
            return messageID == id
        }), case .user(let messageID, let remoteMessageID, let text, let attachments, let delegatedSource, let pastedSpans) = transcript.messages[index]
        else { return false }

        let updatedAttachments = attachments.filter { !$0.isCheckpointReference }
            + [.checkpointReference(id: checkpointID)]
        transcript.replaceMessage(at: index, with: .user(
            id: messageID,
            messageId: remoteMessageID,
            text: text,
            attachments: updatedAttachments,
            delegatedSource: delegatedSource,
            pastedSpans: pastedSpans
        ))
        return true
    }

    /// Re-stamps symbol snapshots on an already-recorded user message when a
    /// retried delivery resolved its symbols again. Returns the message index
    /// when a snapshot changed, so the caller can persist it.
    public func replaceSymbolSnapshots(
        inUserMessage id: UUID, from expansion: ACPSymbolReference.Expansion
    ) -> Int? {
        guard !expansion.snapshots.isEmpty,
              let index = transcript.messages.firstIndex(where: {
                  guard case .user(let messageID, _, _, _, _, _) = $0 else { return false }
                  return messageID == id
              }),
              case .user(let messageID, let remoteMessageID, let text, let attachments, let delegatedSource, let pastedSpans) = transcript.messages[index]
        else { return nil }
        let updated = ACPSymbolReference.attachingSnapshots(to: attachments, from: expansion)
        guard updated.map(\.symbol) != attachments.map(\.symbol) else { return nil }
        transcript.replaceMessage(at: index, with: .user(
            id: messageID, messageId: remoteMessageID, text: text, attachments: updated,
            delegatedSource: delegatedSource, pastedSpans: pastedSpans
        ))
        return index
    }

    /// True while `requestId` belongs to the latest referencing user row and its
    /// turn may be running. A relaunch restores the turn's markers but leaves the
    /// transcript idle until attach applies the broker's state, so they count too.
    /// A steered row carries no reference, so it does not end the turn that is
    /// owed the report.
    public func isFileChangeReportTurnActive(requestId: String) -> Bool {
        guard transcript.streamingState != .idle || directTurnInFlight
            || queue.contains(where: \.awaitingInterruptionResume),
              let index = transcript.fileChangeReportIndex(requestId: requestId)
        else { return false }
        return !transcript.messages[(index + 1)...].contains { message in
            guard case .user(_, _, _, let attachments, _, _) = message else { return false }
            return attachments.contains { $0.fileChangeReportRequestId != nil }
        }
    }

    /// What this row shows for `attachments`. The turn's state is read only for
    /// a reference still without a report.
    public func reportedChangesPresentation(attachments: [ACPMessage.Attachment]) -> ACPReportedChangesPresentation? {
        guard let reference = attachments.first(where: { $0.fileChangeReportRequestId != nil }),
              let requestId = reference.fileChangeReportRequestId
        else { return nil }
        let isTurnActive = reference.fileChangeReport == nil && isFileChangeReportTurnActive(requestId: requestId)
        return .make(attachments: attachments, isTurnActive: isTurnActive)
    }

    /// Points a reused user row at `requestId`, clearing any earlier report: the
    /// row describes its latest attempt, so a late report from an older one finds
    /// no row. Returns the row to persist. Nil when the row is gone or already
    /// holds this id, which a same-key resend does, keeping its report.
    func bindFileChangeReportRequest(_ requestId: String, toUserMessage id: UUID) -> Int? {
        guard let index = transcript.messages.firstIndex(where: {
            guard case .user(let messageID, _, _, _, _, _) = $0 else { return false }
            return messageID == id
        }), case .user(let messageID, let remoteMessageID, let text, let attachments, let delegatedSource, let pastedSpans) = transcript.messages[index],
        !attachments.contains(where: { $0.fileChangeReportRequestId == requestId })
        else { return nil }
        transcript.replaceMessage(at: index, with: .user(
            id: messageID,
            messageId: remoteMessageID,
            text: text,
            attachments: attachments.filter { $0.fileChangeReportRequestId == nil }
                + [.fileChangeReportReference(requestId: requestId)],
            delegatedSource: delegatedSource,
            pastedSpans: pastedSpans
        ))
        return index
    }

    public nonisolated static func removingAlasWorkspaceContext(from text: String) -> String {
        PromptProse.removingAlasWorkspaceContext(from: text)
    }

    /// Returns the set of transcript message indices that were appended or
    /// mutated by this update. Updates that only touch non-message state
    /// (model lists, mode, etc) return an empty set. The caller uses this
    /// to persist exactly the rows that changed — necessary because a
    /// `.plan` or `.toolCallUpdate` can mutate a message anywhere in the
    /// transcript, not just the trailing row.
    @discardableResult
    public func apply(
        _ update: ACPSessionUpdate,
        tracksRetryStatus: Bool = true,
        at timestamp: Date = Date(),
        worktreeRoot: String? = nil
    ) -> Set<Int> {
        // Streaming buffers can publish before noteStreamingChange records their revision.
        // Metadata updates (usage, commands, models, modes, titles) routinely
        // trail a finished turn and must not consume its next-prompt offer;
        // any state they touch that gates eligibility signals on its own.
        // A plan with content is agent output; a removal, or a plan type
        // this build cannot show, is not.
        let isPlanContent = Self.isPlanContentUpdate(update)
        switch update {
        case .availableModelsUpdate, .currentModeUpdate, .currentModelUpdate, .sessionConfigOptionsUpdate,
             .availableCommandsUpdate, .usageUpdate, .sessionInfoUpdate, .unknown, .planRemoved:
            break
        case .planUpdate where !isPlanContent:
            break
        default:
            nextPromptActivity.send()
        }
        if tracksRetryStatus {
            switch update {
            case .agentMessageChunk, .agentThoughtChunk, .toolCall, .toolCallUpdate, .plan:
                clearRetryStatus()
            case .planUpdate where isPlanContent:
                clearRetryStatus()
            default:
                break
            }
        }
        // Materialise held replay candidates in order before an update that
        // closes their message, so a suppressed short fragment (e.g. "I",
        // buffered because it is a substring of prior output) is emitted in
        // place rather than stranded in `pendingReplayCandidates` and dropped.
        // Once the boundary window has ended, flush everything (residual
        // candidates are genuine output). Within the window:
        //   • a tool call or plan closes the whole in-progress run;
        //   • an agent answer closes an in-progress thought (`lastThought()`
        //     stops at `.agent`), so flush pending thoughts ahead of it — the
        //     agent candidate itself is handled by `appendStreaming`.
        // State-only updates append no row and must NOT flush a buffered
        // chunk into a duplicate; `userMessageChunk` (via `appendUserChunk`)
        // and the thought-before-agent-answer flush (via `appendStreaming`)
        // are both deferred until the incoming chunk is known to be live
        // rather than itself a suppressed replay.
        let kindsToFlush: Set<TextMessageKind>
        if allowsStreamingBoundaryCrossing {
            kindsToFlush = [.agent, .thought]
        } else {
            switch update {
            case .toolCall, .plan, .compactionUpdate, .compactionSummaryChunk,
                 .subagentSpawned:
                kindsToFlush = [.agent, .thought]
            case .planUpdate where isPlanContent:
                kindsToFlush = [.agent, .thought]
            default:
                kindsToFlush = []
            }
        }
        let flushed = kindsToFlush.isEmpty ? [] : flushPendingReplayCandidates(kinds: kindsToFlush)
        let result: Set<Int> = { () -> Set<Int> in
        switch update {
        case .agentMessageChunk(let chunk):
            clearRestoredContextRecoveryStatus()
            let txt = text(of: chunk.content)
            // A late replay after load-replay suppression ends re-sends the
            // confirmation; like `appendStreaming`, drop what is already shown.
            // Prompts and goal controls reopen the window for fresh output.
            if !allowsStreamingBoundaryCrossing, showsGoalCommandConfirmation(txt) { return [] }
            if let notice = Self.goalCommandNotice(
                txt, currentObjective: currentGoal?.objective, clearedObjective: clearedGoalObjective
            ) {
                let flushedForNotice = flushPendingReplayCandidates()
                transcript.appendMessage(.systemNotice(id: UUID(), text: notice))
                didAppendTranscriptMessage()
                return flushedForNotice.union([transcript.messages.count - 1])
            }
            let binding = steeringMessageBinding(chunk.messageId, kind: .agent)
            let messageId = binding.id
            var flushedForAgent: Set<Int> = []
            guard let i = appendStreaming(
                text: txt,
                messageId: messageId,
                allowsStreamingBoundaryCrossing: binding.crossesBoundary,
                replayKind: .agent,
                locateByMessageId: { id in transcript.messageIndex(messageId: id, kind: .agent) },
                locateLegacy: { lastAgent() },
                replayCandidateMatches: { text in existingMessageContains(kind: .agent, text) },
                adoptContinuation: { candidate, phase, metadata in
                    messageId.flatMap {
                        adoptReplayContinuation(
                            kind: .agent, candidate: candidate, messageId: $0,
                            phase: phase, metadata: metadata)
                    }
                },
                flushedReplayIndices: &flushedForAgent,
                phase: chunk.phase,
                metadata: chunk.metadata,
                makeNew: { text, phase, metadata in
                    .agent(id: UUID(), messageId: messageId, StreamingText(text, phase: phase, metadata: metadata))
                }) else {
                return flushedForAgent
            }
            return flushedForAgent.union([i])
        case .userMessageChunk(let chunk):
            // A message between sessions is not a human turn; on the root it
            // must never claim prompt ownership (see `ACPDirectedMessage`).
            // Only its link to the child's view is kept.
            guard chunk.directed == nil else { return recordDelegationLink(from: chunk, at: timestamp) }
            guard !isEchoedSymbolExpansion(chunk.content) else { return [] }
            let txt = text(of: chunk.content)
            // Recorded as a notice, not a user row: an echo has nothing to merge into.
            guard !consumeContinuationEcho(txt) else { return [] }
            var flushedForUser: Set<Int> = []
            guard let i = appendUserChunk(
                text: txt,
                attachments: ACPSessionReference.agentSentAttachments(
                    ACPSessionRunner.attachments(of: [chunk.content])
                ),
                messageId: chunk.messageId,
                flushedReplayIndices: &flushedForUser) else {
                return []
            }
            return flushedForUser.union([i])
        case .agentThoughtChunk(let chunk):
            clearRestoredContextRecoveryStatus()
            let txt = text(of: chunk.content)
            let binding = steeringMessageBinding(chunk.messageId, kind: .thought)
            let messageId = binding.id
            var flushedForThought: Set<Int> = []
            guard let i = appendStreaming(
                text: txt,
                messageId: messageId,
                allowsStreamingBoundaryCrossing: binding.crossesBoundary,
                replayKind: .thought,
                locateByMessageId: { id in transcript.messageIndex(messageId: id, kind: .thought) },
                locateLegacy: { lastThought() },
                replayCandidateMatches: { text in existingMessageContains(kind: .thought, text) },
                adoptContinuation: { candidate, phase, metadata in
                    messageId.flatMap {
                        adoptReplayContinuation(
                            kind: .thought, candidate: candidate, messageId: $0,
                            phase: phase, metadata: metadata)
                    }
                },
                flushedReplayIndices: &flushedForThought,
                phase: chunk.phase,
                metadata: chunk.metadata,
                makeNew: { text, phase, metadata in
                    .thought(id: UUID(), messageId: messageId, StreamingText(text, phase: phase, metadata: metadata))
                }) else {
                return flushedForThought
            }
            return flushedForThought.union([i])
        case .toolCall(let payload):
            clearRestoredContextRecoveryStatus()
            // Normally the first event for a given id, so appending
            // unconditionally below is safe — except when a permission
            // request for this same id already materialized a placeholder
            // row (see `mergePermissionDecision`) before this "creation"
            // event arrived. Merge into that row instead of duplicating it.
            if transcript.toolCallIndex(toolCallId: payload.toolCallId) != nil {
                let touched = updateToolCall(id: payload.toolCallId) { tc in
                    Self.applyToolCallPayloadFields(payload, to: &tc)
                    if tc.status == "in_progress", tc.executionStartedAt == nil {
                        tc.executionStartedAt = timestamp
                    }
                }
                if let touched {
                    applyToolCallMetadata(payload.metadata)
                    let diffTouched = applyDiffStatsFromToolCallContent(payload.content ?? [], worktreeRoot: worktreeRoot)
                    return diffTouched.union([touched])
                }
            }
            transcript.appendMessage(
                .toolCall(Self.makeToolCall(from: payload, at: timestamp)),
                createdAt: timestamp)
            didAppendTranscriptMessage()
            transcript.completedOutputBoundaryMessageIds.removeAll()
            applyToolCallMetadata(payload.metadata)
            return applyDiffStatsFromToolCallContent(payload.content ?? [], worktreeRoot: worktreeRoot)
                .union([transcript.messages.count - 1])
        case .toolCallUpdate(let u):
            clearRestoredContextRecoveryStatus()
            let touched = updateToolCall(id: u.toolCallId) { tc in
                Self.applyToolCallUpdate(u, to: &tc, at: timestamp)
            }
            if touched != nil {
                applyToolCallMetadata(u.metadata)
            }
            let diffTouched = applyDiffStatsFromToolCallContent(u.content ?? [], worktreeRoot: worktreeRoot)
            return touched.map { diffTouched.union([$0]) } ?? diffTouched
        case .compactionUpdate(let update):
            clearRestoredContextRecoveryStatus()
            return applyContextCompaction(update)
        case .compactionSummaryChunk(let chunk):
            clearRestoredContextRecoveryStatus()
            return appendContextCompactionSummary(chunk)
        case .notice(let notice):
            noteBuiltInMCPRefusal(notice)
            applyNotice(notice)
            return []
        case .sessionInfoUpdate(let info):
            applySessionInfoUpdate(info, tracksRetryStatus: tracksRetryStatus)
            return []
        case .plan(let entries):
            clearRestoredContextRecoveryStatus()
            return applyChecklist(entries)
        case .planUpdate(let plan):
            planReviewCounters.count(update)
            // An identified update replaces the plan's whole content, so a
            // checklist hides the id's document and a document empties its checklist.
            if case .items(let entries) = plan.content {
                clearRestoredContextRecoveryStatus()
                let hidden = hidePlanDocuments(planId: plan.planId)
                return hidden.union(applyChecklist(entries, planId: plan.planId))
            }
            let existing = planDocumentIndex(planId: plan.planId)
            let placement = ACPPlanDocumentPlacement.decide(
                planId: plan.planId, existing: existing, latestUserIndex: transcript.latestUserMessageIndex)
            let current: ACPPlanDocument? = if case .replace(let i) = placement,
                                               case .planDocument(_, let document) = transcript.messages[i] {
                document
            } else {
                nil
            }
            guard var document = ACPPlanDocument.updated(current, planId: plan.planId, content: plan.content) else {
                return []
            }
            attachPlanFile(to: &document)
            clearRestoredContextRecoveryStatus()
            let cleared = dropChecklist(planId: plan.planId)
            switch placement {
            case .replace(let i):
                return cleared.union(replacePlanDocument(at: i, with: document))
            case .append:
                transcript.appendMessage(.planDocument(id: UUID(), document))
                didAppendTranscriptMessage()
                transcript.completedOutputBoundaryMessageIds.removeAll()
                return cleared.union([transcript.messages.count - 1])
            }
        case .planRemoved(let planId):
            planReviewCounters.count(update)
            return hidePlanDocuments(planId: planId).union(clearChecklist(planId: planId))
        case .availableModelsUpdate(let ms):
            availableModels = ms
            return []
        case .currentModeUpdate(let modeId):
            currentMode = modeId
            return []
        case .currentModelUpdate(let modelId):
            currentModel = modelId
            return []
        case .sessionConfigOptionsUpdate(let opts):
            let previousModelSource = chipState.models?.source
            availableConfigOptions = opts
            if case .configOption(let modelId) = chipState.models?.source {
                currentModel = availableConfigOptions
                    .first { $0.id == modelId }?.currentStringValue
            } else if case .configOption = previousModelSource,
                      chipState.models == nil {
                currentModel = nil
            }
            return []
        case .availableCommandsUpdate(let cmds):
            promptSuggestions = cmds
            return []
        case .usageUpdate(let info):
            // size <= 0 is unusable (divide-by-zero); treat as "no data".
            contextUsage = (info.size > 0) ? info : nil
            planReviewCounters.count(update)
            if let rateLimit = info.claudeRateLimit {
                latestClaudeRateLimit = rateLimit
            }
            return []
        case .subagentSpawned(let spawn):
            return registerSubagent(spawn, at: timestamp)
        case .subagentStateUpdate(let update):
            return applySubagentState(update, at: timestamp)
        case .asyncTask(let update):
            return applyBackgroundTask(update, ownerSessionId: remoteSessionId ?? id)
        case .cursorUpdate(let cursor):
            recordCursor(cursor)
            return []
        case .cursorCleared(let cursorId):
            cursors.remove(cursorId: cursorId)
            return []
        case .unknown:
            return []
        }
        }()
        let touched = flushed.union(result)
        // A `.plan` row is a background tick alongside whatever narration or
        // tool run is actually in progress — it must not steal or release
        // `lastContentTouchIndex` from that in-progress row. Every other
        // kind this switch can return IS real content, so excluding just
        // plan rows here (rather than allowlisting kinds) stays correct as
        // new update kinds are added. A failure incident is no content either.
        let contentTouches = touched.filter { i in
            guard transcript.messages.indices.contains(i) else { return false }
            switch transcript.messages[i] {
            case .plan, .planDocument, .failureIncident: return false
            default: return true
            }
        }
        if let latest = contentTouches.max() {
            transcript.lastContentTouchIndex = latest
        }
        return touched
    }

    private struct OMPTodoSnapshot: Decodable {
        struct Details: Decodable {
            struct Phase: Decodable {
                let tasks: [ACPMessage.PlanItem]
            }
            let storage: String
            let phases: [Phase]
        }
        let details: Details

        public init(details: Details) {
            self.details = details
        }
    }

    private func planItems(from entries: [ACPPlanEntry]) -> [ACPMessage.PlanItem] {
        let incoming = entries.map { ACPMessage.PlanItem(content: $0.content, status: $0.status) }
        guard agentId == "omp", !incoming.isEmpty else { return incoming }

        // OMP emits reminders containing only pending/in-progress todos as
        // replacement plans. Restore the full list only when that reminder
        // exactly matches the latest successful todo result in this turn.
        for message in transcript.messages.reversed() {
            if case .user = message { break }
            guard case .toolCall(let call) = message,
                  call.status == "completed",
                  call.nonEmptyName.map({ $0 == "todo" }) ?? (call.kind == "think") else { continue }
            guard let rawOutput = call.rawOutput,
                  let snapshot = try? JSONDecoder().decode(OMPTodoSnapshot.self, from: Data(rawOutput.utf8)),
                  ["session", "memory"].contains(snapshot.details.storage) else { return incoming }
            let tasks = snapshot.details.phases.flatMap(\.tasks)
            guard tasks.count > incoming.count,
                  tasks.allSatisfy({ ["pending", "in_progress", "completed", "abandoned", "blocked"].contains($0.status) }),
                  tasks.filter({ $0.status == "pending" || $0.status == "in_progress" }) == incoming else {
                return incoming
            }
            return tasks.map { task in
                var item = task
                switch item.status {
                case "abandoned": item.status = "completed"
                case "blocked": item.status = "pending"
                default: break
                }
                return item
            }
        }
        return incoming
    }

    private func applyContextCompaction(_ update: ACPCompactionUpdate) -> Set<Int> {
        let toolCallId = Self.contextCompactionToolCallId(update.compactionId)
        let content = update.summary.map { $0.map(ACPToolCallContent.content) }
        let metadata = Self.contextCompactionMetadata(
            id: update.compactionId,
            trigger: nil,
            error: update.errorWasNull ? AnyCodable(NSNull()) : update.error.map { AnyCodable($0) },
            metadata: update.metadata
        )

        if let existing = transcript.toolCallIndex(toolCallId: toolCallId) {
            return updateToolCall(id: toolCallId) { toolCall in
                toolCall.status = update.status
                toolCall.metadata = Self.mergeMetadata(toolCall.metadata, metadata)
                if update.summaryWasProvided {
                    Self.applyToolCallContent(
                        items: update.summaryWasNull ? [] : (content ?? []),
                        isFinal: Self.isFinalStatus(toolCall.status),
                        rawOutputAssets: [],
                        rawOutputChanged: false,
                        metadataChanged: true,
                        to: &toolCall)
                }
            }.map { [$0] } ?? [existing]
        }

        let items = content ?? []
        let raw = Self.flatten(items)
        transcript.appendMessage(.toolCall(.init(
            toolCallId: toolCallId,
            title: "Compacting context",
            kind: "context_compaction",
            status: update.status,
            content: Self.stripWrappingFence(raw, isFinal: Self.isFinalStatus(update.status)),
            preview: Self.previewLine(raw),
            metadata: metadata
        )))
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
        return [transcript.messages.count - 1]
    }

    private func appendContextCompactionSummary(_ chunk: ACPCompactionSummaryChunk) -> Set<Int> {
        let toolCallId = Self.contextCompactionToolCallId(chunk.compactionId)
        guard let index = updateToolCall(id: toolCallId, { toolCall in
            let chunkText = text(of: chunk.content)
            guard !chunkText.isEmpty else { return }
            toolCall.replaceContent(toolCall.content + chunkText)
            toolCall.preview = Self.previewLine(toolCall.content)
        }) else {
            return []
        }
        return [index]
    }

    /// Applies a live ACP `notice`. Coalesces a visually identical
    /// consecutive notice (same severity/title/description — `_meta` is
    /// excluded, since it carries no displayed content) into a no-op so a
    /// chatty agent re-sending the same event with a bumped timestamp
    /// doesn't restart its auto-dismiss timer or flash the banner.
    ///
    /// A pinned `warning`/`error` notice stays visible until the user
    /// dismisses it, so a different notice arriving in the meantime queues
    /// behind it (latest arrival wins the single slot) instead of silently
    /// clobbering something the user hasn't acknowledged — there's no id/ack
    /// to recover a dropped notice with. The queued notice takes over once
    /// the pinned one clears, either by dismissal or its own auto-dismiss.
    /// A Claude session that a managed `disableSideloadFlags` started without
    /// the built-in server says so on a notice, and no hello will ever come.
    private func noteBuiltInMCPRefusal(_ notice: ACPSessionNotice) {
        guard builtInMCPRegistration != .registered,
              let name = mcpAttachmentSummary?.statuses.first(where: { $0.id == BuiltInAlasMCP.statusId })?.name,
              notice.mcpServersRefusedBySideloadPolicy.contains(name)
        else { return }
        builtInMCPPolicyBlock = .sideloadDisabled
        builtInMCPRegistration = .notRegistered
        onBuiltInMCPPolicyBlock?()
    }

    private func applyNotice(_ notice: ACPSessionNotice) {
        if let active = activeNotice, active.isVisuallyIdentical(to: notice) { return }
        if let active = activeNotice, !active.severity.behavesAsInfo {
            pendingNotice = notice
            return
        }
        pendingNotice = nil
        showNotice(notice)
    }

    private func showNotice(_ notice: ACPSessionNotice) {
        noticeAutoDismissTask?.cancel()
        activeNotice = notice
        guard notice.severity.behavesAsInfo else { return }
        noticeAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, self?.activeNotice == notice else { return }
            self?.advanceNoticeQueue()
        }
    }

    /// Clears the active notice and, if one queued up behind it, promotes
    /// it through the normal `showNotice` path (so it gets its own
    /// auto-dismiss timer if it's info-like).
    private func advanceNoticeQueue() {
        activeNotice = nil
        guard let queued = pendingNotice else { return }
        pendingNotice = nil
        showNotice(queued)
    }

    /// User-initiated dismissal of the active notice (the composer banner's
    /// close button). Also cancels any pending auto-dismiss for it.
    public func dismissActiveNotice() {
        noticeAutoDismissTask?.cancel()
        noticeAutoDismissTask = nil
        advanceNoticeQueue()
    }

    public static func contextCompactionToolCallId(_ id: String) -> String {
        "context-compaction:\(id)"
    }

    private static func contextCompactionMetadata(
        id: String,
        trigger: String?,
        error: AnyCodable?,
        metadata: AnyCodable?
    ) -> AnyCodable {
        var facts: [String: AnyCodable] = ["version": AnyCodable(1)]
        facts["id"] = AnyCodable(id)
        if let trigger { facts["trigger"] = AnyCodable(trigger) }
        if let error { facts["error"] = error }
        if let metadata = metadata?.value as? [String: AnyCodable] {
            for key in ["preTokens", "postTokens", "durationMs"] {
                if let value = metadata[key] { facts[key] = value }
            }
        }
        return AnyCodable(["contextCompaction": AnyCodable(facts)])
    }

    /// Merges the decoded `_meta.permission` presentation and the user's
    /// (or auto-run's) decision into the matching persisted tool call, so a
    /// rehydrated transcript still carries the title/reason/chosen-option
    /// context that drove the now-resolved prompt. Returns the touched
    /// index for the caller to persist, or `nil` when there is nothing
    /// worth persisting (no `_meta`, no MCP server name, no recorded
    /// decision, no proposed patch). A request's patches become the row's
    /// proposed `diffs` unless its tool call already reported written ones.
    ///
    /// When no row exists yet, materializes one from the permission
    /// request's own `toolCall` snapshot instead of dropping the facts:
    /// some adapters announce a call solely via `session/request_permission`
    /// and never separately send a `tool_call`, only later
    /// `tool_call_update`s — which `updateToolCall` ignores when no row
    /// exists, so the facts would otherwise vanish (memory-only) with
    /// nothing to persist them. A materialized row is still updated
    /// normally — merged in place, not duplicated — by any `tool_call`/
    /// `tool_call_update` that does arrive afterward for the same id; see
    /// the existing-row guard in the `.toolCall` apply case.
    /// `wasCancelled` reflects the actual `session/request_permission`
    /// outcome, not merely "no option was chosen" — a `.selected` outcome
    /// whose id somehow doesn't match any offered option also has no
    /// `chosenOption`, and must not be materialized as canceled.
    @MainActor
    public func mergePermissionDecision(
        toolCall: ACPPermissionToolCall,
        presentation: ACPPermissionPresentation?,
        chosenOption: ACPPermissionOption?,
        mcpServerName: String?,
        wasCancelled: Bool,
        subagentSessionId: String? = nil
    ) -> Int? {
        let toolCallId = toolCall.toolCallId
        let facts = Self.permissionDecisionMetadata(
            presentation: presentation, chosenOption: chosenOption, mcpServerName: mcpServerName
        )
        let proposed = ACPToolCallDiff.diffs(in: toolCall.content ?? [], source: .permissionRequest)
        // A cancellation is itself worth persisting — the row's status
        // going stale is a correctness issue, independent of whether the
        // adapter also attached any `_meta.permission` presentation. So is
        // a proposed patch: it is the only record of what was approved.
        guard facts != nil || wasCancelled || !proposed.isEmpty else { return nil }
        // The request named a registered child's session, not the root —
        // its resulting row belongs in that child's own transcript. See
        // `ACPSubagentRun.mergePermissionDecision`.
        if let subagentSessionId, let run = subagents[subagentSessionId] {
            return run.mergePermissionDecision(toolCall: toolCall, facts: facts, wasCancelled: wasCancelled)
        }
        if let index = updateToolCall(id: toolCallId, { tc in
            if let facts { tc.metadata = Self.mergeMetadata(tc.metadata, facts) }
            Self.mergeProposedDiffs(from: toolCall.content, into: &tc)
            // `$/cancel_request` cancellation (unlike Stop) never routes
            // through cancelInFlightToolCalls(), so an already-existing row
            // for a canceled permission would otherwise sit indefinitely
            // "pending"/"in_progress" with nothing left to ever touch it.
            if wasCancelled, tc.status == "pending" || tc.status == "in_progress" {
                tc.status = "canceled"
                if tc.executionStartedAt != nil, tc.executionFinishedAt == nil {
                    tc.executionFinishedAt = Date()
                }
            }
        }) {
            return index
        }
        return materializeToolCall(
            fromPermission: toolCall, facts: facts, wasCancelled: wasCancelled, proposed: proposed)
    }

    /// Stores a permission request's patches on `tc` as its proposed diffs,
    /// unless the row already has diffs its tool call reported: a written
    /// change outranks the proposal. Returns whether `tc.diffs` changed.
    /// Shared with `ACPSubagentRun`.
    @discardableResult
    static func mergeProposedDiffs(from items: [ACPToolCallContent]?, into tc: inout ACPMessage.ToolCall) -> Bool {
        let proposed = ACPToolCallDiff.diffs(in: items ?? [], source: .permissionRequest)
        guard !proposed.isEmpty, tc.diffs.allSatisfy({ $0.source == .permissionRequest }),
              tc.diffs != proposed else { return false }
        tc.diffs = proposed
        return true
    }

    /// Appends a placeholder tool-call row from a permission request's own
    /// `toolCall` snapshot, carrying `facts` as its metadata when present
    /// (a cancellation with no other facts still materializes, just with
    /// `metadata == nil`). See `mergePermissionDecision`.
    ///
    /// `wasCancelled` overrides the row's status to `"canceled"`: a Stop or
    /// `$/cancel_request` sweeps existing in-flight rows to that status via
    /// `cancelInFlightToolCalls()` before the permission continuation
    /// resumes, so a row this call first materializes afterward would
    /// otherwise escape that sweep and sit as indefinitely "pending".
    private func materializeToolCall(
        fromPermission toolCall: ACPPermissionToolCall, facts: AnyCodable?, wasCancelled: Bool,
        proposed: [ACPToolCallDiff]
    ) -> Int {
        let items = toolCall.content ?? []
        let raw = Self.flatten(items)
        let status = wasCancelled ? "canceled" : (toolCall.status ?? "pending")
        let full = Self.stripWrappingFence(raw, isFinal: Self.isFinalStatus(status))
        // Merge the snapshot's own `_meta` (terminal info, is_mcp_tool_call,
        // etc. — whatever the adapter actually sent on this toolCall) with
        // the synthesized permission facts, matching the normal `.toolCall`
        // creation path rather than discarding it: a later update that
        // omits metadata (common — adapters usually send it once) would
        // otherwise have nothing to restore those fields from.
        let metadata: AnyCodable?
        if let raw = toolCall.metadata, let facts {
            metadata = Self.mergeMetadata(raw, facts)
        } else {
            metadata = facts ?? toolCall.metadata
        }
        transcript.appendMessage(.toolCall(.init(
            toolCallId: toolCall.toolCallId,
            title: toolCall.title ?? toolCall.toolCallId,
            kind: toolCall.kind,
            status: status,
            content: full,
            preview: Self.previewLine(full),
            contentLanguage: Self.wrappingFenceLanguage(raw),
            rawInput: Self.metadataString(toolCall.rawInput),
            rawOutput: Self.metadataString(toolCall.rawOutput),
            metadata: metadata,
            assets: Self.mergeAssets(Self.extractAssets(items), Self.extractRawOutputAssets(toolCall.rawOutput)),
            locations: toolCall.locations?.map(\.path) ?? [],
            // Matches the .toolCall creation path: without this, an
            // adapter that reports the permission snapshot itself as
            // already in_progress (and never sends a separate .toolCall)
            // would reach a final .toolCallUpdate with executionStartedAt
            // still nil — which refuses to set executionFinishedAt either,
            // permanently losing the call's duration.
            executionStartedAt: status == "in_progress" ? Date() : nil,
            name: toolCall.name,
            diffs: proposed)))
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
        applyToolCallMetadata(toolCall.metadata)
        return transcript.messages.count - 1
    }

    private static func permissionDecisionMetadata(
        presentation: ACPPermissionPresentation?,
        chosenOption: ACPPermissionOption?,
        mcpServerName: String?
    ) -> AnyCodable? {
        var facts: [String: AnyCodable] = [:]
        if let presentation {
            facts["version"] = AnyCodable(1)
            if let title = presentation.title { facts["title"] = AnyCodable(title) }
            if let description = presentation.description { facts["description"] = AnyCodable(description) }
            facts["defaultToNo"] = AnyCodable(presentation.defaultToNo)
        }
        if let mcpServerName { facts["mcpServerName"] = AnyCodable(mcpServerName) }
        if let chosenOption {
            var decision: [String: AnyCodable] = [
                "optionId": AnyCodable(chosenOption.optionId),
                "kind": AnyCodable(chosenOption.kind),
            ]
            if let description = chosenOption.presentationDescription {
                decision["description"] = AnyCodable(description)
            }
            facts["decision"] = AnyCodable(decision)
        }
        guard !facts.isEmpty else { return nil }
        return AnyCodable(["permission": AnyCodable(facts)])
    }

    /// Materialise held replay candidates of the given `kinds` as new rows
    /// (in a stable order), removing them from the buffer. Returns the
    /// indices appended so the caller can persist them. Called when the
    /// current text message closes (a row-appending update), the boundary
    /// window ends, or the turn completes, so a suppressed short fragment is
    /// never stranded and dropped.
    ///
    /// A candidate whose accumulated text exactly reproduces a complete
    /// existing message of its kind is a pure full replay that never
    /// diverged — it is dropped rather than materialised, preserving replay
    /// suppression. A candidate that merely coincided with a *substring* of a
    /// longer message (a genuine one-chunk reply like "OK" against an
    /// existing "OK done.") is materialised.
    @discardableResult
    private func flushPendingReplayCandidates(kinds: Set<TextMessageKind> = [.agent, .thought]) -> Set<Int> {
        guard !pendingReplayCandidates.isEmpty else { return [] }
        var indices: Set<Int> = []
        // Compare full-replay equality only against messages that existed
        // before this flush, so two distinct held chunks with identical text
        // (two one-chunk "OK" replies) don't collapse — the first materialised
        // row must not make the second look like a replay of it.
        let preFlushCount = transcript.messages.count
        let orderedKeys = pendingReplayCandidates.keys.sorted {
            (pendingReplayCandidates[$0]?.arrivalOrder ?? 0) < (pendingReplayCandidates[$1]?.arrivalOrder ?? 0)
        }
        for key in orderedKeys {
            guard kinds.contains(key.kind), let candidate = pendingReplayCandidates[key] else { continue }
            pendingReplayCandidates.removeValue(forKey: key)
            if existingMessageEquals(kind: key.kind, candidate.display, before: preFlushCount)
                || existingMessageEquals(kind: key.kind, candidate.raw, before: preFlushCount) {
                continue // pure full replay — keep suppressed
            }
            let message: ACPMessage
            switch key.kind {
            case .agent:
                message = .agent(id: UUID(), messageId: key.messageId, StreamingText(candidate.display, phase: candidate.phase, metadata: candidate.metadata))
            case .thought:
                message = .thought(id: UUID(), messageId: key.messageId, StreamingText(candidate.display, phase: candidate.phase, metadata: candidate.metadata))
            case .user:
                continue
            }
            transcript.appendMessage(message)
            didAppendTranscriptMessage()
            indices.insert(transcript.messages.count - 1)
        }
        return indices
    }

    /// Whether some message of `kind` in `transcript.messages[..<upperBound]`
    /// has value exactly equal to `text` — i.e. `text` reproduces that
    /// complete message (a full replay). `upperBound` excludes rows appended
    /// during the current flush so repeated identical outputs are preserved.
    private func existingMessageEquals(kind: TextMessageKind, _ text: String, before upperBound: Int) -> Bool {
        let end = min(upperBound, transcript.messages.count)
        guard end > 0 else { return false }
        return transcript.messages[..<end].contains { message in
            switch (kind, message) {
            case (.agent, .agent(_, _, let buf)),
                 (.thought, .thought(_, _, let buf)):
                return buf.value == text
            default:
                return false
            }
        }
    }

    public func applySuppressedReplaySideEffects(_ update: ACPSessionUpdate) -> Set<Int> {
        let dirty: Set<Int>
        // Rows this update MATCHES but does not itself mutate — ordinary
        // content is trusted as already fully hydrated during suppressed
        // replay, so it is never re-applied here, only located. Without
        // this, replaying a run of already-persisted user/agent/thought/
        // plan rows would leave the cursor exactly where it was, and a
        // LATER recovered row (e.g. a subagent spawn whose write never
        // reached SQLite) would insert before them instead of after.
        // Read-only lookups, so a miss just leaves the cursor unmoved
        // rather than risking a wrong mutation.
        var matchedIndex: Int?
        // Rows touched alongside the resolved one, left out of the cursor.
        var sideDirty: Set<Int> = []
        switch update {
        case .toolCall(let payload):
            guard let touched = updateToolCall(id: payload.toolCallId, { tc in
                Self.applyToolCallPayloadFields(payload, to: &tc)
            }) else { return [] }
            applyToolCallMetadata(payload.metadata, replaying: true)
            dirty = [touched]
        case .toolCallUpdate(let update):
            guard let touched = updateToolCall(id: update.toolCallId, { tc in
                Self.applyToolCallUpdateFields(update, to: &tc, allowFinalSnapshotReplacement: false)
            }) else { return [] }
            applyToolCallMetadata(update.metadata, replaying: true)
            dirty = [touched]
        case .subagentSpawned(let spawn):
            // Registration is keyed by child session id, so a replayed
            // spawn for a child already restored from SQLite merges into
            // it rather than duplicating its row — and a child whose row
            // never made it to disk is genuinely missing, so adding it
            // here is what keeps its later updates routable.
            dirty = registerSubagent(spawn, flushingReplayCandidates: false)
        case .subagentStateUpdate(let update):
            // A terminal state that the previous process never committed
            // arrives only in this replay. Dropping it would leave the row
            // spinning against a child that finished long ago.
            dirty = applySubagentState(update, replaying: true)
        case .asyncTask(let update):
            dirty = applyBackgroundTask(update, ownerSessionId: remoteSessionId ?? id)
        case .agentMessageChunk(let chunk):
            dirty = []
            // A `/goal` confirmation is persisted as a notice, not an agent row;
            // older builds stored it as agent text, so take whichever is first.
            matchedIndex = chunk.messageId.flatMap { transcript.messageIndex(messageId: $0, kind: .agent) }
                ?? [goalCommandNoticeIndex(text(of: chunk.content), atOrAfter: suppressedReplayInsertionCursor),
                    firstIdLessMatch(of: .agent, atOrAfter: suppressedReplayInsertionCursor)].compactMap { $0 }.min()
        case .agentThoughtChunk(let chunk):
            dirty = []
            matchedIndex = chunk.messageId
                .flatMap { transcript.messageIndex(messageId: $0, kind: .thought) }
                ?? firstIdLessMatch(of: .thought, atOrAfter: suppressedReplayInsertionCursor)
        case .userMessageChunk(let chunk):
            guard chunk.directed == nil else { return recordDelegationLink(from: chunk) }
            dirty = []
            matchedIndex = chunk.messageId
                .flatMap { transcript.messageIndex(messageId: $0, kind: .user) }
                ?? replayedUserTurnMatch(chunk.content, atOrAfter: suppressedReplayInsertionCursor)
            if let messageId = chunk.messageId, let matchedIndex,
               case .user(let row, _, _, _, _, _) = transcript.messages[matchedIndex] {
                suppressedReplayUserRow = (messageId, row)
            }
        case .cursorUpdate(let cursor):
            // The stored row may never have learned the agent's id for its
            // message, so the cursor takes the row its message matched.
            if let matched = suppressedReplayUserRow,
               cursor.anchor == .init(entity: .userMessage(matched.messageId), position: .before) {
                recordCursor(cursor, userRow: matched.row)
            } else {
                recordCursor(cursor)
            }
            return []
        case .cursorCleared(let cursorId):
            cursors.remove(cursorId: cursorId)
            return []
        case .plan:
            dirty = []
            matchedIndex = firstPlanMatch(atOrAfter: suppressedReplayInsertionCursor)
        case .planUpdate(let plan):
            // As live, the update replaces the id's other kind of content.
            // Those rows can sit anywhere, so they do not move the cursor.
            if case .items = plan.content {
                dirty = []
                sideDirty = hidePlanDocuments(planId: plan.planId)
                // A repeated snapshot keeps the row its id already holds in
                // this turn instead of consuming the next persisted checklist.
                if let mapped = checklistRowIndex(planId: plan.planId),
                   transcript.messages.replayedTurnRange(before: suppressedReplayInsertionCursor)?.contains(mapped) == true {
                    matchedIndex = mapped
                    break
                }
                matchedIndex = firstPlanMatch(atOrAfter: suppressedReplayInsertionCursor)
                if let matchedIndex, case .plan(let rowId, _) = transcript.messages[matchedIndex] {
                    checklistRowIds[plan.planId] = rowId
                }
                break
            }
            // Sessions saved before `plan` was declared hold the agent's
            // message fallback instead of a row, so a miss adds nothing.
            guard let i = planDocumentIndex(planId: plan.planId, replayingAt: suppressedReplayInsertionCursor),
                  case .planDocument(_, let current) = transcript.messages[i],
                  var document = ACPPlanDocument.updated(current, planId: plan.planId, content: plan.content)
            else { return [] }
            attachPlanFile(to: &document)
            matchedIndex = i
            dirty = replacePlanDocument(at: i, with: document)
            sideDirty = dropChecklist(planId: plan.planId)
        case .planRemoved(let planId):
            // A cleared checklist row is persisted as it is, and replay never
            // rewrites checklists, so clearing one here could not be undone
            // by a later snapshot of the same id.
            dirty = hidePlanDocuments(planId: planId)
        default:
            return []
        }
        // Advances past whichever row this update itself resolved to
        // (matched OR recovered), so a LATER recovered row — a subagent
        // spawn whose own write never reached SQLite while later messages
        // did — inserts at the correct chronological position instead of
        // the tail. See `registerSubagent`. `dirty.min()`, not `.max()`:
        // `registerSubagent`'s own dirty set spans the recovered row AND
        // every later row re-persisted because the insertion shifted its
        // position — the cursor must land right after the recovered row
        // itself, not after that whole shifted (already-reconciled) tail.
        if let touchedIndex = dirty.min() ?? matchedIndex {
            suppressedReplayInsertionCursor = max(suppressedReplayInsertionCursor, touchedIndex + 1)
        }
        return dirty.union(sideDirty)
    }

    public func beginSuppressedReplaySideEffects() {
        replayCreatedMetadataTerminalIds.removeAll()
        suppressedReplayInsertionCursor = 0
        suppressedReplayUserRow = nil
        replayedContinuationEcho = nil
        for run in subagents.values {
            run.beginReplayReconciliation()
            // Whatever the replay resends is history, and whatever an
            // earlier connection reported is no longer confirmed.
            run.markObservationsHistorical()
        }
    }

    public func endSuppressedReplaySideEffects() {
        replayCreatedMetadataTerminalIds.removeAll()
        suppressedReplayInsertionCursor = 0
        suppressedReplayUserRow = nil
        replayedContinuationEcho = nil
        for run in subagents.values { run.endReplayReconciliation() }
    }

    public static func applyToolCallPayloadFields(
        _ payload: ACPToolCallPayload,
        to tc: inout ACPMessage.ToolCall
    ) {
        let canReplaceSnapshot = !Self.isFinalStatus(tc.status)
        if canReplaceSnapshot {
            tc.title = payload.title
            tc.kind = payload.kind
        }
        // Unlike title/kind/status, `name` is presentation metadata only —
        // stable across a call's lifetime per spec — so apply it whenever
        // present even onto an already-finalized snapshot. Otherwise a
        // session/load replay of a call persisted by an older build (no
        // stored name) would silently drop the name the adapter now
        // supplies, matching how `metadata` below is already unconditional.
        if let name = payload.name { tc.name = name }
        if canReplaceSnapshot {
            tc.status = payload.status
        }
        if canReplaceSnapshot, let locations = payload.locations { tc.locations = locations.map(\.path) }
        if canReplaceSnapshot, let rawInput = payload.rawInput { tc.rawInput = Self.metadataString(rawInput) }
        var rawOutputAssets: [ACPMessage.ToolCallAsset] = []
        if (canReplaceSnapshot || Self.isFinalStatus(payload.status)), let rawOutput = payload.rawOutput {
            tc.rawOutput = Self.metadataString(rawOutput)
            rawOutputAssets = Self.extractRawOutputAssets(rawOutput)
            tc.assets = Self.mergeAssets(tc.assets, rawOutputAssets)
        }
        if let metadata = payload.metadata {
            tc.metadata = Self.mergeMetadata(tc.metadata, metadata)
            tc.terminalIds = Self.mergeTerminalIds(
                tc.terminalIds,
                Self.extractMetadataTerminalIds(metadata, includeExit: payload.content == nil))
        }
        tc.recordMCPTool(rawInput: payload.rawInput)

        guard let items = payload.content else { return }
        tc.childSessionIds = Self.mergeChildSessionIds(tc.childSessionIds, items)
        if !canReplaceSnapshot {
            tc.terminalIds = Self.mergeTerminalIds(
                tc.terminalIds,
                Self.extractTerminalIds(items))
            if Self.isFinalStatus(payload.status) {
                tc.assets = Self.mergeAssets(tc.assets, Self.extractAssets(items))
            }
            return
        }
        Self.applyToolCallContent(
            items: items,
            isFinal: Self.isFinalStatus(payload.status),
            rawOutputAssets: rawOutputAssets,
            rawOutputChanged: payload.rawOutput != nil,
            metadataChanged: payload.metadata != nil,
            to: &tc)
    }

    /// Apply a `tool_call`/`tool_call_update` content payload to `tc`,
    /// taking the suffix-only fast path when the new flattened raw content
    /// is a prefix-extension of the previously applied one.
    ///
    /// Adapters that stream tool output re-emit the full cumulative content
    /// on every update, so the i-th update carries ~i/k · m bytes and the
    /// naive full-reprocess path is O(m·k) total work. Here we cache the
    /// last fully-applied flattened raw content on `tc` and:
    ///
    /// - When `raw` equals the cache AND `isFinal` is unchanged: nothing
    ///   changed, skip all content reprocessing (no `replaceContent`, no
    ///   `previewLine`, no fence strip, no asset/terminal scan).
    /// - When the cache is a non-empty prefix of `raw`, the previous apply
    ///   was not `isFinal`, and items are append-only: suffix-only fast
    ///   path. The new stripped-raw body is `appliedStrippedRaw + suffix`
    ///   (with the opening-fence-unterminated boundary adjustment); the
    ///   `isFinal` trailing-fence strip runs on the single final update.
    ///   `preview` and `contentLanguage` depend only on the first line,
    ///   so they are computed once and reused. Assets and terminal ids are
    ///   scanned only over the items beyond `tc.appliedItemCount`;
    ///   `mergeAssets`/`mergeTerminalIds` dedup.
    /// - Otherwise (first apply, divergent content, appending to a
    ///   finalized snapshot, or post-truncation restore): full reprocess,
    ///   exactly the legacy path, and refresh the cache.
    ///
    /// `isFinal` is computed by the caller from the relevant status field
    /// (`tc.status` for `toolCallUpdate`, `payload.status` for the initial
    /// `toolCall`) so the trailing-fence strip matches the legacy semantics.
    private static func applyToolCallContent(
        items: [ACPToolCallContent],
        isFinal: Bool,
        rawOutputAssets: [ACPMessage.ToolCallAsset],
        rawOutputChanged: Bool,
        metadataChanged: Bool,
        to tc: inout ACPMessage.ToolCall
    ) {
        // Before any fast path: a changed patch can flatten to the same text.
        // Content without a patch leaves the stored diffs alone.
        let fresh = ACPToolCallDiff.diffs(in: items, source: .toolCall)
        if !fresh.isEmpty { tc.diffs = fresh }
        let raw = Self.flatten(items)
        let prefixItemsUnchanged = Self.prefixItemsUnchanged(
            items: items, snapshot: tc.appliedItemsSnapshot, count: tc.appliedItemCount)
        if let prev = tc.appliedRawContent, raw == prev,
           items.count == tc.appliedItemCount, prefixItemsUnchanged {
            if isFinal == tc.appliedIsFinal && !rawOutputChanged && rawOutputAssets.isEmpty && !metadataChanged {
                // Content unchanged, item count unchanged, prefix items
                // unchanged, same isFinal, no rawOutput change, AND no
                // metadata change — nothing to do for the content body.
                // `rawOutputChanged` / `metadataChanged` guard the cases
                // where the update carried a new `rawOutput` or `_meta`
                // that changed terminal ids / assets even though the
                // flattened text is identical: the caller already merged
                // the new values, but the old terminal ids / stale image
                // are still in `tc.terminalIds` / `tc.assets`. Full
                // reprocess rebuilds from the current content + metadata
                // + rawOutput, matching the legacy semantics.
                // Item-count + prefix-items guards: `flatten` ignores
                // images/resource-links/terminals, so equal flattened text
                // does NOT imply the structured items are the same.
                return
            }
            // Same content but `isFinal` flipped (e.g. status transitioned to
            // completed without the body changing): the trailing-fence strip
            // may need to run. Full reprocess is safe and rare (one update
            // per tool call at most).
            Self.reprocessToolCallContentFull(
                raw: raw, items: items, isFinal: isFinal,
                rawOutputAssets: rawOutputAssets, to: &tc)
            return
        }
        if let prev = tc.appliedRawContent, !prev.isEmpty, raw.hasPrefix(prev),
           !tc.appliedIsFinal,
           items.count >= tc.appliedItemCount,
           prefixItemsUnchanged,
           !metadataChanged,
           !Self.previousRawWasPartialFence(prev) {
            // Suffix-only fast path. The new flattened raw is the previous
            // one with `suffix` appended; `appliedStrippedRaw` is the body
            // after opening-fence removal. We extend that body by the suffix
            // (handling the Case where the opening fence line arrived
            // unterminated in the previous chunk) and, if `isFinal`, apply
            // the trailing-fence strip to the resulting body.
            //
            // `prefixItemsUnchanged` guard: if any of the first
            // `appliedItemCount` items changed (in-place replacement, or a
            // terminal inserted before the text item), the suffix path's
            // `newItemSlice` would miss the structured change. Fall to full
            // reprocess so `extractAssets`/`extractTerminalIds` see the
            // current items.
            //
            // `previousRawWasPartialFence` guard: if the previous raw was a
            // PARTIAL opening fence (e.g. "``" — not yet a complete fence
            // line), `stripWrappingFence` did NOT strip it, so
            // `appliedStrippedRaw` still contains the partial fence. The
            // suffix might complete the fence line, which the legacy full
            // reprocess would now recognize and strip. Fall to full
            // reprocess in that case.
            let suffix = String(raw.dropFirst(prev.count))
            // When the opening fence is unterminated, `appliedStrippedRaw`
            // is empty and `extendStrippedRaw` needs the previous raw
            // fence line to re-validate. Otherwise it appends to
            // `appliedStrippedRaw` (the stripped body).
            let extendBase = tc.appliedOpeningFenceUnterminated ? prev : tc.appliedStrippedRaw
            let (newStrippedRaw, unterminated, needsFullReprocess) = Self.extendStrippedRaw(
                previousRaw: extendBase,
                suffix: suffix,
                openingFenceUnterminated: tc.appliedOpeningFenceUnterminated)
            if needsFullReprocess {
                Self.reprocessToolCallContentFull(
                    raw: raw, items: items, isFinal: isFinal,
                    rawOutputAssets: rawOutputAssets, to: &tc)
                return
            }
            let newStripped: String
            if isFinal && tc.appliedOpeningFenceStripped {
                // Only strip a trailing fence line when an opening fence
                // was actually recognized. Ordinary tool output whose
                // final line happens to be "```" must NOT be dropped —
                // `stripWrappingFence` guards the same way.
                newStripped = Self.stripTrailingFenceLine(newStrippedRaw)
            } else {
                newStripped = newStrippedRaw
            }
            tc.replaceContent(newStripped)
            tc.isContentTruncated = false
            // Refresh `preview`/`contentLanguage` when the first line is
            // still incomplete. `previewLine` is the first non-empty line;
            // once the first line is complete (followed by a newline or
            // EOF), the preview is stable. But if the previous preview was
            // derived from a partial first line (e.g. "bui" from "bui"),
            // and the suffix extends that first line (e.g. "lding\n..."),
            // the preview must be recomputed. Detect this: if the previous
            // `appliedStrippedRaw` had no newline, the first line was
            // incomplete and we recompute. Once a newline exists in
            // `appliedStrippedRaw`, the first line is stable.
            if tc.preview == nil || !Self.firstLineIsComplete(tc.appliedStrippedRaw) {
                tc.preview = Self.previewLine(newStripped)
            }
            if tc.contentLanguage == nil || !Self.firstLineIsComplete(tc.appliedStrippedRaw) {
                tc.contentLanguage = Self.wrappingFenceLanguage(raw)
            }
            let newItemSlice: [ACPToolCallContent]
            if tc.appliedItemCount < items.count {
                newItemSlice = Array(items[tc.appliedItemCount..<items.count])
            } else {
                newItemSlice = []
            }
            tc.terminalIds = Self.mergeTerminalIds(
                Self.mergeTerminalIds(
                    tc.terminalIds,
                    Self.extractTerminalIds(newItemSlice)),
                Self.extractMetadataTerminalIds(tc.metadata, includeExit: false))
            let preservedRawOutputAssets = rawOutputAssets.isEmpty
                ? Self.extractStoredRawOutputAssets(tc.rawOutput, existingAssets: tc.assets)
                : rawOutputAssets
            // Preserve content assets from items already processed (they
            // may still be present in the cumulative snapshot even when
            // `newItemSlice` is empty — e.g. an image item that stays while
            // a text item grows in place). Merge the existing image/resource
            // assets with the new ones; `mergeAssets` dedups by value.
            let existingContentAssets = Self.contentAssetsFromItems(
                items, prefix: tc.appliedItemCount)
            tc.assets = Self.mergeAssets(
                Self.mergeAssets(existingContentAssets, Self.extractAssets(newItemSlice)),
                preservedRawOutputAssets)
            tc.appliedRawContent = raw
            tc.appliedItemCount = items.count
            tc.appliedIsFinal = isFinal
            tc.appliedStrippedRaw = newStrippedRaw
            tc.appliedOpeningFenceUnterminated = unterminated
            tc.appliedItemsSnapshot = Self.withoutBlobBytes(items)
            return
        }
        Self.reprocessToolCallContentFull(
            raw: raw, items: items, isFinal: isFinal,
            rawOutputAssets: rawOutputAssets, to: &tc)
    }

    /// Full reprocess path: the legacy behaviour, plus refresh the
    /// `appliedRawContent`/`appliedItemCount`/`appliedIsFinal`/
    /// `appliedStrippedRaw`/`appliedOpeningFenceUnterminated` cache so the
    /// next update can take the suffix-only fast path. Extracted from
    /// `applyToolCallPayloadFields`/`applyToolCallUpdateFields` so both
    /// share one implementation.
    private static func reprocessToolCallContentFull(
        raw: String,
        items: [ACPToolCallContent],
        isFinal: Bool,
        rawOutputAssets: [ACPMessage.ToolCallAsset],
        to tc: inout ACPMessage.ToolCall
    ) {
        let full = Self.stripWrappingFence(raw, isFinal: isFinal)
        tc.replaceContent(full)
        tc.isContentTruncated = false
        tc.preview = Self.previewLine(full)
        tc.contentLanguage = Self.wrappingFenceLanguage(raw)
        tc.terminalIds = Self.mergeTerminalIds(
            Self.extractTerminalIds(items),
            Self.extractMetadataTerminalIds(tc.metadata, includeExit: false))
        let preservedRawOutputAssets = rawOutputAssets.isEmpty
            ? Self.extractStoredRawOutputAssets(tc.rawOutput, existingAssets: tc.assets)
            : rawOutputAssets
        tc.assets = Self.mergeAssets(Self.extractAssets(items), preservedRawOutputAssets)
        tc.appliedRawContent = raw
        tc.appliedItemCount = items.count
        tc.appliedIsFinal = isFinal
        // Derive the stripped-raw (opening fence removed, trailing fence
        // NOT removed) and whether the opening fence line is still
        // unterminated. `stripWrappingFence` with isFinal=false returns
        // exactly the stripped-raw; if the raw starts with an opening
        // fence and has no newline, the stripped-raw is empty and the
        // fence is unterminated.
        let strippedRaw = Self.stripWrappingFence(raw, isFinal: false)
        tc.appliedStrippedRaw = strippedRaw
        tc.appliedOpeningFenceUnterminated = Self.openingFenceUnterminated(
            raw: raw, strippedRaw: strippedRaw)
        // Track whether an opening fence was actually stripped: the
        // suffix path's trailing-fence strip must only run when the
        // opening fence was recognized.
        let firstLine = raw.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? raw
        tc.appliedOpeningFenceStripped = Self.isOpeningFence(firstLine)
        tc.appliedItemsSnapshot = Self.withoutBlobBytes(items)
    }

    /// Comparison ignores a blob's bytes, so the snapshot need not keep them alive.
    private static func withoutBlobBytes(_ items: [ACPToolCallContent]) -> [ACPToolCallContent] {
        items.map { item in
            guard case .content(.blobResource(let uri, let mime, _)) = item else { return item }
            return .content(.blobResource(uri: uri, mimeType: mime, blob: ""))
        }
    }

    /// Whether the first `count` items of `items` have the same
    /// STRUCTURED content (images, resource-links, terminals, diffs) as
    /// the first `count` items of `snapshot`. Text items are NOT compared
    /// element-wise: in the common cumulative streaming shape the single
    /// text item grows in place (`[text("a")]` -> `[text("ab")]`), and
    /// comparing it would force a full reprocess on every update,
    /// defeating the suffix-only fast path. Since `flatten` ignores
    /// non-text items, equal flattened text plus equal structured items
    /// guarantees the items array is consistent with the previous apply.
    /// An in-place image replacement (image(old) -> image(new)) or a
    /// terminal inserted before the text both change a structured item
    /// and are detected here. Cost is O(count).
    private static func prefixItemsUnchanged(
        items: [ACPToolCallContent],
        snapshot: [ACPToolCallContent],
        count: Int
    ) -> Bool {
        guard count > 0 else { return true }
        guard items.count >= count, snapshot.count >= count else {
            return false
        }
        for i in 0..<count {
            if !Self.structuredContentEqual(items[i], snapshot[i]) {
                return false
            }
        }
        return true
    }

    /// Whether two `ACPToolCallContent` items have the same structured
    /// payload. Text items are treated as equal (the text is allowed to
    /// grow — the flattened-raw prefix check guards the text content).
    /// Images, resource-links, resources, terminals, and diffs are
    /// compared exactly — a change to any of those must force a full
    /// reprocess so `extractAssets`/`extractTerminalIds` re-scan.
    private static func structuredContentEqual(
        _ lhs: ACPToolCallContent,
        _ rhs: ACPToolCallContent
    ) -> Bool {
        switch (lhs, rhs) {
        case (.content(.text), .content(.text)):
            return true
        case (.terminal(let a), .terminal(let b)):
            return a == b
        case (.diff(let p1, let o1, let n1, _, _, let patch1), .diff(let p2, let o2, let n2, _, _, let patch2)):
            return p1 == p2 && o1 == o2 && n1 == n2 && patch1 == patch2
        case (.content(.image(let d1, let u1, let m1)),
              .content(.image(let d2, let u2, let m2))):
            return d1 == d2 && u1 == u2 && m1 == m2
        case (.content(.resourceLink(let u1, let n1)),
              .content(.resourceLink(let u2, let n2))):
            return u1 == u2 && n1 == n2
        case (.content(.resource(let u1, let m1, _)),
              .content(.resource(let u2, let m2, _))):
            return u1 == u2 && m1 == m2
        case (.content(.blobResource(let u1, let m1, _)),
              .content(.blobResource(let u2, let m2, _))):
            return u1 == u2 && m1 == m2
        case (.unknown, .unknown):
            return true
        default:
            return false
        }
    }

    /// Whether the first line of `strippedRaw` is stable — i.e. the body
    /// has a non-empty first line followed by a newline, so the preview
    /// (first non-empty line) and fence language (first line) won't change
    /// on a suffix update. Used to decide whether `preview`/
    /// `contentLanguage` need recomputing. While the first line is still
    /// being built (no newline yet) or the first line is empty (the
    /// preview may come from a LATER line), each suffix can extend or
    /// start the first non-empty line and change the preview/fence.
    private static func firstLineIsComplete(_ strippedRaw: String) -> Bool {
        // Find the first newline. Everything before it is the first line.
        // If there's no newline, the first line is still growing.
        guard let newlineIndex = strippedRaw.firstIndex(of: "\n") else {
            return false
        }
        let firstLine = strippedRaw[..<newlineIndex]
        // An empty first line means the preview comes from a later line
        // which may not have arrived yet. Keep recomputing.
        return !firstLine.isEmpty
    }

    /// Whether `previousRaw` is a PARTIAL opening fence — a prefix of
    /// a potential `` ``` `` fence line that could still grow into a
    /// valid opening fence with more characters. Only returns true for
    /// strings that are strict prefixes of `` ``` `` (1 or 2 backticks)
    /// or `` ``` `` followed by valid tag characters (letters, digits,
    /// `_`, `+`, `-`) without a newline. A string like `` `cmd` `` (inline
    /// code) or `` ```{ `` (invalid tag) is NOT a partial fence — it can
    /// never become a valid opening fence, so the suffix path is safe.
    /// `isOpeningFence` (complete fence) is handled separately by
    /// `appliedOpeningFenceUnterminated`; this guard is for the case
    /// where the previous raw was NOT recognized as a fence at all but
    /// could still become one.
    private static func previousRawWasPartialFence(_ previousRaw: String) -> Bool {
        guard !previousRaw.isEmpty else { return false }
        // A complete opening fence (with or without a newline) is handled
        // by `appliedOpeningFenceUnterminated` / `appliedOpeningFenceStripped`.
        // Here we only care about fence PREFIXES that weren't yet recognized.
        if Self.isOpeningFence(previousRaw) { return false }
        return Self.couldBeOpeningFencePrefix(previousRaw)
    }

    /// Extract content assets (images, resource links, resources) from
    /// the first `prefix` items of `items`, for preserving across suffix
    /// updates. Used when `newItemSlice` is empty but the cumulative
    /// snapshot still carries content assets from earlier items.
    private static func contentAssetsFromItems(
        _ items: [ACPToolCallContent],
        prefix: Int
    ) -> [ACPMessage.ToolCallAsset] {
        let count = min(prefix, items.count)
        guard count > 0 else { return [] }
        return Self.extractAssets(Array(items[0..<count]))
    }

    /// Extend `prev` (the previously stripped-raw body, after opening
    /// fence removal) by `suffix` (the newly arrived raw tail). Returns
    /// the new stripped-raw body, the updated `openingFenceUnterminated`
    /// flag, and whether the extension can be taken incrementally. When
    /// the previous chunk left the opening fence line unterminated, the
    /// first newline in `suffix` completes it; the completed line is
    /// re-validated against `isOpeningFence`. If it grew into a form
    /// that is NOT a valid opening fence (e.g. `` ```{.swift} `` where
    /// `{` is not in the allowed tag character set), the line was a
    /// false positive and incremental stripping can't safely proceed —
    /// `needsFullReprocess` returns true so the caller falls back.
    private static func extendStrippedRaw(
        previousRaw: String,
        suffix: String,
        openingFenceUnterminated: Bool
    ) -> (strippedRaw: String, unterminated: Bool, needsFullReprocess: Bool) {
        if openingFenceUnterminated {
            if let newlineRange = suffix.range(of: "\n") {
                let after = String(suffix[newlineRange.upperBound...])
                // The completed fence line is `previousRaw + suffix[..<newline]`.
                // Re-validate against `isOpeningFence`: if it grew into a
                // form that is NOT a valid opening fence (e.g. "```{.swift}"
                // where `{` is not in the allowed tag character set), the
                // partial fence was a false positive and we must fall back
                // to full reprocess so the line is kept in the body.
                let completedLine = previousRaw + String(suffix[..<newlineRange.lowerBound])
                if Self.isOpeningFence(completedLine) {
                    return (after, false, false)
                }
                return ("", false, true)
            }
            // No newline yet: the opening fence line is still being built.
            // Re-validate the growing line: if it can no longer be a valid
            // opening fence (e.g. "```{" — the `{` is not a valid tag
            // character), the partial fence was a false positive and we
            // must fall back so the line is kept in the body. Otherwise
            // keep waiting for more characters.
            let growingLine = previousRaw + suffix
            if Self.couldBeOpeningFencePrefix(growingLine) {
                return ("", true, false)
            }
            return ("", false, true)
        }
        // `previousRaw` is not used in the non-unterminated path; the
        // caller passes the stripped-raw body as the accumulator.
        return (previousRaw + suffix, false, false)
    }

    /// Whether `s` is a prefix of a potential opening fence line — i.e.
    /// it is a strict prefix of `` ``` `` (1 or 2 backticks) OR it starts
    /// with `` ``` `` and the rest (so far) is all valid tag characters.
    /// Used by `extendStrippedRaw` to decide whether a still-growing line
    /// should keep waiting for more characters before being classified
    /// as a fence. A line like `` ```sw `` is a prefix of `` ```swift ``
    /// (valid), while `` ```{.swift} `` is not (the `{` disqualifies it
    /// even though it starts with `` ``` ``). A line like `` `cmd` `` is
    /// not a fence prefix (the `c` after the first backtick means it can
    /// never become `` ``` ``).
    private static func couldBeOpeningFencePrefix(_ s: String) -> Bool {
        // 1 or 2 backticks: strict prefix of "```".
        if s == "`" || s == "``" { return true }
        guard s.hasPrefix("```") else { return false }
        let rest = s.dropFirst(3)
        return rest.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "-" }
    }

    /// Whether `raw` starts with an opening fence line that has no
    /// terminating newline (so the next suffix's first newline will
    /// end the fence line and start the stripped-raw body, rather than
    /// being a content separator).
    private static func openingFenceUnterminated(raw: String, strippedRaw: String) -> Bool {
        // No newline at all: if this is an opening fence line, it's
        // unterminated; otherwise (no fence, single-line body) it's not.
        guard raw.firstIndex(of: "\n") != nil else {
            return Self.isOpeningFence(raw)
        }
        // A newline exists: any opening fence is terminated (even if the
        // body after it is still empty).
        return false
    }

    /// Apply only the trailing-fence-strip step of `stripWrappingFence` to
    /// `body` (the stripped-raw content, opening fence already removed).
    /// Mirrors the `isFinal` branch: trim trailing empty lines, drop a
    /// trailing `"```"` line if present, otherwise restore the trimmed
    /// empties. Used by the suffix-only fast path on the single update
    /// that flips `isFinal` to true; cost is O(body), once per tool call.
    private static func stripTrailingFenceLine(_ body: String) -> String {
        var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var trailingEmpty = 0
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
            trailingEmpty += 1
        }
        if lines.last == "```" {
            lines.removeLast()
        } else {
            for _ in 0..<trailingEmpty { lines.append("") }
        }
        return lines.joined(separator: "\n")
    }

    /// Projects a `tool_call` payload into a transcript row. Shared with
    /// `ACPSubagentRun`, which renders a child session's tool calls with
    /// exactly the same fence stripping, asset and terminal-id extraction
    /// as the parent transcript — the two must never drift.
    public static func makeToolCall(from payload: ACPToolCallPayload, at timestamp: Date) -> ACPMessage.ToolCall {
        let items = payload.content ?? []
        let raw = flatten(items)
        let full = stripWrappingFence(raw, isFinal: isFinalStatus(payload.status))
        let terminalIds = mergeTerminalIds(
            extractTerminalIds(items),
            extractMetadataTerminalIds(payload.metadata, includeExit: payload.content == nil))
        let rawOutputAssets = extractRawOutputAssets(payload.rawOutput)
        var toolCall = ACPMessage.ToolCall(
            toolCallId: payload.toolCallId,
            title: payload.title,
            kind: payload.kind,
            status: payload.status,
            content: full,
            preview: previewLine(full),
            contentLanguage: wrappingFenceLanguage(raw),
            rawInput: metadataString(payload.rawInput),
            rawOutput: metadataString(payload.rawOutput),
            metadata: payload.metadata,
            assets: mergeAssets(extractAssets(items), rawOutputAssets),
            locations: payload.locations?.map(\.path) ?? [],
            terminalIds: terminalIds,
            childSessionIds: mergeChildSessionIds([], items),
            executionStartedAt: payload.status == "in_progress" ? timestamp : nil,
            name: payload.name,
            diffs: ACPToolCallDiff.diffs(in: items, source: .toolCall))
        toolCall.recordMCPTool(rawInput: payload.rawInput)
        return toolCall
    }

    /// Applies a `tool_call_update` to an existing row, including the
    /// execution-timing bookkeeping. Companion to `makeToolCall`.
    public static func applyToolCallUpdate(
        _ update: ACPToolCallUpdate,
        to tc: inout ACPMessage.ToolCall,
        at timestamp: Date
    ) {
        applyToolCallUpdateFields(update, to: &tc)
        if tc.status == "in_progress", tc.executionStartedAt == nil {
            tc.executionStartedAt = timestamp
        }
        if isFinalStatus(tc.status), tc.executionStartedAt != nil, tc.executionFinishedAt == nil {
            tc.executionFinishedAt = timestamp
        }
    }

    private static func applyToolCallUpdateFields(
        _ update: ACPToolCallUpdate,
        to tc: inout ACPMessage.ToolCall,
        allowFinalSnapshotReplacement: Bool = true
    ) {
        let canReplaceSnapshot = allowFinalSnapshotReplacement || !Self.isFinalStatus(tc.status)
        var rawOutputAssets: [ACPMessage.ToolCallAsset] = []
        if canReplaceSnapshot, let title = update.title { tc.title = title }
        // See the matching comment in `applyToolCallPayloadFields`: `name`
        // is stable presentation metadata, so a present value applies even
        // onto an already-finalized snapshot during suppressed replay.
        if let name = update.name { tc.name = name }
        if canReplaceSnapshot, let status = update.status { tc.status = status }
        if canReplaceSnapshot, let locations = update.locations { tc.locations = locations.map(\.path) }
        if canReplaceSnapshot, let rawInput = update.rawInput { tc.rawInput = Self.metadataString(rawInput) }
        if (canReplaceSnapshot || update.status.map(Self.isFinalStatus) == true), let rawOutput = update.rawOutput {
            tc.rawOutput = Self.metadataString(rawOutput)
            rawOutputAssets = Self.extractRawOutputAssets(rawOutput)
            tc.assets = Self.mergeAssets(tc.assets, rawOutputAssets)
        }
        if let metadata = update.metadata {
            tc.metadata = Self.mergeMetadata(tc.metadata, metadata)
            tc.terminalIds = Self.mergeTerminalIds(
                tc.terminalIds,
                Self.extractMetadataTerminalIds(metadata, includeExit: update.content == nil))
        }
        tc.recordMCPTool(rawInput: update.rawInput)
        if let content = update.content {
            tc.childSessionIds = Self.mergeChildSessionIds(tc.childSessionIds, content)
            if !canReplaceSnapshot {
                if let status = update.status, Self.isFinalStatus(status) {
                    tc.assets = Self.mergeAssets(tc.assets, Self.extractAssets(content))
                    tc.terminalIds = Self.mergeTerminalIds(
                        tc.terminalIds,
                        Self.extractTerminalIds(content))
                }
                return
            }
            Self.applyToolCallContent(
                items: content,
                isFinal: Self.isFinalStatus(tc.status),
                rawOutputAssets: rawOutputAssets,
                rawOutputChanged: update.rawOutput != nil,
                metadataChanged: update.metadata != nil,
                to: &tc)
        } else if update.rawOutput != nil || update.metadata != nil {
            // Side-channel-only update (no content) changed `tc.assets` /
            // `tc.terminalIds` via the rawOutput/metadata handling above.
            // Invalidate the content cache so a later duplicate-content
            // snapshot does NOT take the identical-text skip (which would
            // miss the side-channel changes). The next content update
            // falls to full reprocess, rebuilding `tc.assets` /
            // `tc.terminalIds` from the current content + rawOutput +
            // metadata — matching the legacy semantics.
            tc.appliedRawContent = nil
            tc.appliedItemCount = 0
            tc.appliedIsFinal = false
            tc.appliedStrippedRaw = ""
            tc.appliedOpeningFenceUnterminated = false
            tc.appliedOpeningFenceStripped = false
            tc.appliedItemsSnapshot = []
        }
    }

    public func markContextRecoveryRestored(expiryNanoseconds: UInt64 = 30_000_000_000) {
        contextRecoveryExpiryTask?.cancel()
        contextRecoveryStatus = .restored
        contextRecoveryExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: expiryNanoseconds)
            guard !Task.isCancelled, self?.contextRecoveryStatus == .restored else { return }
            self?.contextRecoveryStatus = nil
            self?.contextRecoveryExpiryTask = nil
        }
    }

    /// Records the continuation Alas sends for a restart-interrupted turn.
    /// The user never typed it, so it shows as a notice instead of a user
    /// bubble, but it still opens a new turn like `recordUserPrompt`: the
    /// legacy output locators stop at it as they stop at a user row.
    public func recordInterruptedTurnContinuation() {
        appendSystemNotice(QueuedPrompt.interruptedTurnContinueNotice)
        transcript.completedOutputBoundaryMessageIds.removeAll()
        expectInterruptedTurnContinuationEcho()
    }

    /// Claude Code answers `/goal` with local-command output ("Goal set: …",
    /// "Goal cleared: …") that the adapter streams as agent text, where it
    /// reads as part of the agent's reply. Returns the confirmation to record
    /// as a notice instead, or nil for anything else. The objective must match
    /// the goal the adapter published, so agent prose that merely starts the
    /// same way stays agent text.
    static func goalCommandNotice(
        _ text: String, currentObjective: String?, clearedObjective: String?
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let currentObjective, trimmed == "Goal set: \(currentObjective)" { return trimmed }
        if let clearedObjective, trimmed == "Goal cleared: \(clearedObjective)" { return trimmed }
        return nil
    }

    /// The first notice at or after `start` recording `text` as a `/goal`
    /// confirmation, so suppressed replay can advance past it.
    private func goalCommandNoticeIndex(_ text: String, atOrAfter start: Int) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isGoalCommandConfirmation(trimmed), start < transcript.messages.count else { return nil }
        return transcript.messages[start...].firstIndex {
            if case .systemNotice(_, trimmed) = $0 { true } else { false }
        }
    }

    private static func isGoalCommandConfirmation(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("Goal set: ") || trimmed.hasPrefix("Goal cleared: ")
    }

    /// Whether `text` is a `/goal` confirmation the transcript already shows:
    /// as a notice, or as agent text recorded before notices existed. Matches
    /// any objective, since the cleared one is not kept across a restart.
    private func showsGoalCommandConfirmation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isGoalCommandConfirmation(trimmed) else { return false }
        return transcript.messages.contains { message in
            switch message {
            case .systemNotice(_, let notice): notice == trimmed
            case .agent(_, _, let buf): buf.value.contains(trimmed)
            default: false
            }
        }
    }

    /// Applies a `session_info_update`'s failure record, when negotiated.
    /// Returns the rows to persist. `promptActive` is the runner's view of
    /// whether a prompt is running.
    @discardableResult
    public func applySessionFailureUpdate(_ info: ACPSessionInfoUpdate, replaying: Bool, promptActive: Bool) -> Set<Int> {
        guard sessionFailure != nil else { return [] }
        switch ACPSessionFailureSignal.from(metadata: info.metadata) {
        case .absent:
            return []
        case .unreadable:
            sessionFailureLogger.error("session \(self.id, privacy: .public): unreadable sessionFailure on session_info_update")
            return []
        case .record(let record):
            let dirty = applyFailureRecord(record, endedTurn: false, replaying: replaying)
            if promptActive, !replaying { applyFailureRetryStatus(of: record.id) }
            return dirty
        }
    }

    /// Stores a `session_info_update`'s file change report on the user row that
    /// requested it, when negotiated. The report's `requestId` is the only
    /// correlation, so it lands the same before or after the prompt's response.
    /// The first report wins. Returns the rows to persist. Never touches
    /// lifecycle, `turnFailure`, `lastError`, queue or usage. The row publishes, but
    /// a report is not output: it counts as no next-prompt activity, so one landing
    /// after the turn leaves that turn's offer and recap in place.
    @discardableResult
    public func applyFileChangeReportUpdate(_ info: ACPSessionInfoUpdate) -> Set<Int> {
        guard agentFileChangeReport != nil else { return [] }
        let report: ACPAgentFileChangeReport
        switch ACPAgentFileChangeReportSignal.from(metadata: info.metadata) {
        case .absent:
            return []
        case .malformed:
            fileChangeReportLogger.error("session \(self.id, privacy: .public): unreadable agentFileChangeReport on session_info_update")
            return []
        case .report(let value):
            report = value
        }
        guard let index = transcript.fileChangeReportIndex(requestId: report.requestId),
              case .user(let id, let messageId, let text, var attachments, let delegatedSource, let pastedSpans) = transcript.messages[index],
              let position = attachments.firstIndex(where: { $0.fileChangeReportRequestId == report.requestId })
        else {
            fileChangeReportLogger.info("session \(self.id, privacy: .public): no row for file change report \(report.requestId, privacy: .public)")
            return []
        }
        guard attachments[position].fileChangeReport == nil else { return [] }
        attachments[position] = .fileChangeReportReference(requestId: report.requestId, report: report)
        transcript.replaceMessageMetadata(at: index, with: .user(
            id: id,
            messageId: messageId,
            text: text,
            attachments: attachments,
            delegatedSource: delegatedSource,
            pastedSpans: pastedSpans
        ))
        return [index]
    }

    /// An incident that is still a warning shows as a retry, read from its row
    /// so an older warning cannot reopen what a newer error ended.
    private func applyFailureRetryStatus(of id: String) {
        guard let index = transcript.failureIncidentIndex(id: id),
              case .failureIncident(_, let incident) = transcript.messages[index]
        else { return }
        switch incident.record.severity {
        case .warning:
            retryStatus = ACPRetryStatus(turnId: nil, detail: Self.retryDetail(incident.record.title), incidentId: id)
        case .error:
            if retryStatus?.incidentId == id { clearRetryStatus() }
        }
    }

    /// Upserts the incident row of `record.id` and returns the rows to persist.
    /// A higher revision rewrites the row in place. An equal or lower one
    /// keeps the record and can only set `endedTurn`, so a response carrying an
    /// older revision still reports the failure after a reload. Titles are
    /// never compared, and lifecycle, `turnFailure` and `lastError` are untouched.
    /// Like a notice, this keeps the completed-output boundary and the content
    /// touch: the incident is not output.
    @discardableResult
    public func applyFailureRecord(_ record: ACPSessionFailureRecord, endedTurn: Bool, replaying: Bool) -> Set<Int> {
        if let index = transcript.failureIncidentIndex(id: record.id),
           case .failureIncident(let rowId, let stored) = transcript.messages[index] {
            if replaying {
                suppressedReplayInsertionCursor = max(suppressedReplayInsertionCursor, index + 1)
            }
            let updated: ACPFailureIncident
            if record.revision > stored.record.revision {
                updated = ACPFailureIncident(record: record, endedTurn: stored.endedTurn || endedTurn)
            } else if endedTurn, !stored.endedTurn {
                updated = ACPFailureIncident(record: stored.record, endedTurn: true)
            } else {
                return []
            }
            transcript.replaceMessage(at: index, with: .failureIncident(id: rowId, updated))
            return [index]
        }
        let row = ACPMessage.failureIncident(id: UUID(), ACPFailureIncident(record: record, endedTurn: endedTurn))
        guard replaying else {
            // Held output keeps its place ahead of the incident, and has to be
            // persisted with it.
            let flushed = flushPendingReplayCandidates()
            transcript.appendMessage(row)
            didAppendTranscriptMessage()
            return flushed.union([transcript.messages.count - 1])
        }
        // Stored rows are keyed by array position, so the whole shifted suffix
        // is rewritten. See `registerSubagent`.
        let index = min(suppressedReplayInsertionCursor, transcript.messages.count)
        transcript.insertMessage(row, at: index)
        didAppendTranscriptMessage()
        suppressedReplayInsertionCursor = index + 1
        return Set(index..<transcript.messages.count)
    }

    /// A later turn ended, so the failures `trailingTurnFailure` would report no
    /// longer describe the last turn. The rows stay. Returns the rows to persist.
    public func clearTrailingTurnFailures() -> Set<Int> {
        var dirty = Set<Int>()
        for index in transcript.messages.indices.reversed() {
            switch transcript.messages[index] {
            case .user:
                return dirty
            case .failureIncident(let rowId, var incident) where incident.reportsTurnFailure:
                incident.endedTurn = false
                transcript.replaceMessage(at: index, with: .failureIncident(id: rowId, incident))
                dirty.insert(index)
            default:
                continue
            }
        }
        return dirty
    }

    public func appendSystemNotice(_ text: String) {
        // A system notice closes the current output run; materialise any held
        // replay candidate first so it keeps its place ahead of the notice.
        flushPendingReplayCandidates()
        transcript.appendMessage(.systemNotice(id: UUID(), text: text))
        didAppendTranscriptMessage()
    }

    // MARK: - Native subagents

    /// Registers (or refreshes) a child session and makes sure the parent
    /// transcript carries its row. Idempotent: OpenCode has no explicit
    /// spawn notification, so Alas synthesizes one per child update.
    ///
    /// A spawn from an adapter that reports the child's role where the task
    /// was (`ACPSubagentSpawn.carriesTask(from:)`) registers no task; the
    /// child's transcript shows the task as the message it was handed.
    ///
    /// Returns the transcript indices to persist, or an empty set when the
    /// spawn told us nothing new.
    @discardableResult
    public func registerSubagent(
        _ spawn: ACPSubagentSpawn,
        at timestamp: Date = Date(),
        flushingReplayCandidates: Bool = true
    ) -> Set<Int> {
        let spawn = ACPSubagentSpawn.carriesTask(from: agentInfo) ? spawn : spawn.withoutTask
        let id = spawn.subagentSessionId
        guard !id.isEmpty else { return [] }
        nextPromptActivity.send()
        // A spawn reached here without flushing replay candidates only while
        // `session/load` replay is suppressed: its directories are history,
        // as are those of any other `session/load` replay.
        let live = flushingReplayCandidates && !isApplyingUnsuppressedLoadReplay
        if let existing = subagents[id] {
            let before = descriptor(for: existing)
            existing.merge(spawn: spawn, live: live)
            let after = descriptor(for: existing)
            // A directory patch is a fact about the child: its row is written
            // again even when nothing changed, so a durable redelivery after a
            // failed write cannot be acknowledged without persisting it.
            let patchesDirectories = spawn.cwd != nil || spawn.clearsCwd
                || spawn.replacesAdditionalDirectories
            guard before != after || patchesDirectories else { return [] }
            return persistableSubagentRow(for: existing, at: timestamp)
        }
        let run = ACPSubagentRun(
            subagentSessionId: id,
            name: spawn.name,
            task: spawn.task,
            state: spawn.initialState,
            capabilities: spawn.capabilities,
            startedAt: timestamp)
        run.merge(spawn: spawn, live: live)
        subagents[id] = run
        subagentOrder.append(id)
        adoptDelegationLinks(for: run)
        refreshLiveSubagentCount()
        clearRestoredContextRecoveryStatus()
        // A subagent row closes the current output run the same way a tool
        // call does, so held replay candidates must land ahead of it —
        // except while replay is being suppressed, where materialising a
        // candidate is exactly what suppression exists to prevent.
        let row = ACPMessage.toolCall(descriptor(for: run).toolCall(
            executionStartedAt: timestamp,
            executionFinishedAt: nil))
        let dirty: Set<Int>
        if flushingReplayCandidates {
            flushPendingReplayCandidates()
            transcript.appendMessage(row, createdAt: timestamp)
            dirty = [transcript.messages.count - 1]
        } else {
            // Reaching here during suppressed replay means this child was
            // never hydrated at all — its row is genuinely missing from
            // SQLite. `session/load` can replay this spawn before LATER
            // messages that DID persist; appending it would place the
            // child's row after output that chronologically preceded it.
            // Insert at the replay position instead.
            let index = min(suppressedReplayInsertionCursor, transcript.messages.count)
            transcript.insertMessage(row, at: index, createdAt: timestamp)
            // `persistIndices` keys a parent row by its ARRAY POSITION
            // (`msg-<session>-<index>`, seq == index) — unlike a child
            // transcript, which stores a seq independent of array position
            // specifically so it can tolerate this. Inserting here shifts
            // every later row's position without touching its stored SQL
            // row, so the ENTIRE shifted suffix must be re-persisted too,
            // not just the inserted row — otherwise persisting only the
            // new row's index overwrites whatever was previously stored
            // under that id (the row now one position later, unrelated to
            // the spawn), and the row that shifted into it is never
            // rewritten at its own new position at all.
            dirty = Set(index..<transcript.messages.count)
        }
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
        return dirty
    }

    /// Applies a child's lifecycle transition, updating its row.
    @discardableResult
    public func applySubagentState(
        _ update: ACPSubagentStateUpdate,
        at timestamp: Date = Date(),
        replaying: Bool = false
    ) -> Set<Int> {
        guard let run = subagents[update.subagentSessionId] else { return [] }
        nextPromptActivity.send()
        run.apply(state: update.state, error: update.error, at: timestamp, replaying: replaying)
        return refreshSubagentRow(for: run, at: timestamp)
    }

    /// Parent-row indices a child-scoped update dirtied (observed config, delegation links); child rows are separate.
    ///
    /// The one place a child-addressed update's facts about the child are
    /// recorded, live or replayed, so the caller persists the parent row
    /// carrying them. `live` is false for anything a `session/load` replay
    /// resends: a historical snapshot never replaces a confirmed one.
    @discardableResult
    public func applySubagentSessionFacts(
        _ update: ACPSessionUpdate,
        subagentSessionId: String,
        live: Bool,
        at timestamp: Date = Date()
    ) -> Set<Int> {
        switch update {
        case .userMessageChunk(let chunk):
            // Recorded even before the child is announced: registration
            // hands it the links already naming it.
            return recordDelegationLink(from: chunk, at: timestamp)
        case .sessionConfigOptionsUpdate(let options):
            guard let run = subagents[subagentSessionId] else { return [] }
            run.observe(config: options, live: live)
            return persistableSubagentRow(for: run, at: timestamp)
        default:
            return []
        }
    }

    /// Routes one child-scoped `session/update` into its child transcript.
    /// Returns the child row indices that changed, for persistence. Facts
    /// about the child itself go through `applySubagentSessionFacts`.
    @discardableResult
    public func applySubagentUpdate(
        _ update: ACPSessionUpdate,
        subagentSessionId: String,
        at timestamp: Date = Date()
    ) -> Set<Int> {
        guard let run = subagents[subagentSessionId] else { return [] }
        nextPromptActivity.send()
        childPlanReviewCounters[subagentSessionId, default: ACPPlanReviewCounters()].count(update)
        let dirty = run.apply(update, at: timestamp)
        applySubagentToolCallMetadataSideEffects(update, dirty: dirty)
        return dirty
    }

    /// Reconciles one child-scoped `session/update` received while
    /// `session/load` replay is suppressed for the parent transcript.
    ///
    /// Unlike `applySubagentUpdate` (the live path), replayed content is
    /// reconciled against whatever hydration already restored rather than
    /// being dropped outright: child persistence is asynchronous, so a
    /// chunk the agent already sent — and that the agent's own replay
    /// therefore resends — can be missing from SQLite if the app quit
    /// before its queued write landed. See `ACPSubagentRun.applyReplayed`
    /// for how a row is reset once per identity and rebuilt from what
    /// replay actually sends, recovering only what was genuinely lost.
    @discardableResult
    public func applySubagentReplayedUpdate(
        _ update: ACPSessionUpdate,
        subagentSessionId: String,
        at timestamp: Date = Date()
    ) -> Set<Int> {
        guard let run = subagents[subagentSessionId] else { return [] }
        nextPromptActivity.send()
        let dirty = run.applyReplayed(update, at: timestamp)
        applySubagentToolCallMetadataSideEffects(update, dirty: dirty, replaying: true)
        return dirty
    }

    /// Terminal side effects are NOT part of building either card: an
    /// agent that streams a terminal through `_meta` (Codex's shape) feeds
    /// `terminalHost` from here, and the child's card reads that same
    /// host. Without this a child's terminal card would render an id and
    /// no output. Mirrors the parent's `.toolCall` / `.toolCallUpdate`
    /// handling, including only applying an update's metadata when it
    /// actually touched a row.
    private func applySubagentToolCallMetadataSideEffects(
        _ update: ACPSessionUpdate,
        dirty: Set<Int>,
        replaying: Bool = false
    ) {
        switch update {
        case .toolCall(let payload):
            applyToolCallMetadata(payload.metadata, replaying: replaying)
        case .toolCallUpdate(let update) where !dirty.isEmpty:
            applyToolCallMetadata(update.metadata, replaying: replaying)
        default:
            break
        }
    }

    public func subagentRun(_ subagentSessionId: String) -> ACPSubagentRun? {
        subagents[subagentSessionId]
    }

    /// The tool-call row `id` in the transcript `sessionId` names: a
    /// registered child's own transcript, otherwise the root's.
    public func toolCall(id: String, sessionId: String?) -> ACPMessage.ToolCall? {
        if let sessionId, let run = subagents[sessionId] { return run.toolCall(id: id) }
        guard let index = transcript.toolCallIndex(toolCallId: id),
              case .toolCall(let toolCall) = transcript.messages[index] else { return nil }
        return toolCall
    }

    // MARK: Delegation links

    /// Both views of one delegation message, as far as they have arrived.
    public func delegationLink(messageId: String) -> ACPDelegationLink? {
        delegationLinks[messageId]
    }

    /// Merges one view of a delegation message into its link and stores the
    /// result on every announced child it names, so the link travels in that
    /// child's row. Any other participant is either the root, under whatever
    /// id it had when the message was sent (context recovery gives it a new
    /// one), or a child not announced yet, which adopts the link on
    /// registration. Returns the parent rows that changed.
    ///
    /// Both views join on `messageId` because the adapter gives them the same
    /// one: the Claude fork reuses the sending tool use id as the message id
    /// on the sender's and the recipient's side alike.
    @discardableResult
    public func recordDelegationLink(_ link: ACPDelegationLink, at timestamp: Date = Date()) -> Set<Int> {
        var merged = link
        if let known = delegationLinks[link.messageId] {
            merged = known
            merged.merge(link)
        } else {
            delegationLinkOrder.append(link.messageId)
        }
        delegationLinks[link.messageId] = merged
        var dirty: Set<Int> = []
        for run in announcedChildren(of: merged) {
            run.record(merged)
            dirty.formUnion(persistableSubagentRow(for: run, at: timestamp))
        }
        return dirty
    }

    private func recordDelegationLink(from chunk: ACPTextChunk, at timestamp: Date = Date()) -> Set<Int> {
        guard let directed = chunk.directed,
              let link = ACPDelegationLink(messageId: chunk.messageId, directed: directed)
        else { return [] }
        return recordDelegationLink(link, at: timestamp)
    }

    /// The announced children `link` names, each of which carries it.
    private func announcedChildren(of link: ACPDelegationLink) -> [ACPSubagentRun] {
        var runs: [ACPSubagentRun] = []
        for id in [link.senderSessionId, link.recipientSessionId].compactMap({ $0 })
        where !runs.contains(where: { $0.subagentSessionId == id }) {
            if let run = subagents[id] { runs.append(run) }
        }
        return runs
    }

    /// Hands a newly announced (or restored) child every link naming it.
    private func adoptDelegationLinks(for run: ACPSubagentRun) {
        let id = run.subagentSessionId
        for messageId in delegationLinkOrder {
            guard let link = delegationLinks[messageId],
                  link.senderSessionId == id || link.recipientSessionId == id
            else { continue }
            run.record(link)
        }
    }

    public var orderedSubagents: [ACPSubagentRun] {
        subagentOrder.compactMap { subagents[$0] }
    }

    /// Rebuilds subagents from persisted state after hydration.
    ///
    /// `rows` must be every subagent row of the WHOLE persisted transcript,
    /// not just the hydrated tail: tail-first hydration leaves older rows
    /// behind the render window, and a row that scrolls into view later
    /// still has to find its child transcript already loaded (a SwiftUI body
    /// cannot materialise one without mutating state mid-render).
    public func restoreSubagents(
        rows: [ACPMessage.ToolCall],
        messages restored: [String: [(message: ACPMessage, createdAt: Date, seq: Int64)]]
    ) {
        nextPromptActivity.send()
        var rebuilt: [String: ACPSubagentRun] = [:]
        var order: [String] = []
        for toolCall in rows {
            guard let descriptor = ACPSubagentRowDescriptor(toolCall: toolCall),
                  rebuilt[descriptor.subagentSessionId] == nil
            else { continue }
            // Reuse the existing run when there is one: a read-only mirror
            // re-hydrates on every refresh, and replacing the object would
            // collapse the row the reader had expanded.
            let run = subagents[descriptor.subagentSessionId]
                ?? ACPSubagentRun(
                    subagentSessionId: descriptor.subagentSessionId,
                    startedAt: toolCall.executionStartedAt ?? Date())
            run.adopt(descriptor, startedAt: toolCall.executionStartedAt, finishedAt: toolCall.executionFinishedAt)
            if let rows = restored[descriptor.subagentSessionId] {
                run.restore(
                    messages: rows.map(\.message),
                    createdAts: rows.map(\.createdAt),
                    seqs: rows.map(\.seq))
            }
            rebuilt[descriptor.subagentSessionId] = run
            order.append(descriptor.subagentSessionId)
        }
        // The persisted rows are authoritative for every link a child carries;
        // only a link naming no announced child exists nowhere else.
        let carriers = Set(subagents.keys).union(rebuilt.keys)
        var links: [String: ACPDelegationLink] = [:]
        var linkOrder: [String] = []
        for messageId in delegationLinkOrder {
            guard let link = delegationLinks[messageId],
                  ![link.senderSessionId, link.recipientSessionId].contains(where: { $0.map(carriers.contains) ?? false })
            else { continue }
            links[messageId] = link
            linkOrder.append(messageId)
        }
        subagents = rebuilt
        subagentOrder = order
        for run in order.compactMap({ rebuilt[$0] }) {
            for link in run.delegationLinks {
                if links[link.messageId] == nil { linkOrder.append(link.messageId) }
                links[link.messageId, default: link].merge(link)
            }
        }
        delegationLinks = links
        delegationLinkOrder = linkOrder
        // A restored row may predate a link another child's row carries.
        for run in order.compactMap({ rebuilt[$0] }) { adoptDelegationLinks(for: run) }
        refreshLiveSubagentCount()
    }

    private func refreshLiveSubagentCount() {
        let count = subagents.values.filter { $0.state == .running || $0.state == .requiresAction }.count
        if count != liveSubagentCount { liveSubagentCount = count }
    }

    /// Marks every still-running child as disconnected when the agent
    /// connection drops. Without this the row would spin forever against a
    /// child that can no longer produce output. Returns the parent rows to
    /// persist.
    @discardableResult
    public func markSubagentsDisconnected(at timestamp: Date = Date()) -> Set<Int> {
        var dirty: Set<Int> = []
        // Every child's observations, finished ones included, came from the
        // connection that just dropped.
        for run in orderedSubagents { run.markObservationsHistorical() }
        let running = orderedSubagents.filter(\.isRunning)
        guard !running.isEmpty else { return dirty }
        disconnectingSubagents = true
        defer { disconnectingSubagents = false }
        for run in running {
            nextPromptActivity.send()
            run.apply(state: .disconnected, at: timestamp)
            dirty.formUnion(refreshSubagentRow(for: run, at: timestamp))
        }
        return dirty
    }

    private func descriptor(for run: ACPSubagentRun) -> ACPSubagentRowDescriptor {
        .init(
            subagentSessionId: run.subagentSessionId,
            name: run.name,
            task: run.task,
            state: run.state,
            capabilities: run.capabilities,
            lastError: run.lastError,
            configOptions: run.configOptions,
            cwd: run.cwd,
            additionalDirectories: run.additionalDirectories,
            links: run.delegationLinks)
    }

    /// The child's parent row, refreshed, for a fact the adapter reported
    /// about the child. Returned even when the fact changed nothing: a
    /// durable replay re-delivers an update whose earlier row write failed,
    /// and the row must be written again before that update is acknowledged.
    private func persistableSubagentRow(for run: ACPSubagentRun, at timestamp: Date) -> Set<Int> {
        let refreshed = refreshSubagentRow(for: run, at: timestamp)
        guard refreshed.isEmpty else { return refreshed }
        let toolCallId = ACPSubagentRowDescriptor.toolCallId(subagentSessionId: run.subagentSessionId)
        return transcript.toolCallIndex(toolCallId: toolCallId).map { [$0] } ?? []
    }

    private func refreshSubagentRow(for run: ACPSubagentRun, at timestamp: Date) -> Set<Int> {
        refreshLiveSubagentCount()
        let toolCallId = ACPSubagentRowDescriptor.toolCallId(
            subagentSessionId: run.subagentSessionId)
        guard let index = transcript.toolCallIndex(toolCallId: toolCallId),
              case .toolCall(let existing) = transcript.messages[index]
        else { return [] }
        let refreshed = descriptor(for: run).toolCall(
            executionStartedAt: existing.executionStartedAt ?? run.startedAt,
            executionFinishedAt: run.finishedAt ?? existing.executionFinishedAt)
        guard refreshed != existing else { return [] }
        replaceTranscriptMessage(
            at: index,
            with: .toolCall(refreshed),
            createdAt: transcript.createdAt(forMessageAt: index) ?? timestamp)
        return [index]
    }

    /// Stores a `session/prompt` response's decoded `_meta.quota` as the
    /// last turn's usage and folds it into the running session total.
    ///
    /// `updatesLastTurn` defaults to true; callers pass `false` when this
    /// response belongs to a cancelled/superseded prompt (its RPC can still
    /// complete after a successor started or finished) — the tokens are
    /// real spend either way, so they still accumulate into
    /// `sessionQuotaTotal`, but a stale response must not overwrite (or, if
    /// nil, clear) a newer prompt's `lastTurnQuota`.
    ///
    /// A nil quota (agent doesn't send the extension on this turn, or
    /// decode failed) still clears `lastTurnQuota` when `updatesLastTurn`
    /// — an earlier turn's usage must not linger under "Last turn" once it
    /// no longer describes the most recent one — but `sessionQuotaTotal` is
    /// untouched, since it's a valid cumulative total regardless of any
    /// single turn's quota.
    public func recordPromptQuota(_ quota: ACPPromptQuota?, updatesLastTurn: Bool = true) {
        if updatesLastTurn {
            lastTurnQuota = quota
        }
        guard let quota else { return }
        sessionQuotaTotal = ACPPromptQuota.accumulating(sessionQuotaTotal, with: quota)
    }

    public func appendFileEdit(_ edit: ACPMessage.FileEdit) {
        clearRestoredContextRecoveryStatus()
        // A file edit closes the current output run (see lastAgent()/
        // lastThought(), which stop at .fileEdit); materialise any held replay
        // candidate first so text that arrived before the edit stays ahead of
        // it. This path does not flow through `apply`, so it must flush here.
        flushPendingReplayCandidates()
        transcript.appendMessage(.fileEdit(id: UUID(), edit))
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
    }

    public func appendQuestionAnswer(_ answer: ACPAnsweredQuestion) {
        flushPendingReplayCandidates()
        transcript.appendMessage(.questionAnswer(answer))
        didAppendTranscriptMessage()
    }

    public func appendOutcomeCard(_ card: ACPOutcomeCard) {
        flushPendingReplayCandidates()
        transcript.appendMessage(.outcomeCard(card))
        didAppendTranscriptMessage()
    }

    public func appendVisualAid(_ visual: ACPVisualAid) {
        clearRestoredContextRecoveryStatus()
        // Like a file edit, a visual closes the current output run.
        flushPendingReplayCandidates()
        transcript.appendMessage(.visualAid(visual))
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
    }

    public func appendArtifact(_ reference: ACPArtifactReference) {
        clearRestoredContextRecoveryStatus()
        // Like a visual, an artifact card closes the current output run.
        flushPendingReplayCandidates()
        transcript.appendMessage(.artifact(reference))
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
    }

    /// Drop a visual aid whose first write failed, with the per-card state the
    /// UI kept for it. Returns the index it occupied, or nil when it is not in
    /// the transcript. The removal is a direct `messages` mutation: the
    /// transcript rebuilds its timestamp and index caches for it and the
    /// remote change log records it as structural.
    @discardableResult
    public func removeVisualAid(id visualId: UUID) -> Int? {
        guard let index = transcript.messages.firstIndex(where: {
            if case .visualAid(let existing) = $0 { return existing.id == visualId }
            return false
        }) else { return nil }
        transcript.messages.remove(at: index)
        visualAidForms[visualId] = nil
        visualAidSendStatuses[visualId] = nil
        return index
    }

    /// The native form for a visual's question, created once and kept on the
    /// session so an unsent selection survives the card leaving the mount band.
    public func visualAidForm(for visual: ACPVisualAid) -> ACPUserInputFormState? {
        if let form = visualAidForms[visual.id] { return form }
        guard let request = ACPVisualAidQuestionForm.request(for: visual) else { return nil }
        let form = ACPUserInputFormState(request: request)
        visualAidForms[visual.id] = form
        return form
    }

    /// Whether the last answer sent for a visual failed; survives the card unmounting.
    public func visualAidSendStatus(for visualId: UUID) -> ACPVisualAidSendStatus {
        if let status = visualAidSendStatuses[visualId] { return status }
        let status = ACPVisualAidSendStatus()
        visualAidSendStatuses[visualId] = status
        return status
    }

    public func replaceTranscriptMessages(
        _ messages: [ACPMessage],
        createdAts: [Date]? = nil,
        messageIndexOffset: Int = 0
    ) {
        transcript.replaceMessages(
            with: messagesPreservingToolCallContentRevisions(messages),
            createdAts: createdAts,
            messageIndexOffset: messageIndexOffset
        )
    }

    public func replaceTranscriptMessage(at index: Int, with message: ACPMessage, createdAt: Date) {
        var message = message
        if case .toolCall(var toolCall) = message,
           case .toolCall(let previous) = transcript.messages[index] {
            toolCall.contentRevision = previous.contentRevision
            if toolCall.content != previous.content {
                toolCall.contentRevision &+= 1
            }
            message = .toolCall(toolCall)
        }
        transcript.replaceMessage(at: index, with: message, createdAt: createdAt)
    }

    public func appendMirroredTranscriptMessage(_ message: ACPMessage, createdAt: Date) {
        transcript.appendMessage(message, createdAt: createdAt)
        didAppendTranscriptMessage()
    }

    private func messagesPreservingToolCallContentRevisions(_ messages: [ACPMessage]) -> [ACPMessage] {
        let previousToolCalls = transcript.messages.reduce(into: [String: ACPMessage.ToolCall]()) { result, message in
            if case .toolCall(let toolCall) = message {
                result[toolCall.toolCallId] = toolCall
            }
        }

        guard !previousToolCalls.isEmpty else {
            return messages
        }

        return messages.map { message in
            guard case .toolCall(var toolCall) = message,
                  let previous = previousToolCalls[toolCall.toolCallId] else {
                return message
            }
            toolCall.contentRevision = previous.contentRevision
            if toolCall.content != previous.content {
                toolCall.contentRevision &+= 1
            }
            return .toolCall(toolCall)
        }
    }

    /// Insert `older` at the head of the transcript and shift `visibleHead`
    /// forward by `older.count` so the visible tail window stays anchored to
    /// the same messages. Used by the post-hydration backfill that prepends
    /// pre-tail messages after the UI has already painted the tail.
    public func prependTranscriptMessages(_ older: [ACPMessage], createdAts: [Date]? = nil) {
        guard !older.isEmpty else { return }
        transcript.prependMessages(older, createdAts: createdAts)
        // Keep the visible window anchored to the tail the user is already
        // looking at while trimming newly-hidden historical tool output.
        transcript.shiftVisibleHeadAfterPrepending(older.count)
    }

    public func markCompletedOutputBoundary() {
        clearRetryStatus()
        // The turn's output is complete; materialise any held replay
        // candidate now (before marking boundaries so the flushed final
        // message is itself recorded as a completed boundary). Otherwise a
        // buffered final chunk whose text happens to be a substring of prior
        // output — a one-chunk reply like "OK" — would stay outside
        // `transcript.messages`, never persist, and be lost on detach/reopen,
        // since turn completion reaches here without an `ACPSessionUpdate`.
        _ = flushPendingReplayCandidates()
        transcript.completedOutputBoundaryMessageIds.removeAll()
        // The turn's output is done, so nothing is being written into
        // anymore — a stale pointer here would otherwise let the next
        // turn's `.streaming` flip briefly re-light this turn's last
        // narration row before its own first chunk lands.
        transcript.lastContentTouchIndex = nil
        for message in transcript.messages.reversed() {
            switch message {
            case .agent, .thought:
                transcript.completedOutputBoundaryMessageIds.insert(message.stableId)
                continue
            // A record often lands right after the output it failed, so it
            // must not hide that output from the boundary.
            case .plan, .planDocument, .failureIncident:
                continue
            default:
                return
            }
        }
    }

    /// Append a new pending item to the tail of the queue. Used by the
    /// runner when the user submits while the agent is busy (or while
    /// the queue is already non-empty — see ACPSubmitRoute). It still goes
    /// ahead of scheduled items and of items held by a usage limit, so a
    /// message sent while Limited goes out first. `ahead` puts it before
    /// every item that has not gone out yet instead.
    public func enqueue(
        id: UUID = UUID(),
        blocks: [ACPContentBlock],
        draft: ACPComposerDraft? = nil,
        delegatedSource: ACPDelegatedPromptSource? = nil,
        ahead: Bool = false
    ) {
        let item = QueuedPrompt(id: id, blocks: blocks, draft: draft, delegatedSource: delegatedSource)
        let insertAt = ahead
            ? queue.firstIndex { $0.status == .pending } ?? queue.endIndex
            : queue.firstIndex {
                $0.status == .pending && ($0.scheduledAt != nil || $0.isHeld(by: usageLimit))
            } ?? queue.endIndex
        queue.insert(item, at: insertAt)
    }

    @discardableResult
    public func enqueueScheduled(
        blocks: [ACPContentBlock],
        scheduledAt: Date,
        draft: ACPComposerDraft? = nil,
        delegatedSource: ACPDelegatedPromptSource? = nil
    ) -> UUID {
        let item = QueuedPrompt(blocks: blocks, scheduledAt: scheduledAt, draft: draft, delegatedSource: delegatedSource)
        let insertAt = queue.firstIndex {
            $0.status == .pending && ($0.scheduledAt.map { $0 > scheduledAt } ?? false)
        } ?? queue.endIndex
        queue.insert(item, at: insertAt)
        return item.id
    }

    /// Put (or move) the single usage-limit resume item at the head of the
    /// pending queue. Ordinary prompts queued later are inserted ahead of
    /// scheduled items (`enqueue`), so a message typed while Limited still
    /// goes out first. No-op while a resume is already in flight (`.sending`),
    /// so "Resume now" mid-resume cannot schedule a duplicate.
    public func upsertUsageLimitResume(limit: ACPUsageLimit, scheduledAt: Date) {
        if queue.contains(where: { $0.usageLimit != nil && $0.status == .sending }) { return }
        queue.removeAll { $0.usageLimit != nil && $0.status == .pending }
        let item = QueuedPrompt(
            blocks: [.text(ACPUsageLimitResumePolicy.continueText)],
            scheduledAt: scheduledAt,
            usageLimit: limit
        )
        let insertAt = queue.firstIndex { $0.status == .pending } ?? queue.endIndex
        queue.insert(item, at: insertAt)
    }

    @discardableResult
    public func removeUsageLimitResume() -> Bool {
        let before = queue.count
        queue.removeAll { $0.usageLimit != nil && $0.status == .pending }
        return queue.count != before
    }

    /// Remove a specific item by id. The drag-handle X on the bubble
    /// calls this. Safe on .sending items because the UI hides X then —
    /// but we double-guard here to avoid yanking an in-flight RPC.
    @discardableResult
    public func removeFromQueue(id: UUID) -> Bool {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return false }
        guard queue[idx].canRemoveFromQueue else { return false }
        if forceSendAfterSendingHeadId == id {
            forceSendAfterSendingHeadId = nil
        }
        queue.remove(at: idx)
        return true
    }

    /// Pull a queued item back into the composer for editing: remove it and
    /// return its restorable draft — but ONLY if it's still `.pending`.
    /// Returns `nil` if the item is gone or already `.sending` (mid-RPC), so
    /// the caller never restores a prompt that's still in flight. This is the
    /// atomic replacement for "check status, then removeFromQueue, then
    /// restore" — collapsing the time-of-check/time-of-use window that let a
    /// flusher-promoted item be duplicated into the composer.
    public func takeForEditing(id: UUID) -> ACPComposerDraft? {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return nil }
        guard queue[idx].canRemoveFromQueue, queue[idx].delegatedSource?.appAction == nil else { return nil }
        if forceSendAfterSendingHeadId == id {
            forceSendAfterSendingHeadId = nil
        }
        let item = queue.remove(at: idx)
        return item.restorableDraft
    }

    /// Reorder within the queue. Refuses to move a `.sending` head — the
    /// UI hides the grip on `.sending` items, this is the belt-and-
    /// suspenders guard. Eligibility is shared with the row's "Move up" /
    /// "Move down" affordances via `ACPTranscriptQueuePolicy.canMoveQueueItem`
    /// so the two never disagree about what's allowed.
    public func moveInQueue(from src: Int, to dst: Int) {
        guard ACPTranscriptQueuePolicy.canMoveQueueItem(from: src, to: dst, queue: queue) else { return }
        let item = queue.remove(at: src)
        queue.insert(item, at: min(dst, queue.count))
    }

    /// Promote a pending queued item to the next drainable position. Clear
    /// ordinary send errors, but preserve uncertain-delivery state until the
    /// user explicitly retries. If a `.sending` head is already in-flight,
    /// place the forced item immediately behind it so completion can pop the
    /// current head safely.
    @discardableResult
    public func forceQueueItem(id: UUID) -> Bool {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return false }
        guard queue[idx].status == .pending else { return false }

        let protectedPrefixCount = (queue.first?.status == .sending) ? 1 : 0
        for bypassedIndex in protectedPrefixCount ..< idx {
            if queue[bypassedIndex].status == .pending,
               queue[bypassedIndex].lastError != nil,
               queue[bypassedIndex].backgroundTaskWake == nil {
                queue[bypassedIndex].transcriptRecorded = false
            }
        }

        var item = queue.remove(at: idx)
        item.status = .pending
        if !item.deliveryUncertain {
            item.lastError = nil
        }
        item.scheduledAt = nil
        // Forcing an item the usage limit holds is the user choosing to send
        // it while Limited, like typing a new message.
        if item.isHeld(by: usageLimit) {
            item.enqueuedAt = Date()
        }

        let insertAt = protectedPrefixCount
        queue.insert(item, at: min(insertAt, queue.count))
        forceSendAfterSendingHeadId = protectedPrefixCount == 1 ? item.id : nil
        return true
    }

    /// Edit the prompt blocks of a `.pending` item. No-op for `.sending`.
    /// Clears any captured draft — the old segments no longer describe the
    /// new blocks, so a later edit falls back to the heuristic on the
    /// current blocks rather than restoring stale structure.
    ///
    /// This is the only correct path to mutate a queued item's `blocks` —
    /// call it rather than writing `queue[idx].blocks` directly, otherwise a
    /// now-stale `draft` survives and mis-restores on the next edit.
    public func editQueueItem(id: UUID, blocks: [ACPContentBlock]) {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        guard queue[idx].canRemoveFromQueue, queue[idx].delegatedSource?.appAction == nil else { return }
        queue[idx].blocks = blocks
        queue[idx].interruptedTurnContinuation = false
        queue[idx].draft = nil
        queue[idx].advanceBrokerOperationAttempt()
        queue[idx].dispatchedBrokerGeneration = nil
        queue[idx].deliveryUncertain = false
        queue[idx].lastError = nil
    }

    /// Explicitly retry a failed queued item. Uncertain delivery gets a new
    /// operation key so a user's decision to resend cannot be deduplicated
    /// against the operation from the abandoned broker generation.
    @discardableResult
    public func retryQueueItem(id: UUID) -> Bool {
        guard let idx = queue.firstIndex(where: { $0.id == id }),
              queue[idx].status == .pending,
              queue[idx].lastError != nil || queue[idx].deliveryUncertain
        else { return false }
        if queue[idx].deliveryUncertain {
            queue[idx].advanceBrokerOperationAttempt()
            queue[idx].dispatchedBrokerGeneration = nil
            queue[idx].deliveryUncertain = false
        }
        queue[idx].lastError = nil
        return true
    }

    /// Remove all `.pending` items. A `.sending` item is left in place —
    /// it's mid-RPC.
    @discardableResult
    /// Removes the pending prompts the queue UI lists. Hidden delegated
    /// prompts stay: their inbox row is already gone, so dropping one here
    /// would lose it for good.
    public func clearPendingQueue() -> [QueuedPrompt] {
        let isCleared: (QueuedPrompt) -> Bool = { $0.canRemoveFromQueue && $0.isShownToUser }
        let snapshot = queue.filter(isCleared)
        queue.removeAll(where: isCleared)
        forceSendAfterSendingHeadId = nil
        return snapshot
    }

    /// Number of the user's pending queue items. Delegated prompts are not
    /// counted: the queue UI does not show them. The transcript UI may
    /// render additional queue rows, such as an in-flight `.sending` head,
    /// for row-local status and action placement.
    public var visibleQueueCount: Int {
        ACPTranscriptQueuePolicy.queueHeaderCount(queue: queue)
    }

    /// Mark the head item `.sending`. Called by the flusher right before
    /// it spawns the prompt RPC. Clears any previous `lastError` so a
    /// retried item displays cleanly while in-flight.
    @discardableResult
    public func markQueueHeadSending() -> String? {
        guard !queue.isEmpty, queue[0].status == .pending else { return nil }
        queue[0].prepareFileChangeReportRequest(
            negotiated: agentFileChangeReport != nil,
            rowLocatable: normalQueuedTurnUserMessageIDs[queue[0].id] != nil)
        queue[0].status = .sending
        queue[0].lastError = nil
        queue[0].dispatchedBrokerGeneration = nil
        queue[0].dispatchCount += 1
        return queue[0].brokerOperationKey
    }

    /// Record broker provenance only after the queued prompt's request is
    /// ready to cross the transport boundary.
    @discardableResult
    public func markQueueHeadDispatched(
        id: UUID,
        brokerGeneration: ACPBrokerGeneration
    ) -> Bool {
        guard let index = queue.firstIndex(where: { $0.id == id }),
              queue[index].status == .sending
        else { return false }
        queue[index].dispatchedBrokerGeneration = brokerGeneration
        return true
    }

    /// Pop the head only if it's currently `.sending`. Returns it. Used by
    /// the flusher's success path.
    @discardableResult
    public func popQueueHead() -> QueuedPrompt? {
        guard !queue.isEmpty, queue[0].status == .sending else { return nil }
        let item = queue.removeFirst()
        if forceSendAfterSendingHeadId == item.id {
            forceSendAfterSendingHeadId = nil
        }
        return item
    }

    public static let heldAfterFailedTurnMessage = "Not sent because the previous turn failed."

    /// A turn failed, so the prompt behind it waits for the user instead of
    /// flushing into the same failure. Sets `lastError` in place on the first
    /// item other than `consumedId`, which may still sit at the head while its
    /// wake confirmation saves. Never reorders and never touches provenance or
    /// uncertainty. An item being force-sent is the user's call, and goes out.
    @discardableResult
    public func holdNextQueuedPrompt(after consumedId: UUID?) -> Bool {
        guard let index = queue.firstIndex(where: { $0.id != consumedId }),
              queue[index].id != forceSendAfterSendingHeadId,
              queue[index].isHoldableAfterFailedTurn,
              // Already waiting for the limit to clear, and drains by itself then.
              !queue[index].isHeld(by: usageLimit)
        else { return false }
        queue[index].lastError = Self.heldAfterFailedTurnMessage
        return true
    }

    /// Roll the `.sending` head back to `.pending` with an error message.
    /// Used by the flusher's failure path. Keeps the item at the head so
    /// the user sees "Retry" on the bubble.
    public func setQueueHeadError(
        _ message: String,
        advancesBrokerOperationAttempt: Bool = false,
        clearDispatchProvenance: Bool = false
    ) {
        guard !queue.isEmpty else { return }
        var item = queue.removeFirst()
        item.status = .pending
        if clearDispatchProvenance || advancesBrokerOperationAttempt {
            item.dispatchedBrokerGeneration = nil
            item.deliveryUncertain = false
        }
        if advancesBrokerOperationAttempt {
            item.advanceBrokerOperationAttempt()
        }
        item.lastError = message

        if let forcedId = forceSendAfterSendingHeadId,
           let forcedIndex = queue.firstIndex(where: { $0.id == forcedId }) {
            queue.insert(item, at: min(forcedIndex + 1, queue.count))
        } else {
            queue.insert(item, at: 0)
        }
        forceSendAfterSendingHeadId = nil
    }

    /// Replace the queue wholesale with a normalized restore set. Called
    /// from `ACPSessionManager.openSession` after pulling rows from the
    /// store. `.sending` items get flipped to `.pending` here so the
    /// flusher re-attempts on next idle.
    ///
    /// Set `useLiveTranscript` only when restoring this session's cached queue;
    /// a queue loaded from storage can belong to a newer transcript snapshot.
    /// Returns whether an uncertain item was dropped as already delivered,
    /// so the caller can persist the shorter queue.
    @discardableResult
    public func restoreQueue(
        _ items: [QueuedPrompt],
        markLegacySendingUncertain: Bool = false,
        knownUnsentDispatches: Set<UUID> = [],
        useLiveTranscript: Bool = false
    ) -> Bool {
        forceSendAfterSendingHeadId = nil
        var newlyUncertain: Set<UUID> = []
        queue = items.map { item in
            guard knownUnsentDispatches.contains(item.id) else {
                let restored = item.normalizedAfterRestore(markLegacySendingUncertain: markLegacySendingUncertain)
                if restored.deliveryUncertain, !item.deliveryUncertain { newlyUncertain.insert(item.id) }
                return restored
            }
            var restored = item.normalizedAfterRestore(markLegacySendingUncertain: false)
            restored.dispatchedBrokerGeneration = nil
            return restored
        }
        let dropped = dropDeliveredQueuedPrompts(
            newlyUncertain: newlyUncertain, useLiveTranscript: useLiveTranscript)
        if usageLimit == nil {
            usageLimit = usageLimitResumeItem?.usageLimit
        }
        return dropped
    }

    /// Restore a persisted queue and Limited state as one snapshot. The queue
    /// is published first, so an observer never sees the limit without the
    /// resume item that makes it non-actionable. The row's limit wins; the
    /// resume item covers rows written before `usage_limit` existed.
    @discardableResult
    public func restoreQueue(
        _ items: [QueuedPrompt],
        markLegacySendingUncertain: Bool,
        persistedUsageLimit: ACPUsageLimit?
    ) -> Bool {
        let dropped = restoreQueue(items, markLegacySendingUncertain: markLegacySendingUncertain)
        usageLimit = persistedUsageLimit ?? usageLimitResumeItem?.usageLimit
        return dropped
    }

    /// Recorded queued prompts the stored transcript shows the agent already
    /// answered, set at hydration. Their delivery is not uncertain: offering
    /// Retry would resend a prompt the agent holds, so they are dropped.
    public var deliveredQueuedPromptIDs: Set<UUID> = []

    /// Drops uncertain prompts the transcript shows answered, when they were
    /// ordinary `session/prompt` sends: ones that just became uncertain, or
    /// that kept broker dispatch provenance from an earlier reconnect. A
    /// follow-up steered into a running turn has no provenance and records
    /// its row before steering is confirmed, so output after it is no proof.
    /// A turn that failed after partial output keeps its error and Retry.
    ///
    /// With auto-continue on, the dropped prompt's continuation is queued here
    /// rather than held in memory until an attach succeeds: the shortened queue
    /// can be persisted before then, and a failed attach would otherwise lose
    /// the only record that the turn needs continuing. Returns whether the
    /// queue changed.
    private func dropDeliveredQueuedPrompts(
        newlyUncertain: Set<UUID>, useLiveTranscript: Bool = true
    ) -> Bool {
        for index in queue.indices where newlyUncertain.contains(queue[index].id) {
            queue[index].awaitingInterruptionResume = true
        }
        guard queue.contains(where: \.deliveryUncertain) else { return false }
        // Only cached-queue recovery shares the live transcript's snapshot.
        // A queue loaded from storage may precede its transcript refresh.
        let liveDelivered = useLiveTranscript
            ? QueuedPrompt.deliveredRecordedPromptIDs(in: queue, liveTranscript: transcript.messages)
            : []
        let delivered = deliveredQueuedPromptIDs.union(liveDelivered)
        guard !delivered.isEmpty else { return false }
        let count = queue.count
        queue.removeAll { item in
            item.deliveryUncertain
                && item.lastError == QueuedPrompt.deliveryUncertaintyMessage
                && delivered.contains(item.id)
                && (newlyUncertain.contains(item.id) || item.dispatchedBrokerGeneration != nil)
        }
        guard queue.count != count else { return false }
        if continuesInterruptedTurns() { enqueueInterruptedTurnContinuation() }
        return true
    }

    /// Whether the "Continue interrupted sessions after restart" setting is on.
    public var continuesInterruptedTurns: @MainActor () -> Bool = { false }

    /// A turn sent directly, not through the queue, is in flight. Set when its
    /// prompt starts and cleared when any turn completes; persisted so a
    /// launch can find a turn the app exited during, which leaves no queue row.
    public var directTurnInFlight = false

    private func enqueueInterruptedTurnContinuation() {
        let insertAt = queue.firstIndex { $0.status == .pending } ?? queue.endIndex
        queue.insert(
            QueuedPrompt(blocks: [.text(QueuedPrompt.interruptedTurnContinueText)], interruptedTurnContinuation: true),
            at: insertAt)
    }

    public static let interruptedTurnContinueText = QueuedPrompt.interruptedTurnContinueText

    /// Live agent output means a restored turn is already progressing. Drop
    /// any continuation that has not started and clear the launch marker so a
    /// later relaunch does not recreate it. A sending continuation stays: the
    /// activity may be its own response.
    public func dismissInterruptedTurnRecoveryAfterActivity() -> (
        queueChanged: Bool,
        directTurnChanged: Bool
    ) {
        let directTurnChanged = directTurnInFlight
        directTurnInFlight = false
        let previousQueueCount = queue.count
        queue.removeAll { $0.interruptedTurnContinuation && $0.status == .pending }
        return (queue.count != previousQueueCount, directTurnChanged)
    }

    /// Consumes the interruptions recorded since the last attach. With
    /// `resume`, uncertain prompts are released for resending and a turn the
    /// agent had started answering after hydration gets a continue prompt at
    /// the head of the queue. Without it they stay held for an explicit Retry.
    /// A turn the stored transcript already showed answered was handled when
    /// it was dropped. An interrupted direct turn is consumed the same way:
    /// continued with `resume`, otherwise forgotten. Callers persist
    /// `directTurnInFlight` when it was set.
    ///
    /// Returns whether the queue needs persisting: true whenever an
    /// interruption was recorded, even when held, because restoring rewrote
    /// the stored `.sending` item as `.pending` and uncertain. Left stored as
    /// `.sending`, a later launch with the setting on would treat the same
    /// prompt as newly interrupted and resend it.
    @discardableResult
    public func consumeInterruptedTurns(resume: Bool) -> Bool {
        let itemIDs = Set(queue.filter(\.awaitingInterruptionResume).map(\.id))
        var answeredTurn = directTurnInFlight && !queue.contains(where: \.isInterruptedTurnContinuation)
        directTurnInFlight = false
        for index in queue.indices { queue[index].awaitingInterruptionResume = false }
        guard resume else {
            // A continuation queued while the setting was on is Alas's own, not
            // the user's: with it off now, it must not be sent.
            let count = queue.count
            queue.removeAll { $0.isInterruptedTurnContinuation }
            return !itemIDs.isEmpty || queue.count != count
        }
        var changed = !itemIDs.isEmpty
        // `deliveredQueuedPromptIDs` is a hydration snapshot. A prompt sent
        // and answered after hydration is only visible in the live
        // transcript, and resending it would repeat the agent's side effects.
        let liveDelivered = QueuedPrompt.deliveredRecordedPromptIDs(
            in: queue, liveTranscript: transcript.messages)
        for item in queue where itemIDs.contains(item.id)
            && item.deliveryUncertain
            && item.lastError == QueuedPrompt.deliveryUncertaintyMessage {
            if liveDelivered.contains(item.id) {
                queue.removeAll { $0.id == item.id }
                answeredTurn = true
            } else {
                changed = retryQueueItem(id: item.id) || changed
            }
        }
        if answeredTurn {
            enqueueInterruptedTurnContinuation()
            changed = true
        }
        return changed
    }

    /// Holds prompts dispatched on a broker generation that this connection
    /// cannot adopt. Queue items with no dispatch provenance remain eligible.
    @discardableResult
    public func markQueuedPromptsUncertain(afterBrokerGeneration generation: ACPBrokerGeneration) -> Bool {
        var newlyUncertain: Set<UUID> = []
        for index in queue.indices {
            guard let dispatchedGeneration = queue[index].dispatchedBrokerGeneration,
                  dispatchedGeneration != generation,
                  !queue[index].deliveryUncertain
            else { continue }
            queue[index].markDeliveryUncertain()
            newlyUncertain.insert(queue[index].id)
        }
        let dropped = dropDeliveredQueuedPrompts(newlyUncertain: newlyUncertain)
        return !newlyUncertain.isEmpty || dropped
    }

    /// Mark any pending/in_progress tool calls as canceled. Called when
    /// the user interrupts streaming so spinners stop and the rendered
    /// status reflects reality (the agent isn't coming back to finish
    /// these). Returns the indices of mutated messages so callers can
    /// persist them.
    public func cancelInFlightToolCalls(at timestamp: Date = Date()) -> [Int] {
        var changed: [Int] = []
        let backgroundToolIds = Set(activeBackgroundTasks.compactMap(\.toolCallId))
        for i in transcript.messages.indices {
            // A subagent row mirrors its child's own lifecycle, which the
            // agent reports: a background child can outlive the parent's
            // cancel, so stopping the parent must not claim it stopped.
            if case .toolCall(var tc) = transcript.messages[i],
               ACPBackgroundTask(toolCall: tc) == nil,
               ACPSubagentRowDescriptor(toolCall: tc) == nil,
               !backgroundToolIds.contains(tc.toolCallId),
               tc.status == "in_progress" || tc.status == "pending" {
                tc.status = "canceled"
                if tc.executionStartedAt != nil, tc.executionFinishedAt == nil {
                    tc.executionFinishedAt = timestamp
                }
                transcript.replaceMessage(at: i, with: .toolCall(tc))
                changed.append(i)
            }
        }
        return changed
    }

    /// Composer-facing normalized chip state. Recomputed on each access
    /// from the current `availableModels` / `availableModes` /
    /// `availableConfigOptions` / `currentModel` / `currentMode`. Cheap —
    /// the inputs are small lists.
    public var chipState: ACPChipState {
        ACPChipState.normalize(
            agentId: agentId,
            availableModels: availableModels,
            currentModel: currentModel,
            availableModes: availableModes,
            currentMode: currentMode,
            configOptions: availableConfigOptions)
    }

    // MARK: helpers

    /// Concatenate tool-call content entries into one text blob suitable
    /// for the expanded tool card. Non-text variants are rendered as
    /// readable placeholders so the user can see something happened.
    private static func flatten(_ items: [ACPToolCallContent]) -> String {
        var out: [String] = []
        for item in items {
            switch item {
            case .content(.text(let s)):
                out.append(s)
            case .content(.resourceLink), .content(.image), .content(.blobResource):
                // Asset blocks are preserved on `ToolCall.assets`; including
                // text placeholders here corrupts wrapped prose/code output
                // when an update contains both text and assets.
                continue
            case .content(.resource(_, _, let text)):
                out.append(text)
            case .diff(let path, _, _, _, _, let patch?):
                // An exact patch shows its hunks, or that it is unavailable;
                // `ToolCall.diffs` keeps the validated text.
                out.append(ACPToolCallDiff.flattenedText(path: path, payload: patch))
            case .diff(let path, let old, let new, _, _, nil):
                var lines: [String] = ["--- \(path)"]
                if let old, !old.isEmpty {
                    for line in Self.diffLines(old) {
                        lines.append("-\(line)")
                    }
                }
                for line in Self.diffLines(new) {
                    lines.append("+\(line)")
                }
                out.append(lines.joined(separator: "\n"))
            case .terminal:
                // IDs are tracked on tc.terminalIds; the UI renders the live
                // tail structurally, so no text placeholder is appended here.
                continue
            case .session:
                // Tracked on tc.childSessionIds; the row offers to reveal the child.
                continue
            case .unknown:
                // Skipped rather than rendered empty.
                continue
            }
        }
        return out.joined(separator: "\n")
    }

    /// Correlates adapter-supplied diff statistics (AIR extension,
    /// `_meta.jetbrains.air.diffStats` on a `diff` content block) into the
    /// most recent `.fileEdit` transcript row for the same path *and* the
    /// same before/after text.
    ///
    /// `fs/write_text_file` only sees before/after text and falls back to
    /// `ACPFileWriter`'s crude line-set heuristic; when the same edit's
    /// tool call later reports the adapter's real patch counts, prefer
    /// those. Matching on content as well as path (not path alone) keeps a
    /// same-path-but-different-content diff — a stale preview, or a later
    /// unrelated edit to the same file — from clobbering an earlier row's
    /// counts; a diff item without stats, or with no matching file edit,
    /// is a no-op and the heuristic count stands.
    ///
    /// `worktreeRoot`, when supplied, normalizes an absolute diff path to
    /// worktree-relative before matching — `.fileEdit.path` is always
    /// stored relative (see `ACPSessionRunner.appendAndPersistFileEdit`),
    /// but the diff block's own path is whatever the adapter reported.
    private func applyDiffStatsFromToolCallContent(
        _ items: [ACPToolCallContent],
        worktreeRoot: String?
    ) -> Set<Int> {
        var touched: Set<Int> = []
        for item in items {
            guard case .diff(let path, let oldText, let newText, _, let diffStats?, _) = item else { continue }
            let relativePath = Self.relativeToWorktreeRoot(path, worktreeRoot: worktreeRoot)
            guard let index = transcript.messages.lastIndex(where: {
                if case .fileEdit(_, let edit) = $0 {
                    return edit.path == relativePath && edit.oldText == oldText && edit.newText == newText
                }
                return false
            }), case .fileEdit(let id, var edit) = transcript.messages[index] else { continue }
            guard edit.added != diffStats.added || edit.removed != diffStats.removed else { continue }
            edit.added = diffStats.added
            edit.removed = diffStats.removed
            transcript.replaceMessage(at: index, with: .fileEdit(id: id, edit))
            touched.insert(index)
        }
        return touched
    }

    /// Mirrors `ACPSessionRunner.relativeToWorktree`: converts an absolute
    /// path under `worktreeRoot` to worktree-relative. Returns `path`
    /// unchanged when `worktreeRoot` is nil or `path` isn't under it (it
    /// may already be relative).
    private static func relativeToWorktreeRoot(_ path: String, worktreeRoot: String?) -> String {
        guard let worktreeRoot else { return path }
        let root = URL(fileURLWithPath: worktreeRoot).standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        guard target.hasPrefix(prefix) else { return path }
        return String(target.dropFirst(prefix.count))
    }

    /// Split a diff hunk into lines while preserving blank lines inside
    /// the content. Drops the empty trailing substring that
    /// `split(omittingEmptySubsequences: false)` produces for inputs
    /// ending in a newline — without this, every normal source-file diff
    /// renders with a spurious empty `-` or `+` line.
    private static func diffLines(_ s: String) -> [Substring] {
        var parts = s.split(separator: "\n", omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts
    }

    /// First non-empty line of `full`, truncated to ~80 chars. Used as
    /// the collapsed-row teaser.
    private static func previewLine(_ full: String) -> String? {
        let firstLine = full.split(separator: "\n", omittingEmptySubsequences: true).first
            ?? full[full.startIndex..<full.endIndex]
        let s = String(firstLine).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        return s.count > 80 ? String(s.prefix(80)) + "…" : s
    }

    private static func mergeTerminalIds(_ primary: [String], _ secondary: [String]) -> [String] {
        var seen = Set<String>()
        var merged: [String] = []
        for terminalId in primary + secondary where seen.insert(terminalId).inserted {
            merged.append(terminalId)
        }
        return merged
    }

    private static func extractMetadataTerminalIds(_ metadata: AnyCodable?, includeExit: Bool = true) -> [String] {
        guard let root = Self.metadataObject(metadata) else { return [] }
        let fields = includeExit
            ? ["terminal_info", "terminal_output", "terminal_output_delta", "terminal_exit"]
            : ["terminal_info", "terminal_output", "terminal_output_delta"]
        return fields.compactMap { field in
            guard let object = Self.metadataObject(root[field]) else { return nil }
            return Self.metadataScalarString(object["terminal_id"])
        }
    }

    public static func mergeMetadata(_ existing: AnyCodable?, _ update: AnyCodable) -> AnyCodable {
        guard var merged = Self.metadataObject(existing),
              let updateObject = Self.metadataObject(update) else {
            return update
        }
        for (key, value) in updateObject {
            if key == "contextCompaction",
               let existingCompaction = Self.metadataObject(merged[key]),
               let updatedCompaction = Self.metadataObject(value) {
                merged[key] = AnyCodable(existingCompaction.merging(updatedCompaction) { _, update in update })
            } else {
                merged[key] = value
            }
        }
        return AnyCodable(merged)
    }

    private static func metadataString(_ value: AnyCodable?) -> String? {
        guard let value else { return nil }
        if let string = value.value as? String { return boundedMetadataPreview(string) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8).map(boundedMetadataPreview)
    }

    private static func boundedMetadataPreview(_ string: String) -> String {
        guard string.count > metadataPreviewLimit else { return string }
        return String(string.prefix(metadataPreviewLimit)) + "… [truncated]"
    }

    private func applyToolCallMetadata(_ metadata: AnyCodable?, replaying: Bool = false) {
        guard let root = Self.metadataObject(metadata) else { return }

        if let info = Self.metadataObject(root["terminal_info"]),
           let terminalId = Self.metadataScalarString(info["terminal_id"]) {
            if shouldApplyMetadataTerminalSideEffect(terminalId: terminalId, replaying: replaying) {
                terminalHost.recordMetadataTerminalInfo(
                    terminalId: terminalId,
                    cwd: Self.metadataScalarString(info["cwd"]))
            }
        }

        if let output = Self.metadataObject(root["terminal_output"]),
           let terminalId = Self.metadataScalarString(output["terminal_id"]),
           let text = Self.metadataScalarString(output["data"]) {
            if shouldApplyMetadataTerminalSideEffect(
                terminalId: terminalId,
                replaying: replaying,
                replace: true
            ) {
                terminalHost.appendMetadataOutput(
                    terminalId: terminalId,
                    data: Data(text.utf8),
                    replace: true)
            }
        }

        if let delta = Self.metadataObject(root["terminal_output_delta"]),
           let terminalId = Self.metadataScalarString(delta["terminal_id"]),
           let text = Self.metadataScalarString(delta["data"]) {
            if shouldApplyMetadataTerminalSideEffect(
                terminalId: terminalId,
                replaying: replaying,
                replace: false
            ) {
                terminalHost.appendMetadataOutput(
                    terminalId: terminalId,
                    data: Data(text.utf8),
                    replace: false)
            }
        }

        if let exit = Self.metadataObject(root["terminal_exit"]),
           let terminalId = Self.metadataScalarString(exit["terminal_id"]) {
            if shouldApplyMetadataTerminalExitSideEffect(terminalId: terminalId, replaying: replaying) {
                terminalHost.recordMetadataExit(
                    terminalId: terminalId,
                    exitStatus: ACPTerminalExitStatus(
                        exitCode: Self.metadataInt(exit["exit_code"]),
                        signal: Self.metadataScalarString(exit["signal"])))
            }
        }
    }

    private func shouldApplyMetadataTerminalSideEffect(
        terminalId: String,
        replaying: Bool,
        replace: Bool = false
    ) -> Bool {
        guard replaying else { return true }
        if replace { return true }
        if replayCreatedMetadataTerminalIds.contains(terminalId) { return true }
        if let terminal = terminalHost.terminal(id: terminalId),
           terminal.retainedByteCount > 0 || terminal.exitStatus != nil {
            return false
        }
        replayCreatedMetadataTerminalIds.insert(terminalId)
        return true
    }

    private func shouldApplyMetadataTerminalExitSideEffect(terminalId: String, replaying: Bool) -> Bool {
        guard replaying else { return true }
        if replayCreatedMetadataTerminalIds.contains(terminalId) { return true }
        if let terminal = terminalHost.terminal(id: terminalId) {
            return terminal.exitStatus == nil
        }
        replayCreatedMetadataTerminalIds.insert(terminalId)
        return true
    }

    private static func metadataObject(_ value: AnyCodable?) -> [String: AnyCodable]? {
        if let dict = value?.value as? [String: AnyCodable] { return dict }
        if let dict = value?.value as? [String: Any] {
            return dict.mapValues { raw in
                (raw as? AnyCodable) ?? AnyCodable(raw)
            }
        }
        return nil
    }

    private static func metadataScalarString(_ value: AnyCodable?) -> String? {
        guard let raw = value?.value, !(raw is NSNull) else { return nil }
        return raw as? String
    }

    private static func metadataBool(_ value: AnyCodable?) -> Bool? {
        guard let raw = value?.value, !(raw is NSNull) else { return nil }
        return raw as? Bool
    }

    private static func metadataInt(_ value: AnyCodable?) -> Int? {
        guard let raw = value?.value, !(raw is NSNull) else { return nil }
        if let int = raw as? Int { return int }
        if let double = raw as? Double, double.rounded(.towardZero) == double {
            return Int(exactly: double)
        }
        return nil
    }

    private static func metadataDouble(_ value: AnyCodable?) -> Double? {
        guard let raw = value?.value, !(raw is NSNull) else { return nil }
        if let double = raw as? Double, double.isFinite { return double }
        if let int = raw as? Int { return Double(int) }
        return nil
    }

    private static func metadataDate(_ value: AnyCodable?) -> Date? {
        metadataDouble(value).map { Date(timeIntervalSince1970: $0 / 1_000) }
    }

    private static func metadataArray(_ value: AnyCodable?) -> [AnyCodable]? {
        if let array = value?.value as? [AnyCodable] { return array }
        if let array = value?.value as? [Any] {
            return array.map { raw in
                (raw as? AnyCodable) ?? AnyCodable(raw)
            }
        }
        return nil
    }

    private static func extractTerminalIds(_ items: [ACPToolCallContent]) -> [String] {
        items.compactMap { if case .terminal(let id) = $0 { return id } else { return nil } }
    }

    /// The sessions a call acts on only accumulate: a later update that
    /// leaves out the `session` item does not unlink the child.
    static func mergeChildSessionIds(_ existing: [String], _ items: [ACPToolCallContent]) -> [String] {
        var merged = existing
        for case .session(let id) in items where !merged.contains(id) { merged.append(id) }
        return merged
    }

    private static func mergeAssets(
        _ primary: [ACPMessage.ToolCallAsset],
        _ secondary: [ACPMessage.ToolCallAsset]
    ) -> [ACPMessage.ToolCallAsset] {
        var seen = Set<ACPMessage.ToolCallAsset>()
        var merged: [ACPMessage.ToolCallAsset] = []
        for asset in primary + secondary where seen.insert(asset).inserted {
            merged.append(asset)
        }
        return merged
    }

    private static func extractAssets(_ items: [ACPToolCallContent]) -> [ACPMessage.ToolCallAsset] {
        items.compactMap { item in
            guard case .content(let block) = item else { return nil }
            switch block {
            case .image(let data, let uri, let mime):
                return .image(data: data, uri: uri, mimeType: mime, name: Self.assetName(from: uri))
            case .resourceLink(let uri, let name):
                return .resource(uri: uri, name: name)
            case .resource(let uri, let mime, _), .blobResource(let uri, let mime, _):
                // Name and type only: bytes must not reach a persisted asset.
                return .resource(uri: uri, name: Self.assetName(from: uri), mimeType: mime)
            case .text:
                return nil
            }
        }
    }

    private static func extractRawOutputAssets(_ value: AnyCodable?) -> [ACPMessage.ToolCallAsset] {
        var assets: [ACPMessage.ToolCallAsset] = []
        collectRawOutputAssets(value, into: &assets)
        return mergeAssets([], assets)
    }

    private static func collectRawOutputAssets(_ value: AnyCodable?, into assets: inout [ACPMessage.ToolCallAsset]) {
        guard let value else { return }

        if let object = metadataObject(value) {
            if let data = metadataScalarString(object["b64_json"]), !data.isEmpty {
                assets.append(.image(data: data, mimeType: "image/png"))
            }
            let rawData = metadataScalarString(object["data"])
            let mimeDataType = rawOutputMimeType(object)
            let consumedDataImage: Bool
            if let data = rawData,
               let mimeType = dataImageMimeType(data) {
                assets.append(.image(data: data, mimeType: mimeType))
                consumedDataImage = true
            } else if let data = rawData,
                      let mimeType = mimeDataType,
                      mimeType.lowercased().hasPrefix("image/"),
                      !data.isEmpty {
                assets.append(.image(data: data, mimeType: mimeType))
                consumedDataImage = true
            } else {
                consumedDataImage = false
            }
            if let uri = metadataScalarString(object["url"]),
               rawOutputURLLooksLikeImage(uri, in: object) {
                assets.append(.image(
                    data: nil,
                    uri: uri,
                    mimeType: dataImageMimeType(uri) ?? rawOutputMimeType(object),
                    name: assetName(from: uri)))
            }

            for (key, child) in object
                where key != "b64_json"
                    && key != "url"
                    && !(key == "data" && consumedDataImage) {
                collectRawOutputAssets(child, into: &assets)
            }
            return
        }

        if let array = metadataArray(value) {
            for child in array {
                collectRawOutputAssets(child, into: &assets)
            }
            return
        }

        if let string = metadataScalarString(value),
           let mimeType = dataImageMimeType(string) {
            assets.append(.image(data: string, mimeType: mimeType))
        } else if let string = metadataScalarString(value),
                  let data = string.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) {
            collectRawOutputAssets(AnyCodable(json), into: &assets)
        }
    }

    private static func dataImageMimeType(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("data:image/"),
              let semicolon = trimmed.firstIndex(of: ";")
        else { return nil }
        return String(trimmed[..<semicolon].dropFirst("data:".count))
    }

    private static func rawOutputURLLooksLikeImage(_ uri: String, in object: [String: AnyCodable]) -> Bool {
        if dataImageMimeType(uri) != nil { return true }
        if rawOutputMimeType(object)?.lowercased().hasPrefix("image/") == true { return true }
        if metadataScalarString(object["type"])?.lowercased() == "image" { return true }
        if object["revised_prompt"] != nil { return true }
        let pathExtension = URL(string: uri)?.pathExtension.lowercased()
            ?? URL(fileURLWithPath: uri).pathExtension.lowercased()
        switch pathExtension {
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "tiff", "webp":
            return true
        default:
            return false
        }
    }

    private static func rawOutputMimeType(_ object: [String: AnyCodable]) -> String? {
        metadataScalarString(object["mimeType"])
            ?? metadataScalarString(object["mime_type"])
            ?? metadataScalarString(object["mimetype"])
    }

    private static func extractStoredRawOutputAssets(
        _ rawOutput: String?,
        existingAssets: [ACPMessage.ToolCallAsset]
    ) -> [ACPMessage.ToolCallAsset] {
        guard let rawOutput else { return [] }
        let parsedAssets = extractRawOutputAssets(AnyCodable(rawOutput))
        if !parsedAssets.isEmpty { return parsedAssets }

        let lower = rawOutput.lowercased()
        guard lower.contains("\"b64_json\"")
            || lower.contains("data:image/")
            || lower.contains("\"data\"")
            || lower.contains("\"url\"")
            || lower.contains("\"mimetype\"")
            || lower.contains("\"mime_type\"")
        else { return [] }
        if lower.contains("[truncated]") {
            return existingAssets.filter { $0.kind == .image }
        }
        return existingAssets.filter { asset in
            guard asset.kind == .image else { return false }
            if let data = asset.data,
               !data.isEmpty,
               rawOutput.contains(String(data.prefix(128))) {
                return true
            }
            if let uri = asset.uri, rawOutput.contains(uri) { return true }
            if let uri = asset.uri,
               Self.rawOutputContainsStableURIPrefix(rawOutput, uri: uri) {
                return true
            }
            return false
        }
    }

    private static func rawOutputContainsStableURIPrefix(_ rawOutput: String, uri: String) -> Bool {
        guard uri.count >= 128 else { return false }
        if dataImageMimeType(uri) != nil {
            return rawOutput.contains(String(uri.prefix(128)))
        }
        guard let components = URLComponents(string: uri),
              components.scheme != nil,
              components.host != nil
        else { return false }
        return rawOutput.contains(String(uri.prefix(128)))
    }

    private static func assetName(from uri: String?) -> String? {
        guard let uri, !uri.isEmpty else { return nil }
        if uri.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("data:") {
            return nil
        }
        return URL(string: uri)?.lastPathComponent
            ?? URL(fileURLWithPath: uri).lastPathComponent
    }

    private func applySessionInfoUpdate(
        _ info: ACPSessionInfoUpdate,
        tracksRetryStatus: Bool
    ) {
        switch info.title {
        case .absent:
            break
        case .null:
            if titleSource != .manual {
                title = "New session"
                titleSource = .placeholder
            }
        case .value(let rawTitle):
            if let trimmed = PromptProse.agentTitle(rawTitle), titleSource != .manual {
                title = trimmed
                titleSource = .provider
            }
        }
        applyGoalMetadata(info.metadata)
        // A negotiated session reports retries through its failure records.
        if tracksRetryStatus, sessionFailure == nil { applyRetryMetadata(info.metadata) }
    }

    public func clearRetryStatus() {
        guard retryStatus != nil else { return }
        retryStatus = nil
    }

    func setRetryableFailure(_ failure: ACPRetryableFailure) {
        retryableFailure = failure
    }

    public func clearRetryableFailure() {
        guard retryableFailure != nil else { return }
        retryableFailure = nil
    }

    /// Starts one recovery incident. Returns false when the same disconnect
    /// was already recorded, so callers can avoid duplicate transcript events.
    @discardableResult
    public func beginConnectionRecovery() -> Bool {
        guard connectionRecoveryState == nil else { return false }
        connectionRecoveryState = .disconnected
        return true
    }

    public func scheduleConnectionRecoveryAttempt(
        _ attempt: Int,
        maxAttempts: Int,
        retryAt: Date
    ) {
        guard connectionRecoveryState != nil else { return }
        connectionRecoveryState = .waiting(
            attempt: attempt,
            maxAttempts: maxAttempts,
            retryAt: retryAt
        )
    }

    public func beginConnectionRecoveryAttempt() {
        switch connectionRecoveryState {
        case .waiting(let attempt, let maxAttempts, _):
            connectionRecoveryState = .reconnecting(
                attempt: attempt,
                maxAttempts: maxAttempts
            )
        case .disconnected, .exhausted:
            connectionRecoveryState = .reconnecting(attempt: nil, maxAttempts: nil)
        case .reconnecting, nil:
            break
        }
    }

    public func exhaustConnectionRecovery(attempts: Int? = nil) {
        guard connectionRecoveryState != nil else { return }
        connectionRecoveryState = .exhausted(attempts: attempts)
    }

    /// Consumes the active incident exactly once. A true result tells the
    /// successful attach path to append the compact "reconnected" event.
    @discardableResult
    public func completeConnectionRecovery() -> Bool {
        guard connectionRecoveryState != nil else { return false }
        connectionRecoveryState = nil
        return true
    }

    public func clearConnectionRecovery() {
        connectionRecoveryState = nil
    }

    private func applyRetryMetadata(_ metadata: AnyCodable?) {
        guard let root = Self.metadataObject(metadata),
              let codex = Self.metadataObject(root["codex"]),
              codex.keys.contains("error")
        else { return }
        guard let error = Self.metadataObject(codex["error"]),
              Self.metadataBool(error["willRetry"]) == true
        else {
            clearRetryStatus()
            return
        }
        retryStatus = ACPRetryStatus(
            turnId: Self.metadataScalarString(error["turnId"]),
            detail: Self.metadataScalarString(error["message"]).flatMap(Self.retryDetail)
        )
    }

    private static func retryDetail(_ message: String) -> String? {
        let compact = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        return String(compact.prefix(240))
    }

    private func applyGoalMetadata(_ metadata: AnyCodable?) {
        guard let metadata,
              let root = Self.metadataObject(metadata)
        else { return }

        if let goal = root["goal"] {
            applyGoalValue(goal)
        } else if let codex = Self.metadataObject(root["codex"]),
                  let goal = codex["goal"] {
            applyGoalValue(goal)
        }
    }

    private func applyGoalValue(_ value: AnyCodable) {
        if value.value is NSNull {
            currentGoal = nil
            return
        }
        guard let goal = Self.metadataObject(value) else { return }

        let objective: String
        if let rawObjective = Self.metadataScalarString(goal["objective"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawObjective.isEmpty {
            objective = rawObjective
        } else if let existing = currentGoal {
            objective = existing.objective
        } else {
            return
        }

        currentGoal = ACPGoalState(
            objective: objective,
            status: goal.keys.contains("status") ? Self.metadataScalarString(goal["status"]) : currentGoal?.status,
            tokenBudget: goal.keys.contains("tokenBudget") ? Self.metadataInt(goal["tokenBudget"]) : currentGoal?.tokenBudget,
            createdAt: goal.keys.contains("createdAt") ? Self.metadataDate(goal["createdAt"]) : currentGoal?.createdAt,
            updatedAt: goal.keys.contains("updatedAt") ? Self.metadataDate(goal["updatedAt"]) : currentGoal?.updatedAt,
            tokensUsed: goal.keys.contains("tokensUsed") ? Self.metadataInt(goal["tokensUsed"]) : currentGoal?.tokensUsed,
            timeUsedSeconds: goal.keys.contains("timeUsedSeconds") ? Self.metadataDouble(goal["timeUsedSeconds"]) : currentGoal?.timeUsedSeconds,
            iterations: goal.keys.contains("iterations") ? Self.metadataInt(goal["iterations"]) : currentGoal?.iterations,
            lastReason: goal.keys.contains("lastReason") ? Self.metadataScalarString(goal["lastReason"]) : currentGoal?.lastReason)
    }

    /// Best-effort strip of a single pair of markdown code fences that
    /// wrap the entire tool output. Claude sometimes returns its output
    /// inside a ```…``` block; Codex returns raw text. The opening fence
    /// is only recognized at line 1 col 0 so a fence inside the real
    /// output is left alone. The trailing fence is dropped only when
    /// `isFinal` is true — mid-stream we can't tell a closing ``` from a
    /// line of real output that happens to be three backticks.
    public static func stripWrappingFence(_ full: String, isFinal: Bool) -> String {
        guard !full.isEmpty else { return full }
        var lines = full.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first, isOpeningFence(first) else { return full }
        lines.removeFirst()
        if isFinal {
            var trailingEmpty = 0
            while let last = lines.last, last.isEmpty {
                lines.removeLast()
                trailingEmpty += 1
            }
            if lines.last == "```" {
                lines.removeLast()
            } else {
                for _ in 0..<trailingEmpty { lines.append("") }
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func wrappingFenceLanguage(_ full: String) -> String? {
        guard let first = full.split(separator: "\n", omittingEmptySubsequences: false).first else {
            return nil
        }
        let line = String(first)
        guard line.hasPrefix("```") else { return nil }
        return ACPCodeLanguage.highlighterExtension(for: String(line.dropFirst(3)))
    }

    private static func isOpeningFence(_ line: String) -> Bool {
        guard line.hasPrefix("```") else { return false }
        let rest = line.dropFirst(3)
        return rest.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "-" }
    }

    /// Terminal tool-call statuses; see `ACPToolCall.isFinalStatus`, which
    /// `ACPToolCallGrouping.isFinished` shares. Pure, hence `nonisolated`.
    public nonisolated static func isFinalStatus(_ status: String) -> Bool {
        ACPToolCall.isFinalStatus(status)
    }

    private func text(of block: ACPContentBlock) -> String {
        if case .text(let s) = block { return s }
        return ""
    }

    private func lastAgent() -> Int? {
        for i in stride(from: transcript.messages.count - 1, through: 0, by: -1) {
            // STOP on .user — every new user turn starts a fresh
            // agent reply. Without this the agent's response to a NEW
            // prompt gets appended to the previous turn's trailing
            // agent message, breaking the conversation order.
            if case .user = transcript.messages[i] { return nil }
            if transcript.messages[i].isInterruptedTurnContinuationNotice { return nil }
            if case .agent = transcript.messages[i] { return i }
            if case .toolCall = transcript.messages[i] { return nil }
            if case .fileEdit = transcript.messages[i] { return nil }
            if case .visualAid = transcript.messages[i] { return nil }
            if case .artifact = transcript.messages[i] { return nil }
            if case .questionAnswer = transcript.messages[i] { return nil }
            if case .outcomeCard = transcript.messages[i] { return nil }
        }
        return nil
    }
    private func lastThought() -> Int? {
        for i in stride(from: transcript.messages.count - 1, through: 0, by: -1) {
            if case .user = transcript.messages[i] { return nil }
            if transcript.messages[i].isInterruptedTurnContinuationNotice { return nil }
            if case .thought = transcript.messages[i] { return i }
            if case .agent = transcript.messages[i] { return nil }
            if case .toolCall = transcript.messages[i] { return nil }
            // A file edit closes the current output run, matching lastAgent()
            // and markCompletedOutputBoundary(); a thought after an edit is a
            // new bubble, so a legacy chunk (or a replay continuation adopted
            // via this index) must not extend the pre-edit thought.
            if case .fileEdit = transcript.messages[i] { return nil }
            if case .visualAid = transcript.messages[i] { return nil }
            if case .artifact = transcript.messages[i] { return nil }
            if case .questionAnswer = transcript.messages[i] { return nil }
            if case .outcomeCard = transcript.messages[i] { return nil }
        }
        return nil
    }

    /// The FIRST id-less row of `kind` at or after `cursor`, for
    /// `applySuppressedReplaySideEffects`'s cursor tracking only — unlike
    /// `lastAgent()`/`lastThought()`, this is not a live-continuation
    /// decision (nothing here is being merged into), so it does not stop at
    /// a boundary. It scans FORWARD from the cursor rather than backward
    /// from the tail: replayed content arrives in the same chronological
    /// order it was hydrated in, so the row this specific touch matches is
    /// the NEAREST one at or after wherever reconciliation currently
    /// stands — never the array's overall newest, which can belong to a
    /// LATER touch and, if matched now, would advance the cursor past an
    /// earlier row still pending and a spawn recovered between them.
    private func firstIdLessMatch(of kind: TextMessageKind, atOrAfter cursor: Int) -> Int? {
        let start = min(cursor, transcript.messages.count)
        for i in start..<transcript.messages.count {
            switch (kind, transcript.messages[i]) {
            case (.agent, .agent(_, nil, _)): return i
            case (.thought, .thought(_, nil, _)): return i
            case (.user, .user(_, nil, _, _, _, _)): return i
            default: continue
            }
        }
        return nil
    }

    /// `firstIdLessMatch(of: .user, …)`, except that a restart continuation's
    /// echo resolves to its notice, which stands in for the user row. Agents
    /// may replay that echo in fragments: each one that continues it resolves
    /// to the notice the cursor just passed, so none claims a later user turn.
    private func replayedUserTurnMatch(_ block: ACPContentBlock, atOrAfter cursor: Int) -> Int? {
        let text: String? = if case .text(let text) = block { text } else { nil }
        let start = min(cursor, transcript.messages.count)
        if let text, start > 0, transcript.messages[start - 1].isInterruptedTurnContinuationNotice,
           Self.consume(text, from: &replayedContinuationEcho) {
            return start - 1
        }
        replayedContinuationEcho = nil
        for i in start..<transcript.messages.count {
            if case .user(_, nil, _, _, _, _) = transcript.messages[i] { return i }
            guard let text, transcript.messages[i].isInterruptedTurnContinuationNotice else { continue }
            var expected: Substring? = Substring(QueuedPrompt.interruptedTurnContinueText)
            if Self.consume(text, from: &expected) {
                replayedContinuationEcho = expected
                return i
            }
        }
        return nil
    }

    /// The FIRST `.plan` row at or after `cursor` — the same forward-scan
    /// shape as `firstIdLessMatch`, for the same reason: `transcript.
    /// currentPlanMessageIndex` resolves to the array's OVERALL newest
    /// (current-turn) plan, which during replay of an OLDER turn's plan can
    /// belong to a later touch entirely, or be nil outright when the newest
    /// turn has no plan yet — either way leaving the cursor unadvanced or
    /// jumped past a turn it hasn't actually reconciled.
    private func firstPlanMatch(atOrAfter cursor: Int) -> Int? {
        let start = min(cursor, transcript.messages.count)
        for i in start..<transcript.messages.count {
            if case .plan = transcript.messages[i] { return i }
        }
        return nil
    }

    /// A `plan_update` that has a checklist, Markdown or file to show.
    static func isPlanContentUpdate(_ update: ACPSessionUpdate) -> Bool {
        guard case .planUpdate(let plan) = update else { return false }
        if case .unknown = plan.content { return false }
        return true
    }

    /// The plan review counters of the ACP session `sessionId` names: a
    /// child's own, else the root's.
    public func planReviewCounters(forSession sessionId: String) -> ACPPlanReviewCounters {
        guard subagents[sessionId] != nil else { return planReviewCounters }
        return childPlanReviewCounters[sessionId] ?? ACPPlanReviewCounters()
    }

    /// Records the well-formed `_meta.planFile` of a plan review as it parks,
    /// before any answer can reach the agent, for `attachPlanFile`.
    public func noteReviewedPlanFile(_ toolCall: ACPPermissionToolCall) {
        guard let payload = ACPPlanFilePayload.from(metadata: toolCall.metadata), payload.isWellFormed else { return }
        reviewedPlanFiles[toolCall.toolCallId] = payload
    }

    /// With `planFile` negotiated, an approved plan (`plan-mode:<toolUseId>`)
    /// gets the file its plan review or, failing that, its ExitPlanMode tool
    /// call named, when that payload is well formed, carries the same plan id
    /// and has a path.
    private func attachPlanFile(to document: inout ACPPlanDocument) {
        guard planFile != nil, document.kind == .markdown,
              document.planId.hasPrefix(ACPPlanFilePayload.planIdPrefix) else { return }
        let toolCallId = String(document.planId.dropFirst(ACPPlanFilePayload.planIdPrefix.count))
        let row = transcript.messages.last { message in
            if case .toolCall(let row) = message { return row.toolCallId == toolCallId }
            return false
        }
        var rowPayload: ACPPlanFilePayload?
        if case .toolCall(let row) = row { rowPayload = ACPPlanFilePayload.from(metadata: row.metadata) }
        for payload in [reviewedPlanFiles[toolCallId], rowPayload].compactMap({ $0 }) {
            if payload.isWellFormed, payload.planId == document.planId,
               let path = payload.path, let sha256 = payload.sha256 {
                document.file = ACPPlanFileReference(path: path, sha256: sha256)
                return
            }
        }
    }

    /// The newest `.planDocument` row for `planId`, at any position. When
    /// replaying, Claude's shared id, reused by a row in each turn, resolves to
    /// the row of the turn being replayed (from the last user row the cursor
    /// passed up to the next one), else the first row at or after `cursor`, so
    /// every snapshot of an older turn lands on that turn's row, never a later one.
    private func planDocumentIndex(planId: String, replayingAt cursor: Int? = nil) -> Int? {
        let messages = transcript.messages
        func isMatch(_ message: ACPMessage) -> Bool {
            if case .planDocument(_, let document) = message { return document.planId == planId }
            return false
        }
        if let cursor, planId == ACPPlanDocumentPlacement.sharedClaudePlanId {
            if let turn = messages.replayedTurnRange(before: cursor),
               let index = messages[turn].firstIndex(where: isMatch) { return index }
            if let index = messages[min(max(cursor, 0), messages.count)...].firstIndex(where: isMatch) { return index }
        }
        return messages.lastIndex(where: isMatch)
    }

    /// A checklist overwrites the current turn's checklist in place (one
    /// after the latest user prompt); otherwise it is appended, so the
    /// previous turn's plan stays where it was and the new one is current.
    /// A `plan_update` checklist (`planId`) overwrites only the current
    /// turn's row of its own id, so two plans in one turn keep two rows.
    private func applyChecklist(_ entries: [ACPPlanEntry], planId: String? = nil) -> Set<Int> {
        let items = planItems(from: entries)
        if let planId {
            if let i = checklistRowIndex(planId: planId), i > (transcript.latestUserMessageIndex ?? -1),
               case .plan(let existingId, _) = transcript.messages[i] {
                transcript.replaceMessage(at: i, with: .plan(id: existingId, items))
                return [i]
            }
        } else if let i = transcript.currentPlanMessageIndex,
                  case .plan(let existingId, _) = transcript.messages[i] {
            transcript.replaceMessage(at: i, with: .plan(id: existingId, items))
            return [i]
        }
        let rowId = UUID()
        if let planId { checklistRowIds[planId] = rowId }
        transcript.appendMessage(.plan(id: rowId, items))
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
        return [transcript.messages.count - 1]
    }

    private func checklistRowIndex(planId: String) -> Int? {
        transcript.messages.checklistIndex(rowId: checklistRowIds[planId])
    }

    /// `plan_removed` empties the plan's checklist row, which takes it out of
    /// `currentPlan` and the plan pill; a later snapshot of the id refills it.
    private func clearChecklist(planId: String) -> Set<Int> {
        guard let i = checklistRowIndex(planId: planId),
              case .plan(let id, let items) = transcript.messages[i], !items.isEmpty else { return [] }
        transcript.replaceMessage(at: i, with: .plan(id: id, []))
        return [i]
    }

    /// A Markdown or file snapshot replaces the id's checklist: it is emptied
    /// and no longer belongs to the id, so a later checklist starts a new row.
    private func dropChecklist(planId: String) -> Set<Int> {
        let cleared = clearChecklist(planId: planId)
        checklistRowIds[planId] = nil
        return cleared
    }

    private func replacePlanDocument(at index: Int, with document: ACPPlanDocument) -> Set<Int> {
        guard case .planDocument(let id, let current) = transcript.messages[index] else { return [] }
        guard current != document else { return [] }
        transcript.replaceMessage(at: index, with: .planDocument(id: id, document))
        return [index]
    }

    /// `plan_removed` hides every row of the plan; none is deleted.
    private func hidePlanDocuments(planId: String) -> Set<Int> {
        var touched: Set<Int> = []
        for i in transcript.messages.indices {
            guard case .planDocument(let id, var document) = transcript.messages[i],
                  document.planId == planId, !document.hidden else { continue }
            document.hidden = true
            transcript.replaceMessage(at: i, with: .planDocument(id: id, document))
            touched.insert(i)
        }
        return touched
    }

    private enum TextMessageKind: Hashable {
        case user
        case agent
        case thought
    }

    /// Whether `block` is the agent echoing a block sent in place of a
    /// symbol mention this turn. Embedded code without its text comes back
    /// as a plain link, which carries only the URI.
    private func isEchoedSymbolExpansion(_ block: ACPContentBlock) -> Bool {
        expectedSymbolExpansionEchoes.contains { sent in
            switch (sent, block) {
            case (.resource(let sentURI, _, _), .resourceLink(let echoedURI, _)),
                 (.resource(let sentURI, _, _), .blobResource(let echoedURI, _, _)):
                return sentURI == echoedURI
            default:
                return sent == block
            }
        }
    }

    private func appendUserChunk(text addition: String, attachments newAttachments: [ACPMessage.Attachment], messageId: String?, flushedReplayIndices: inout Set<Int>) -> Int? {
        let located = messageId.flatMap { transcript.messageIndex(messageId: $0, kind: .user) }
        if let i = located,
           case .user(let id, let existingMessageId, let text, let attachments, let delegatedSource, let pastedSpans) = transcript.messages[i] {
            let mergedAttachments = Self.mergingAttachments(attachments, newAttachments)
            let mergedText = text + Self.streamingSeparator(between: text, and: addition) + addition
            if text == mergedText && attachments == mergedAttachments {
                return i
            }
            let isLiveUserChunk = existingMessageId.map {
                liveUserChunkMessageIds.contains($0)
            } == true
            let isReconciledEchoChunk = existingMessageId.map {
                !addition.isEmpty
                    && text.contains(addition)
                    && reconciledLocalUserPromptMessageIds.contains($0)
            } == true && newAttachments.isEmpty
            let isHydratedReplayChunk = existingMessageId.map {
                !addition.isEmpty
                    && text.contains(addition)
                    && !reconciledLocalUserPromptMessageIds.contains($0)
                    && !liveUserChunkMessageIds.contains($0)
            } == true && newAttachments.isEmpty
            if (!isLiveUserChunk && text == addition && attachments == mergedAttachments)
                || isHydratedReplayChunk
                || isReconciledEchoChunk {
                return i
            }
            transcript.replaceMessage(at: i, with: .user(
                id: id,
                messageId: existingMessageId,
                text: mergedText,
                attachments: mergedAttachments,
                delegatedSource: delegatedSource,
                // Spans index into `text`; an attachment-only update leaves
                // the text untouched, but any text change invalidates them.
                pastedSpans: mergedText == text ? pastedSpans : []))
            if let existingMessageId {
                liveUserChunkMessageIds.insert(existingMessageId)
            }
            transcript.noteStreamingChange(at: i)
            return i
        }

        if let i = lastEchoedLocalUserPromptIndex(matching: addition, attachments: newAttachments),
           case .user(let id, let existingMessageId, let text, let attachments, let delegatedSource, let pastedSpans) = transcript.messages[i] {
            if existingMessageId == nil {
                if let messageId {
                    transcript.replaceMessage(at: i, with: .user(
                        id: id,
                        messageId: messageId,
                        text: text,
                        attachments: Self.mergingAttachments(attachments, newAttachments),
                        delegatedSource: delegatedSource,
                        pastedSpans: pastedSpans))
                    reconciledLocalUserPromptMessageIds.insert(messageId)
                    transcript.noteStreamingChange(at: i)
                } else {
                    reconciledLegacyLocalUserPromptIds.insert(id)
                }
            }
            return i
        }

        if messageId == nil,
           let i = lastLegacyUserChunkIndex(),
           case .user(let id, let existingMessageId, let text, let attachments, let delegatedSource, _) = transcript.messages[i] {
            let mergedText = text + Self.streamingSeparator(between: text, and: addition) + addition
            let mergedAttachments = Self.mergingAttachments(attachments, newAttachments)
            if text == mergedText && attachments == mergedAttachments {
                return i
            }
            transcript.replaceMessage(at: i, with: .user(
                id: id,
                messageId: existingMessageId,
                text: mergedText,
                attachments: mergedAttachments,
                delegatedSource: delegatedSource))
            transcript.noteStreamingChange(at: i)
            return i
        }

        if messageId != nil,
           !allowsStreamingBoundaryCrossing,
           userMessageExists(containing: addition, attachments: newAttachments) {
            return nil
        }

        if addition.isEmpty {
            guard !newAttachments.isEmpty else { return nil }
            // A genuine new prompt closes the current text message; flush any
            // held replay candidate first so it keeps its place ahead of the
            // prompt. Deferred to here (past the replay guard above) so a
            // replayed user chunk never materialises a still-buffered chunk.
            flushedReplayIndices = flushPendingReplayCandidates()
            let id = UUID()
            transcript.appendMessage(.user(id: id, messageId: messageId, text: addition, attachments: newAttachments))
            if let messageId {
                liveUserChunkMessageIds.insert(messageId)
            } else {
                legacyUserChunkMessageIds.insert(id)
            }
            didAppendTranscriptMessage()
            transcript.completedOutputBoundaryMessageIds.removeAll()
            return transcript.messages.count - 1
        }

        // Genuine new prompt (past the replay guard): flush held replay
        // candidates first so they keep their place ahead of the prompt.
        flushedReplayIndices = flushPendingReplayCandidates()
        let id = UUID()
        transcript.appendMessage(.user(id: id, messageId: messageId, text: addition, attachments: newAttachments))
        if let messageId {
            liveUserChunkMessageIds.insert(messageId)
        } else {
            legacyUserChunkMessageIds.insert(id)
        }
        didAppendTranscriptMessage()
        transcript.completedOutputBoundaryMessageIds.removeAll()
        return transcript.messages.count - 1
    }

    private static func mergingAttachments(_ existing: [ACPMessage.Attachment],
                                           _ additions: [ACPMessage.Attachment]) -> [ACPMessage.Attachment] {
        additions.reduce(into: existing) { result, attachment in
            if !result.contains(attachment) {
                result.append(attachment)
            }
        }
    }

    private func lastLegacyUserChunkIndex() -> Int? {
        guard let index = transcript.messages.indices.last else { return nil }
        if case .user(let id, let messageId, _, _, _, _) = transcript.messages[index],
           messageId == nil,
           legacyUserChunkMessageIds.contains(id) {
            return index
        }
        return nil
    }

    private func lastEchoedLocalUserPromptIndex(matching text: String, attachments: [ACPMessage.Attachment]) -> Int? {
        guard !text.isEmpty || !attachments.isEmpty else { return nil }
        return transcript.messages.indices.reversed().first { index in
            if case .user(let id, let messageId, let existing, let existingAttachments, _, _) = transcript.messages[index] {
                guard messageId == nil,
                      !legacyUserChunkMessageIds.contains(id) else { return false }
                if !text.isEmpty {
                    return existing.hasPrefix(text)
                        || (reconciledLegacyLocalUserPromptIds.contains(id) && existing.contains(text))
                }
                return attachments.allSatisfy { existingAttachments.contains($0) }
            }
            return false
        }
    }

    /// Whether some existing message of `kind` contains `text` — i.e.
    /// `text` could be the running span of a late load-replay stream that
    /// reproduces part of an already-present message. Uses containment
    /// rather than prefix matching because a replay slip can begin
    /// mid-message: the suppression counter can fall between chunks of a
    /// replayed message, so the first chunk reaching `appendStreaming`
    /// may be a middle fragment (`"world"` of `"hello world"`). Drives the
    /// replay guard in `appendStreaming`. Scans the whole transcript — a
    /// full replay can re-deliver a message that sits before a later user
    /// prompt, and that must still be suppressed; only *adoption* of a
    /// continuation is restricted to the trailing turn.
    private func existingMessageContains(kind: TextMessageKind, _ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return transcript.messages.contains { message in
            switch (kind, message) {
            case (.agent, .agent(_, _, let buf)),
                 (.thought, .thought(_, _, let buf)):
                return buf.value.contains(text)
            default:
                return false
            }
        }
    }

    /// When a diverged replay `candidate` reproduces the *entire* trailing
    /// in-progress bubble of `kind` as a prefix and then continues past it,
    /// the stream is that already-present message replayed under a
    /// regenerated id and continued past the boundary window. Append only
    /// the text beyond the bubble (so the hydrated prefix is not duplicated)
    /// and rebind the bubble to the regenerated `messageId` so subsequent
    /// chunks target it via `messageIndex`. Returns the adopted message's
    /// index, or nil when the candidate does not begin with the whole bubble
    /// (genuine new output).
    ///
    /// Only a *whole-bubble* prefix is adopted, never a partial suffix. A
    /// regenerated id that reproduces just the tail of the bubble is
    /// indistinguishable from a genuinely separate message that happens to
    /// start with the bubble's last word (`"hello world"` followed by a new
    /// `"world again"` reads identically to a mid-message replay `"world"` +
    /// `"!"`), and ACP message ids normally delimit separate rows — so a
    /// partial match starts its own row rather than risk a corrupting merge.
    /// A mid-message replay slip that is then continued therefore surfaces as
    /// a (rare) duplicate bubble instead; that is the accepted trade-off for
    /// never mutating a genuinely separate message into an existing bubble.
    ///
    /// The adoption target is exactly `lastAgent()`/`lastThought()` — the
    /// same trailing bubble a legacy (id-less) chunk would extend — so the
    /// boundary rules (a user prompt, tool call, or file edit closes the
    /// run; an agent row closes a thought; plans are skipped) stay
    /// consistent with the rest of streaming instead of being re-derived.
    private func adoptReplayContinuation(
        kind: TextMessageKind,
        candidate: String,
        messageId: String,
        phase: ACPMessagePhase?,
        metadata: AnyCodable?
    ) -> Int? {
        let trailingIndex: Int?
        switch kind {
        case .agent: trailingIndex = lastAgent()
        case .thought: trailingIndex = lastThought()
        case .user: trailingIndex = nil
        }
        guard let i = trailingIndex else { return nil }
        let existing: String
        switch transcript.messages[i] {
        case .agent(_, _, let buf), .thought(_, _, let buf):
            existing = buf.value
        default:
            return nil
        }
        guard !existing.isEmpty, candidate.hasPrefix(existing) else { return nil }
        let suffix = String(candidate.dropFirst(existing.count))
        guard !suffix.isEmpty else { return nil }
        switch transcript.messages[i] {
        case .agent(let id, _, let buf):
            buf.adopt(phase: phase, metadata: metadata)
            buf.append(suffix)
            transcript.replaceMessage(at: i, with: .agent(id: id, messageId: messageId, buf))
        case .thought(let id, _, let buf):
            buf.adopt(phase: phase, metadata: metadata)
            buf.append(suffix)
            transcript.replaceMessage(at: i, with: .thought(id: id, messageId: messageId, buf))
        default:
            return nil
        }
        transcript.noteStreamingChange(at: i)
        return i
    }

    private func userMessageExists(containing text: String, attachments: [ACPMessage.Attachment]) -> Bool {
        guard !text.isEmpty || !attachments.isEmpty else { return false }
        return transcript.messages.contains { message in
            guard case .user(_, _, let existing, let existingAttachments, _, _) = message else { return false }
            if !text.isEmpty, existing.contains(text) {
                return true
            }
            return !attachments.isEmpty && attachments.allSatisfy { existingAttachments.contains($0) }
        }
    }

    /// Returns the index of the message that was appended or mutated.
    private func appendStreaming(text addition: String,
                                 messageId: String?,
                                 allowsStreamingBoundaryCrossing: Bool,
                                 replayKind: TextMessageKind,
                                 locateByMessageId: (String) -> Int?,
                                 locateLegacy: () -> Int?,
                                 replayCandidateMatches: (String) -> Bool,
                                 adoptContinuation: (String, ACPMessagePhase?, AnyCodable?) -> Int?,
                                 flushedReplayIndices: inout Set<Int>,
                                 phase: ACPMessagePhase?,
                                 metadata: AnyCodable?,
                                 makeNew: (String, ACPMessagePhase?, AnyCodable?) -> ACPMessage) -> Int? {
        // Any held candidates from a prior window are flushed (materialised)
        // by `apply` before this runs — once `allowsStreamingBoundaryCrossing`
        // is true, or on the closing non-text update — so they are never
        // stranded or leaked into a later window.
        let located = if let messageId {
            locateByMessageId(messageId)
        } else {
            locateLegacy()
        }
        if let i = located {
            let stableId = transcript.messages[i].stableId
            let crossesCompletedBoundary = transcript.completedOutputBoundaryMessageIds.contains(stableId)
            if messageId != nil,
               !allowsStreamingBoundaryCrossing,
               (crossesCompletedBoundary || hasUserAfterMessage(at: i)) {
                return i
            }
            if crossesCompletedBoundary {
                // Discard if boundary crossings are not allowed — this chunk
                // is a late replay frame arriving after load-replay suppression
                // ended. Return the existing message index without mutating.
                guard allowsStreamingBoundaryCrossing else { return i }
                transcript.completedOutputBoundaryMessageIds.remove(stableId)
            }
            if !crossesCompletedBoundary || messageId != nil {
                switch transcript.messages[i] {
                case .agent(_, _, let buf), .thought(_, _, let buf):
                    let startsNewPhasedRow = messageId == nil
                        && buf.phase != nil
                        && phase != nil
                        && buf.phase != phase
                    if !startsNewPhasedRow {
                        let phaseBefore = buf.phase
                        buf.adopt(phase: phase, metadata: metadata)
                        buf.append(Self.streamingSeparator(between: buf.value, and: addition) + addition)
                        transcript.noteStreamingChange(at: i)
                        // Chunks do not republish the transcript, but a phase
                        // decides how the row renders and groups.
                        if buf.phase != phaseBefore { transcript.willChange.send() }
                        return i
                    }
                default:
                    break
                }
            }
        }
        // Late load-replay guard for an unrecognised messageId. A replay
        // re-streams text that is already present, so we accumulate this
        // messageId's chunks and keep suppressing while the running text
        // stays contained in some existing message. Containment (not just
        // a prefix) is required because a replay slip can start mid-message
        // — the suppression counter may fall between chunks, so the first
        // chunk seen here can be a middle fragment ("world" of "hello
        // world"). Once the running text diverges it is genuine new output
        // — materialise it in full so no leading fragment is lost (a short
        // first fragment like "I" coinciding with an earlier message would
        // otherwise be dropped, corrupting the text). Single-chunk full
        // replays and chunked/mid-stream replays never create a message.
        // On divergence, if the candidate begins with an existing message
        // it is that message replayed under a regenerated id and continued
        // — adopt it (append only the divergent suffix) instead of
        // materialising a new row that duplicates the hydrated prefix.
        var newMessageText = addition
        var newMessagePhase = phase
        var newMessageMetadata = metadata
        if let messageId, !allowsStreamingBoundaryCrossing {
            let candidateKey = ReplayCandidateKey(kind: replayKind, messageId: messageId)
            let previous = pendingReplayCandidates[candidateKey]
            let previousDisplay = previous?.display ?? ""
            let previousRaw = previous?.raw ?? ""
            let display = previousDisplay + Self.streamingSeparator(between: previousDisplay, and: addition) + addition
            let raw = previousRaw + addition
            let candidatePhase = previous?.phase ?? phase
            let candidateMetadata = AnyCodable.mergingMetadata(previous?.metadata, metadata)
            // Match on both forms: the display form (as a live stream would
            // build it) and the raw concatenation, so a replay that splits
            // at a sentence boundary the original stream did not is still
            // recognised rather than duplicated by the injected separator.
            if replayCandidateMatches(display) || replayCandidateMatches(raw) {
                // Preserve the first-seen arrival order across accumulation.
                let arrivalOrder: Int
                if let previous {
                    arrivalOrder = previous.arrivalOrder
                } else {
                    arrivalOrder = replayCandidateArrivalCounter
                    replayCandidateArrivalCounter += 1
                }
                pendingReplayCandidates[candidateKey] = ReplayCandidate(
                    display: display,
                    raw: raw,
                    arrivalOrder: arrivalOrder,
                    phase: candidatePhase,
                    metadata: candidateMetadata)
                return nil
            }
            pendingReplayCandidates.removeValue(forKey: candidateKey)
            if let adopted = adoptContinuation(display, candidatePhase, candidateMetadata)
                ?? adoptContinuation(raw, candidatePhase, candidateMetadata) {
                return adopted
            }
            newMessageText = display
            newMessagePhase = candidatePhase
            newMessageMetadata = candidateMetadata
        }
        // A new agent row is live output that closes an in-progress thought
        // (`lastThought()` stops at `.agent`); flush pending thoughts ahead of
        // it now that the chunk is known not to be suppressed as replay. (The
        // located/adopt paths above continue a bubble that predates any held
        // thought, so their order is already correct.)
        if replayKind == .agent {
            flushedReplayIndices.formUnion(flushPendingReplayCandidates(kinds: [.thought]))
        }
        transcript.appendMessage(makeNew(newMessageText, newMessagePhase, newMessageMetadata))
        didAppendTranscriptMessage()
        return transcript.messages.count - 1
    }

    private func hasUserAfterMessage(at index: Int) -> Bool {
        guard transcript.messages.indices.contains(index), index < transcript.messages.index(before: transcript.messages.endIndex) else {
            return false
        }
        return transcript.messages[(index + 1)...].contains { message in
            if case .user = message {
                return true
            }
            return false
        }
    }

    /// Returns the separator (if any) to insert between two streaming
    /// chunks before appending `next` to `previous`. Adapters sometimes
    /// split their stream at a sentence boundary and drop the trailing
    /// whitespace, so a chunk ending in `.` is followed by one starting
    /// with an uppercase letter — `append` with no separator would glue
    /// them as `completed.Running`, mashing two sentences together. When
    /// we detect that boundary, inject a newline so the second sentence
    /// starts on its own line.
    ///
    /// To avoid corrupting identifiers / URLs / paths that happen to be
    /// split across chunks (`Foo.` + `Bar`, `example.com.` + `Path`), we
    /// require the word immediately before the punctuation to be all
    /// lowercase (a real English word ending a sentence, not a CamelCase
    /// token) and not look like the tail of a URL or path (no `/` or `://`
    /// in the run of non-whitespace preceding the punctuation).
    public static func streamingSeparator(between previous: String, and next: String) -> String {
        guard let last = previous.last, let first = next.first else { return "" }
        if last.isWhitespace || first.isWhitespace { return "" }
        guard last == "." || last == "!" || last == "?" else { return "" }
        // Next chunk must start with an uppercase letter followed by a
        // lowercase one (start of a new sentence, not an all-caps acronym
        // like `API`).
        guard let firstUpper = first.asciiValue,
              firstUpper >= 0x41 && firstUpper <= 0x5A,
              let secondScalar = next.unicodeScalars.dropFirst().first,
              secondScalar.value >= 0x61 && secondScalar.value <= 0x7A
        else { return "" }
        // Walk back from the punctuation over the preceding run of
        // non-whitespace. The word immediately before the punctuation must
        // be all lowercase ASCII letters — this excludes CamelCase tokens
        // like `Foo` in `Foo.Bar` and acronyms like `SHA` in `head SHA.Git`.
        // A `/` or `://` in that run signals a URL/path tail (e.g.
        // `example.com.` split before `Path`), which we also leave alone.
        let scalars = previous.unicodeScalars
        var i = scalars.index(before: scalars.endIndex) // the punctuation
        // No word before the punctuation (chunk is just "." or "!" etc.) —
        // nothing to validate, treat as no separator.
        guard i > scalars.startIndex else { return "" }
        scalars.formIndex(before: &i) // first char of the word run
        var hasSlash = false
        var hasColon = false
        var wordChars: [UInt32] = []
        var precededByWhitespace = false
        while i >= scalars.startIndex {
            let s = scalars[i]
            if s.value == 0x20 || (s.value >= 0x09 && s.value <= 0x0D) {
                precededByWhitespace = true
                break
            }
            wordChars.append(s.value)
            if s == "/" { hasSlash = true }
            if s == ":" { hasColon = true }
            if i == scalars.startIndex { break }
            scalars.formIndex(before: &i)
        }
        // A `/` or `:` in the preceding run signals a URL/path tail
        // (e.g. `example.com.` split before `Path`); leave it alone.
        if hasSlash || hasColon { return "" }
        // The word must be all lowercase ASCII letters. Require it to be
        // preceded by whitespace so a qualified identifier whose left
        // segment is lowercase (`package.Type`, `self.Value`) doesn't get
        // a newline injected — a sentence-ending word in prose is always
        // preceded by a space, a code identifier usually isn't.
        guard precededByWhitespace, !wordChars.isEmpty, wordChars.allSatisfy({ v in
            v >= 0x61 && v <= 0x7A
        }) else { return "" }
        return "\n"
    }
    /// Returns the index of the matching tool call, or nil if no match.
    private func updateToolCall(id: String, _ mutate: (inout ACPMessage.ToolCall) -> Void) -> Int? {
        guard let i = transcript.toolCallIndex(toolCallId: id),
              case .toolCall(var toolCall) = transcript.messages[i] else { return nil }
        mutate(&toolCall)
        transcript.replaceMessage(at: i, with: .toolCall(toolCall))
        return i
    }

    private func didAppendTranscriptMessage() {
        advanceRenderWindowIfFollowingTail()
    }

    private func clearRestoredContextRecoveryStatus() {
        guard contextRecoveryStatus == .restored else { return }
        contextRecoveryExpiryTask?.cancel()
        contextRecoveryExpiryTask = nil
        contextRecoveryStatus = nil
    }

    private func advanceRenderWindowIfFollowingTail() {
        guard followsTranscriptTail else { return }
        transcript.setVisibleHead(ACPTranscript.tailWindowHead(messages: transcript.messages))
    }
}
