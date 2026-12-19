import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasIntegrations
import AlasACP
import AlasSessions

@MainActor
public final class ACPSessionManager: ChangeTracking {
    nonisolated(unsafe) public let willChange = ChangeSignal<Void>()
    /// Announces what session summaries read and `willChange` does not:
    /// runners and writer leases.
    nonisolated(unsafe) public let summaryWillChange = ChangeSignal<Void>()
    public typealias ACPSetupEvaluator = @MainActor (_ spec: ACPLaunchSpec) async -> ACPSetupResult
    public typealias ACPRemoteAdapterResolver = @MainActor (
        _ host: String,
        _ descriptor: ACPManagedAdapterDescriptor,
        _ setupCheck: ACPSetupCheck
    ) async -> ACPRemoteAdapterResolution
    public typealias ACPConnectionFactory = @MainActor (
        _ spec: ACPLaunchSpec,
        _ host: String?,
        _ worktreePath: String
    ) throws -> ACPConnection
    /// `allowsPermissionBypass` is false for read-only side sessions, which
    /// must launch without the project's bypass-permissions flag.
    public typealias ACPLaunchSpecTransformer = @MainActor (_ spec: ACPLaunchSpec, _ allowsPermissionBypass: Bool) -> ACPLaunchSpec
    public typealias ACPBrokerServiceFactory = @MainActor () async throws -> ACPBrokerServicing
    public typealias MCPProjectContextProvider = @MainActor () -> MCPProjectContext?
    /// Checkout sessions provide their descriptors from the immutable checkout
    /// snapshot. The set records unavailable snapshot members so reconnecting
    /// never substitutes the current Repository Focus.
    public typealias FrozenMCPAttachmentProvider = @MainActor () -> (
        descriptors: [WorkspaceMCPServerDescriptor],
        unavailableDescriptorIDs: Set<String>
    )?
    public typealias BuiltInMCPProvider = @MainActor (
        _ context: BuiltInMCPAttachmentContext
    ) async -> BuiltInMCPAttachment
    /// Builds the gg-mcp server entry for a worktree path, or nil when gg
    /// integration is disabled/unavailable for that worktree. Mirrors
    /// `BuiltInMCPProvider` but is synchronous — gg gating needs no async work.
    public typealias GGMCPProvider = @MainActor (_ worktreePath: String) -> GGMCPInjection.Injection?
    /// Reports the gg stack state (or lack thereof) for the preamble. Mirrors
    /// `GGMCPProvider`'s gating so the preamble stays consistent with whether
    /// gg-mcp was actually attached.
    public typealias GGPreambleProvider = @MainActor (_ worktreePath: String) -> GGPreambleSignal
    public typealias IssuePreambleProvider = @MainActor (_ worktreeID: String) -> IssuePreambleContext?
    /// Extra process env for locally spawned adapters so any agent's shell
    /// can drive the `alas` CLI. Nil (or a nil return) skips injection.
    public typealias AlasCLIEnvProvider = @MainActor (
        _ worktreePath: String,
        _ sessionId: ACPSession.ID
    ) async -> [String: String]?
    /// For `.external` adapters (which ignore ACP MCP config), inspects the
    /// agent-side adapter and syncs its managed config file. Called once per
    /// attach, after the built-in MCP composition, so `attach` can populate
    /// `session.mcpExternalStatus` before the first-prompt preamble is built.
    public typealias ExternalMCPStatusProvider = @MainActor (_ worktreePath: String) async
        -> (
            adapterState: PiMCPAdapterInspector.State,
            configOutcome: PiMCPConfigWriter.Outcome?,
            userServerNames: [String],
            skippedServerStatuses: [MCPAttachmentServerStatus],
            requestedServerStatuses: [MCPAttachmentServerStatus]
        )

    nonisolated public let instanceId: String
    nonisolated public let pid: Int64
    nonisolated public let worktreeId: String
    nonisolated public let worktreePath: String
    nonisolated public let owner: SessionOwnerID
    nonisolated public let remoteHost: String?
    nonisolated public let usesRemoteHostRegistry: Bool
    nonisolated public let persistence: ACPSessionPersistence
    /// A replacement must not read persisted state or claim leases until the
    /// previous manager has flushed its writes and shut down its connections.
    private let previousManagerDisposal: Task<Void, Never>?
    public let changeNotifier: ACPChangeNotifier
    /// Reference-chip caches, one per worktree, shared by composer and transcript.
    public let upstreamReferences = ACPUpstreamReferenceStore.Registry()
    private let delegatedMessageNotifier: ACPChangeNotifier
    /// Called by each runner's write handler to check whether the target path
    /// has an open, dirty editor buffer. `nil` disables the check (no notices).
    public let onDirtyCheck: ((String) -> Bool)?
    /// Read the in-memory editor contents for the absolute `path` when an
    /// open dirty buffer exists. Returns nil for clean/un-opened files;
    /// the runner falls back to disk in that case. Lets agent reads see
    /// the user's unsaved edits rather than stale disk bytes.
    public let onLiveBufferRead: ((String) -> String?)?
    private let onSessionTitleUpdated: ((ACPSession.ID, String) -> Void)?
    private let onUserPromptRecorded: ((ACPSession.ID, String) -> Void)?
    private let localTitlesEnabled: @MainActor () -> Bool
    private let experimentalACP2Enabled: @MainActor () -> Bool
    private let autoResumeAfterUsageLimit: @MainActor () -> Bool
    private let continueInterruptedSessions: @MainActor () -> Bool
    private let qwenTitleFallback: ACPQwenTitleFallback?
    private let onInputAwaiting: ((ACPSession, ACPUserInputRequest) -> Void)?
    private let onPlanAwaiting: ((ACPSession, ACPCursorPlanRequest) -> Void)?
    private let onDelegatedMessageAvailable: ((ACPSession.ID) -> Void)?
    private let onQueueChanged: ((ACPSession.ID, Bool) -> Void)?
    private let onSuccessfulTurn: @MainActor (NextPromptCompletedTurn) -> Void
    private let onTurnCompleted: ((ACPTurnCompletion) -> Void)?
    /// Every turn that reached the agent, superseded ones included, for usage history.
    private let onTurnUsage: ((ACPTurnCompletion) -> Void)?
    private let onChildBlocked: ((ACPChildBlocker) -> Void)?
    /// Read when each runner is made; a host installs it after creating the manager.
    public var onCheckpointCapture: (@MainActor (_ prompt: String, _ hasAttachments: Bool) async -> CheckpointID?)?
    private let pluginContext: (@MainActor (_ sessionID: String) async -> [String])?
    private let sessionReferenceContext: (@MainActor (_ referencedSessionId: String) async -> String?)?
    private let mcpProjectContextProvider: MCPProjectContextProvider?
    private let frozenMCPAttachmentProvider: FrozenMCPAttachmentProvider?
    private let launchSpecTransformer: ACPLaunchSpecTransformer
    /// Sessions whose missing adapter is being installed, from the install's
    /// start until it attaches them again. Each also reads `.checking`.
    private var adapterInstallsInProgress: Set<ACPSession.ID> = []

    /// Builds the app-provided "alas" MCP server entry for an attach: the
    /// full local server, the visual-only relay for an SSH session, or why
    /// there is none. Fetched per attach so the settings toggle applies to
    /// the next (re)connect.
    private let builtInMCPProvider: BuiltInMCPProvider?
    /// The prepared built-in server of each session's current connection,
    /// keyed by the connection owner (attach attempt) that requested it.
    private var builtInMCPAttachments: [ACPSession.ID: (ownerID: UUID, attachment: PreparedBuiltInMCPAttachment)] = [:]
    /// Answers `mcp/message` for the built-in servers this manager's sessions
    /// are served over ACP. Each session's server id keeps one registration,
    /// replaced by every attach that serves it.
    public let mcpMessageRouter = ACPMCPMessageRouter()
    private var acpMCPRegistrations: [ACPSession.ID: (serverId: String, token: UUID)] = [:]
    /// The built-in MCP server's last hello for a local session id, or nil
    /// without one. Read after the post-attach grace to decide between
    /// `.registered` and `.notRegistered`, and at attach to tell whether a
    /// recorded hello came from the server this attach keeps.
    private let builtInMCPHello: (@MainActor (String) -> MCPRegistrationRegistry.Record?)?
    /// Clears any recorded hello for a local session id so each attach epoch
    /// re-proves registration.
    private let clearMCPRegistration: (@MainActor (String) -> Void)?
    /// Invoked when a session is permanently removed (`deleteSession`) so the
    /// owner can release per-session resources — e.g. terminating a supervised
    /// `alas mcp --http` process. Not called on `closeSession` (a transient
    /// in-memory unload where a later reattach is expected).
    private let onSessionEnded: (@MainActor (ACPSession.ID) -> Void)?
    /// Which built-in server each broker generation's agent was given, kept
    /// across app launches so an attach that adopts a surviving agent can
    /// tell whether it still reaches the server this attach configures.
    private let builtInMCPSessionState: BuiltInMCPSessionState
    /// Sessions whose adopted agent was restarted because it ran an outdated
    /// built-in server. A restart that adopts the same agent again (its broker
    /// would not close) must not loop; the next live startup clears the entry.
    private var builtInMCPOutdatedAgentRestarts: Set<ACPSession.ID> = []
    /// Where an agent's MCP policy blocks the built-in server, by agent id and
    /// `BuiltInAlasMCP.policyIdentity`: the block's source. The agent's next
    /// sessions start with the CLI preamble instead of waiting for the probe;
    /// a probe that no longer reports the block clears the entry.
    private var builtInMCPPolicyBlocks: [String: String] = [:]
    /// An unsent MCP-mode preamble and its CLI-mode twin, kept until the
    /// policy probe answers, so a block found after the preamble was built can
    /// still point the agent at the `alas` CLI.
    private var blockedBuiltInPreambles: [ACPSession.ID: (mcp: String, cli: String)] = [:]
    /// Invoked once a session has loaded, and again when the agent updates
    /// its models or config options, with the normalized chip state. Feeds
    /// `ACPAgentModelCatalog` so a session configured before it exists can
    /// pick a model or thinking level.
    /// `host` is the SSH host the session runs on, nil for this Mac.
    private let onChipsObserved: (@MainActor (_ agentId: String, _ host: String?, _ chips: ACPChipState) -> Void)?
    /// Builds the gg-mcp server entry for a worktree path, or nil when gg
    /// integration is disabled/unavailable. Fetched per attach, mirroring
    /// `builtInMCPProvider`.
    private let ggMCPProvider: GGMCPProvider?
    /// Reports gg stack state for the first-prompt preamble. Fetched per
    /// attach, mirroring `builtInMCPProvider`.
    private let ggPreambleProvider: GGPreambleProvider?
    private let issuePreambleProvider: IssuePreambleProvider?
    /// Builds extra env for locally spawned adapter processes so the agent's
    /// shell can drive the `alas` CLI. Set post-init (unlike
    /// `builtInMCPProvider`) so AppState can wire it without threading it
    /// through every manager construction call site. Local sessions only;
    /// remote hosts skip it in `attach`.
    public var alasCLIEnvProvider: AlasCLIEnvProvider?
    /// Keeps a Machine worktree's artifacts folder out of `git status` there,
    /// as `alasCLIEnvProvider` does locally. Called on each attach of a remote
    /// session of a worktree owner, never for a Workspace Checkout. Best effort.
    public var remoteArtifactsExclusion: (@Sendable (_ host: String, _ worktreePath: String) async -> Void)?
    /// False for Workspace Checkout managers: their sessions get no computer tools,
    /// so the first-prompt preamble must not mention them.
    public var computerUseAvailable = true
    /// Whether a session starting now gets the `device_*` tools; read at each
    /// preamble, so a change applies to sessions started after it.
    public var deviceToolsAvailable: @MainActor () -> Bool = { true }
    /// Whether user turns ask their agent for its predicted follow-up prompt:
    /// next-prompt suggestions are on with the agent as their source. Read at
    /// each send, so a change applies from the next turn.
    public var requestsPredictedPrompts = false
    /// Builds the `.external` adapter status (adapter inspection + managed
    /// config sync) for a worktree path. Set post-init, mirroring
    /// `alasCLIEnvProvider`, so AppState can wire it without threading it
    /// through every manager construction call site.
    public var externalMCPStatusProvider: ExternalMCPStatusProvider?
    /// Whether new sessions of an agent start with native subagents
    /// disabled (Settings → Agents, already clamped to agents with a
    /// verified control). Read once, when Alas creates the session row;
    /// the captured value then governs every attach of that session. Set
    /// post-init, mirroring `alasCLIEnvProvider`.
    public var nativeSubagentsPreferenceProvider: (@MainActor (_ agentId: String) -> Bool)?
    /// The session instructions new sessions of an agent start with
    /// (Settings → Agents), or nil. Read once, when Alas creates the session
    /// row; the captured value then rides on every attach of that session.
    public var sessionInstructionsProvider: (@MainActor (_ agentId: String) -> String?)?
    /// The Claude session hooks (normalized JSON) new sessions of an agent
    /// start with, or nil. Captured like `sessionInstructionsProvider`.
    public var sessionHooksProvider: (@MainActor (_ agentId: String) -> String?)?
    /// An agent's Model Curation, whose default or first pin a new session
    /// starts on when nothing asked for a model.
    public var modelCurationProvider: (@MainActor (_ agentId: String) -> AgentModelCuration?)?
    /// Sessions `createSession` made that have not attached yet: their first
    /// attach applies the curated model. Forks and `/btw` sessions keep theirs.
    private var startsOnCuratedModel: Set<ACPSession.ID> = []
    /// Asks the agent's own CLI whether a managed policy disables the
    /// built-in server entry this attach sends, and returns the policy's
    /// source. Nil when the agent allows it or cannot be asked.
    public var builtInMCPPolicyProbe: (@Sendable (_ launchSpec: ACPLaunchSpec, _ server: ACPMCPServer, _ cwd: String) async -> String?)?
    /// Whether a session was delegated by a parent Alas session. Read on
    /// every attach, independent of whether Alas tools are exposed, so a
    /// delegated Claude child never gets the tools that message other Claude
    /// Code sessions. Set post-init, mirroring `alasCLIEnvProvider`.
    public var delegatedChildProvider: (@MainActor (_ sessionId: String) async -> Bool)?
    /// Whether a session's auto-run may approve right now, beyond its own
    /// toggle (see `ACPPermissionPolicy.autoRunAllowed`). Nil allows it.
    public var autoRunAllowedProvider: (@MainActor (_ sessionId: String) async -> Bool)?
    @Tracked public private(set) var sessions: [ACPSession.ID: ACPSession] = [:] {
        willSet {
            for (id, session) in sessions where newValue[id] !== session {
                session.nextPromptActivity.send()
                session.nextPromptTeardown.send()
            }
        }
    }
    @Tracked public private(set) var recent: [ACPSessionRow] = []
    /// The open `/btw` side question of each parent session that has one.
    @Tracked public private(set) var sideQuestions: [ACPSession.ID: ACPSideQuestion] = [:] {
        willSet { projectRebindingActivity.send() }
    }
    @Tracked public private(set) var persistenceError: String?
    @Tracked private var persistedRows: [ACPSession.ID: ACPSessionRow] = [:]
    @Tracked private var missingPersistedSessionIds: Set<ACPSession.ID> = []
    private var rowLoadTasks: [ACPSession.ID: Task<Void, Never>] = [:]
    private var persistenceTail: Task<Void, Never>?
    /// Sessions created here whose first save has not landed yet.
    private var unsavedCreations: Set<ACPSession.ID> = []
    private var persistenceGeneration = 0
    private var draftFlushHandoffSequence: UInt64 = 0
    /// Whether new agent work may start for this manager's owner. Its
    /// creator installs one that refuses while the worktree is being created
    /// or deleted.
    public var admitsNewWork: () -> Bool = { true }
    public private(set) var runners: [ACPSession.ID: ACPSessionRunner] = [:] {
        willSet { summaryWillChange.send() }
    }
    private var elicitationCoordinators: [ACPSession.ID: ACPElicitationCoordinator] = [:]
    private var autoReconnectTasks: [ACPSession.ID: Task<Void, Never>] = [:] {
        willSet { sessions.values.forEach { $0.nextPromptActivity.send() } }
    }
    private var autoReconnectTaskGenerations: [ACPSession.ID: UUID] = [:]
    private var restartingConnections: Set<ACPSession.ID> = []
    private var restartValidationIDs: [ACPSession.ID: UUID] = [:]
    private var mergingForks: Set<ACPSession.ID> = []
    private var scheduledReconnectTasks: [ACPSession.ID: (deadline: Date, task: Task<Void, Never>)] = [:]
    private var managerQueuePersistenceCounts: [ACPSession.ID: Int] = [:]
    public let projectRebindingActivity = ChangeSignal<Void>()
    private var disposalTasks: [ACPSession.ID: Task<Void, Error>] = [:] {
        willSet { projectRebindingActivity.send() }
    }
    private var activeSideQuestionWorkCount = 0 {
        willSet { projectRebindingActivity.send() }
    }
    private var activeDiscoveryHandles: Set<UUID> = [] {
        willSet { projectRebindingActivity.send() }
    }
    private var activeDiscoveryImportCount = 0 {
        willSet { projectRebindingActivity.send() }
    }
    private var activeSessionDeletionCount = 0 {
        willSet { projectRebindingActivity.send() }
    }
    /// Per-session attach counter. The built-in MCP registration grace timer
    /// captures the epoch at attach and only writes the row if it still matches,
    /// so a timer from a superseded attach can never clobber the current state.
    private var mcpRegistrationAttachEpoch: [ACPSession.ID: Int] = [:]
    #if DEBUG
    /// Number of attached runners. Public-but-namespaced read accessor for
    /// `MemoryDiagnostics`; we don't expose the runner instances themselves.
    public var runnerCountForDiagnostics: Int { runners.count }
    #endif

    /// Live session object if cached (does not trigger hydration).
    public func liveSession(for id: ACPSession.ID) -> ACPSession? { sessions[id] }

    /// Every request this session is currently blocked on, by stable key.
    ///
    /// Assembled here rather than read off the transcript because
    /// `transcript.pendingPermission` is published with a hardcoded
    /// `.number(0)` id — it proves a permission is pending but not which one.
    /// The runner's policy holds the real id.
    public func blockedRequestKeys(for sessionId: ACPSession.ID) -> Set<String> {
        guard let session = sessions[sessionId] else { return [] }
        var keys = Set(session.transcript.blockingUserInputs.map { ACPChildBlocker.requestKey($0.id) })
        if let plan = session.transcript.pendingPlan {
            keys.insert(ACPChildBlocker.requestKey(plan.id))
        }
        if let permissionKey = runners[sessionId]?.blockedPermissionRequestKey {
            keys.insert(permissionKey)
        }
        return keys
    }

    public func retainedCleanupHasActivePromptWork(for id: ACPSession.ID) -> Bool {
        runners[id]?.hasRetainedCleanupPromptWork == true || v2PreviewOwners[id].map {
            $0.owner.awaitingSubmission || $0.owner.foreground == .running || $0.owner.foreground == .requiresAction
                || $0.owner.permissions.contains { $0.phase == .awaitingDecision || $0.phase == .sending }
        } == true
    }

    public func retainedCleanupHasSteerWork(for id: ACPSession.ID) -> Bool {
        runners[id]?.hasRetainedCleanupSteerWork == true
    }

    public func retainedCleanupHasForkBarrierWork(for id: ACPSession.ID) -> Bool {
        runners[id]?.hasRetainedCleanupForkBarrierWork == true
    }

    private func beginManagerQueuePersistence(sessionId: ACPSession.ID) {
        managerQueuePersistenceCounts[sessionId, default: 0] += 1
    }

    private func endManagerQueuePersistence(sessionId: ACPSession.ID) {
        let remaining = (managerQueuePersistenceCounts[sessionId] ?? 1) - 1
        if remaining > 0 {
            managerQueuePersistenceCounts[sessionId] = remaining
        } else {
            managerQueuePersistenceCounts.removeValue(forKey: sessionId)
        }
    }

    private func hasManagerQueuePersistence(sessionId: ACPSession.ID) -> Bool {
        (managerQueuePersistenceCounts[sessionId] ?? 0) > 0
    }

    public func retainedCleanupHasAutoReconnectWork(for id: ACPSession.ID) -> Bool {
        autoReconnectTasks[id] != nil
    }

    private func cancelAutoReconnect(sessionId: ACPSession.ID) {
        autoReconnectTaskGenerations.removeValue(forKey: sessionId)
        autoReconnectTasks.removeValue(forKey: sessionId)?.cancel()
    }

    /// Permission policy for a session that currently has an attached runner.
    /// Returns nil if no runner is attached (session not actively connected).
    public func permissionPolicy(for id: ACPSession.ID) -> ACPPermissionPolicy? { runners[id]?.policy }

    /// Answers a pending question for a session that currently has an
    /// attached runner. False when none does: the answer reached nobody.
    @discardableResult
    public func answerQuestion(
        for id: ACPSession.ID,
        requestId: JSONRPCID,
        _ response: ACPQuestionResponse
    ) -> Bool {
        guard let coordinator = elicitationCoordinators[id] else { return false }
        coordinator.respondToCursor(id: requestId, response: response)
        return true
    }

    @discardableResult
    public func respondToPlan(
        for id: ACPSession.ID,
        requestId: JSONRPCID,
        _ response: ACPCursorPlanResponse
    ) -> Bool {
        guard let coordinator = elicitationCoordinators[id] else { return false }
        coordinator.respondToPlan(id: requestId, response: response)
        return true
    }

    @discardableResult
    public func respondToUserInput(
        for id: ACPSession.ID,
        token: UUID,
        action: ACPUserInputAction
    ) -> Bool {
        guard let coordinator = elicitationCoordinators[id] else { return false }
        coordinator.respond(to: token, action: action)
        return true
    }

    @discardableResult
    public func openElicitationURL(for id: ACPSession.ID, token: UUID) async -> Bool {
        await elicitationCoordinators[id]?.openURL(for: token) == true
    }

    public func dismissElicitationURLWait(for id: ACPSession.ID, elicitationId: String) {
        elicitationCoordinators[id]?.dismissURLWait(elicitationId: elicitationId)
    }

    /// Lightweight summaries for the remote sessions list.
    public var sessionRows: [ACPSessionRow] { recent }

    /// Whether this instance is the legitimate current writer for the session —
    /// gates every remote drive action (`canDrive`, `sendPrompt`, `stop`).
    ///
    /// Combines the local claim with the latest lease observation. The writer
    /// watch refreshes that observation after takeover; SQLite mutations also
    /// carry a token fence so stale cached authority cannot commit.
    public func isWriter(for id: ACPSession.ID) -> Bool {
        _ownedLeases.contains(id) && !anotherLiveInstanceOwnsLease(sessionId: id)
            && (effectiveRemoteHost() == nil || remoteCoordinator?.hasAuthority(sessionId: id) == true)
    }

    /// Confirms ownership off-main immediately before an RPC or local process
    /// side effect. Cached observations remain suitable for rendering, but are
    /// not authority for actions that cannot be transactionally fenced.
    /// Whether this instance still drives the session, read from the store
    /// rather than its last view, for actions that resume the agent.
    public func confirmsWriterLease(for sessionId: ACPSession.ID) async -> Bool {
        await confirmedWriterLease(for: sessionId)
    }

    private func confirmedWriterLease(for sessionId: ACPSession.ID) async -> Bool {
        guard !isDisposed, _ownedLeases.contains(sessionId),
              let token = ownedLeaseTokens[sessionId]
        else { return false }
        let session = sessions[sessionId]
        session?.nextPromptWorkCount += 1
        defer { session?.nextPromptWorkCount -= 1 }
        do {
#if DEBUG
            await beforeLeaseReadForTesting?()
#endif
            let lease = try await persistence.loadLease(sessionId: sessionId)
            observedLeases[sessionId] = lease
            guard lease?.ownerInstance == instanceId, lease?.token == token else {
                await standDown(sessionId: sessionId, leaseToken: token)
                return false
            }
            if let coordinator = try coordination() {
                do {
                    guard try await coordinator.heartbeat(sessionId: sessionId, status: remoteWriterStatus(sessionId: sessionId)) else {
                        await standDown(sessionId: sessionId, leaseToken: token)
                        return false
                    }
                } catch {
                    persistenceError = error.localizedDescription
                    if error.isRemoteSessionLeaseLoss { await standDown(sessionId: sessionId, leaseToken: token) }
                    return false
                }
            }
            return true
        } catch {
            persistenceError = error.localizedDescription
            await standDown(sessionId: sessionId, leaseToken: token)
            return false
        }
    }

    /// Submit a prompt using the same path the local composer uses (`.auto`
    /// intent resolves to send-now or enqueue based on agent state).
    ///
    /// `onResult` fires exactly once with the final outcome so the gateway can
    /// tell the client to restore the text on failure (the local composer uses
    /// the same callback to reinstate its draft):
    /// - `false` immediately when we no longer hold the lease or `submit`
    ///   refuses synchronously (no live session / needs auth);
    /// - otherwise the eventual `submit` completion — `true` once the prompt is
    ///   sent or safely queued, `false` if the `session/prompt` RPC later fails
    ///   (auth/network/agent error) on the already-`.ready` path.
    ///
    /// Re-checks `isWriter` at the point of action: a cross-process takeover can
    /// land between the gateway's `isWriter` gate and here, and `submit`'s
    /// `.idle`/`.disconnected` path would otherwise enqueue + persist the prompt
    /// as a mirror — injecting it into a session another instance now drives.
    ///
    /// `isStillWanted` is asked once the lease is confirmed and before anything is
    /// submitted; when it says no, `onResult(false)` fires and nothing is sent.
    ///
    /// `onAccepted` fires when `submit` takes the prompt (sent, queued, or
    /// waiting on a model switch); `onResult` still reports how it ended.
    public func sendPrompt(
        for id: ACPSession.ID, text: String, attachments: [ACPMessage.Attachment], draft: ACPComposerDraft? = nil,
        scheduledAt: Date? = nil, delegatedSource: ACPDelegatedPromptSource? = nil, normalUserTurn: Bool = true,
        isStillWanted: (@MainActor () -> Bool)? = nil, onAccepted: (@MainActor () -> Void)? = nil,
        onResult: @escaping @MainActor (Bool) -> Void
    ) async {
        guard legacyRuntimeAllowed(id) else { onResult(false)
        return }
        let suggestionSession = sessions[id]
        suggestionSession?.nextPromptWorkCount += 1
        defer { suggestionSession?.nextPromptWorkCount -= 1 }
#if DEBUG
        await beforeLeaseConfirmationForTesting?()
#endif
        guard await confirmedWriterLease(for: id), isStillWanted?() ?? true else {
            onResult(false)
            return
        }
        let accepted = submit(sessionId: id, text: text, attachments: attachments,
                              intent: scheduledAt.map { .schedule($0) } ?? .auto,
                              draft: draft, waitForModelModeSelections: true,
                              delegatedSource: delegatedSource, normalUserTurn: normalUserTurn,
                              onCompleted: { ok in onResult(ok) })
        if accepted {
            onAccepted?()
        } else {
            onResult(false)   // submit refused synchronously; onCompleted won't fire
        }
    }

    /// Interrupt the in-flight turn (same as the composer Stop / Esc). Guarded
    /// on the live lease for the same cross-process-takeover reason as `sendPrompt`.
    /// Returns false when nothing was cancelled because this instance does
    /// not drive the session.
    @discardableResult
    public func interrupt(for id: ACPSession.ID) async -> Bool {
        guard legacyRuntimeAllowed(id) else { return false }
        guard await confirmedWriterLease(for: id), let runner = runners[id] else { return false }
        return await runner.userCancel()
    }

    /// Whether the user message `messageID` can be edited in place: its
    /// agent announced a cursor before it that a rewind accepts, and this
    /// instance drives the session.
    public func canRewind(sessionID id: ACPSession.ID, beforeUserMessage messageID: UUID) -> Bool {
        guard legacyRuntimeAllowed(id), runners[id] != nil, _ownedLeases.contains(id) else { return false }
        return sessions[id]?.cursor(beforeUserMessage: messageID)?.canRewind == true
    }

    /// Cuts the session back to before the user message `messageID`, stopping
    /// a running turn first. On `.rewound` the message and every row after
    /// it are gone and the caller sends the edited prompt. Files are not
    /// reverted.
    public func rewind(sessionID id: ACPSession.ID, beforeUserMessage messageID: UUID) async -> ACPSessionRewindResult {
        guard legacyRuntimeAllowed(id) else { return .unavailable }
        guard await confirmedWriterLease(for: id), let runner = runners[id] else { return .unavailable }
        return await runner.rewind(beforeUserMessage: messageID)
    }

    // MARK: - Failure incident actions

    /// Nil only for an unknown session. A session with no runner still gets a
    /// context, since Sign in and New session are wanted exactly then.
    public func failureActionContext(sessionId: ACPSession.ID, incidentId: String) -> ACPFailureActionContext? {
        guard let session = sessions[sessionId] else { return nil }
        let mirror = isMirror(sessionId: sessionId)
        guard let runner = runners[sessionId] else {
            return ACPFailureActionContext(
                isRetryTarget: false, agentReady: false, promptActive: session.agentState == .spawning, holdsWriteLease: false,
                isMirror: mirror, hasUncertainDelivery: false, isPeer: false)
        }
        var context = runner.failureActionContext(incidentId: incidentId)
        context.isMirror = mirror
        context.agentReady = context.agentReady && admitsFailureRetry(sessionId: sessionId)
        return context
    }

    /// An explicit click only; the runner re-checks its half of the policy.
    @discardableResult
    public func retryFailedPrompt(sessionId: ACPSession.ID, incidentId: String) -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard !isMirror(sessionId: sessionId), admitsFailureRetry(sessionId: sessionId),
              let runner = runners[sessionId]
        else { return false }
        return runner.retryFailedPrompt(incidentId: incidentId)
    }

    /// With no runner there is nothing to stand down, so the banner just appears.
    public func requestSignIn(sessionId: ACPSession.ID, reason: String) {
        guard let session = sessions[sessionId], !isMirror(sessionId: sessionId) else { return }
        if let runner = runners[sessionId] {
            runner.requestSignIn(reason: reason)
        } else if session.agentState != .spawning {
            session.setupState = .needsAuth(methods: session.authMethods, reason: reason)
            session.agentState = .failed(reason)
        }
    }

    /// What `submit` refuses or waits on before a prompt, for a retry that skips it.
    private func admitsFailureRetry(sessionId: ACPSession.ID) -> Bool {
        !isDisposed && !mergingForks.contains(sessionId) && admitsNewWork()
            && modelModeSelectionTails[sessionId] == nil
    }

    public func persistGoalDraft(_ objective: String, for session: ACPSession) {
        guard !isDisposed, sessions[session.id] === session, session.goalDraft != objective else { return }
        session.goalDraft = objective
        editedGoalDrafts[session.id] = objective
        let id = session.id
        enqueuePersistence { persistence in
            try await persistence.setGoalDraft(sessionId: id, objective: objective)
        }
    }

    public func controlGoal(
        for id: ACPSession.ID,
        action: ACPGoalAction,
        objective: String? = nil
    ) async throws {
        guard !isDisposed, let session = sessions[id],
              let capability = session.goalCapability,
              let runner = runners[id]
        else { throw ACPGoalControlError.unavailable }
        session.nextPromptWorkCount += 1
        defer { session.nextPromptWorkCount -= 1 }
        guard await confirmedWriterLease(for: id),
              sessions[id] === session,
              runners[id] === runner
        else { throw ACPGoalControlError.unavailable }

        try await runner.controlGoal(capability: capability, action: action, objective: objective)
        if action == .set, let objective {
            if editedGoalDrafts[id] == nil || editedGoalDrafts[id] == objective {
                editedGoalDrafts[id] = ""
                if session.goalDraft == objective { session.goalDraft = "" }
                if let live = sessions[id], live !== session,
                   live.goalDraft.isEmpty || live.goalDraft == objective {
                    live.goalDraft = ""
                }
            }
            // A successful response may arrive after disposal or eviction. Clear
            // the submitted text durably, while preserving any newer saved draft.
            enqueuePersistence { persistence in
                try await persistence.clearGoalDraft(sessionId: id, matching: objective)
            }
        }
    }

    /// Cancel one native subagent without touching the parent turn. Only
    /// offered when the spawn advertised `capabilities.cancel`; the agent
    /// reports the outcome back as a `subagent_state_update`.
    public func cancelSubagent(for id: ACPSession.ID, subagentSessionId: String) async {
        guard await confirmedWriterLease(for: id), let runner = runners[id] else { return }
        await runner.cancelSubagent(subagentSessionId: subagentSessionId)
    }

    /// Remote-web emergency brake: cancel this instance's in-flight turn
    /// WITHOUT confirming the writer lease. `session/cancel` is idempotent
    /// and only reaches this instance's own adapter — if another instance
    /// took the lease and drives the session, our runner has no active
    /// prompt and the cancel is a harmless no-op there.
    public func interruptBypassingLease(for id: ACPSession.ID) async {
        guard let runner = runners[id] else { return }
        await runner.userCancel(confirmingLease: false)
    }

    // MARK: - Remote queue control

    /// Promote a queued item to the head (or steer to it when a turn is
    /// running, preserving every other pending item) — the remote-web twin
    /// of the "Up next" row's "Send now".
    public func queueForceSend(for id: ACPSession.ID, itemId: UUID) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard let session = sessions[id] else { return }
        guard !hasManagerQueuePersistence(sessionId: id) else {
            deferQueueForceSend(session: session, itemId: itemId)
            return
        }
        if case .spawning = session.agentState {
            deferQueueForceSend(session: session, itemId: itemId)
            return
        }
        if session.agentState != .ready {
            await reattach(to: id)
        }
        if case .spawning = session.agentState {
            deferQueueForceSend(session: session, itemId: itemId)
            return
        }
        guard await confirmedWriterLease(for: id) else { return }
        guard let runner = runners[id] else { return }
        runner.forceSendQueuedItem(id: itemId)
        onQueueChanged?(id, true)
    }

    private func deferQueueForceSend(session: ACPSession, itemId: UUID) {
        _ = session.retryQueueItem(id: itemId)
        pendingQueueForceSends[session.id, default: []].append(itemId)
        guard session.pendingQueuePersistenceCount == 0 else {
            onQueueChanged?(session.id, true)
            return
        }
        var promoted = false
        for pendingId in pendingQueueForceSends[session.id, default: []].reversed() {
            promoted = session.forceQueueItem(id: pendingId) || promoted
        }
        if promoted {
            persistQueue(for: session)
        }
        onQueueChanged?(session.id, true)
    }

    public func queueRemove(for id: ACPSession.ID, itemId: UUID) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return }
        guard session.removeFromQueue(id: itemId) else { return }
        resolveQueuedPromptDispatchWaiter(sessionId: id, itemId: itemId)
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    /// Send the usage-limit continue prompt now instead of at the reset.
    public func usageLimitResumeNow(for id: ACPSession.ID) async {
        guard await confirmedWriterLease(for: id), let session = sessions[id],
              let limit = session.usageLimit else { return }
        session.upsertUsageLimitResume(limit: limit, scheduledAt: Date())
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    /// Drop the scheduled resume; the session stays Limited until a turn succeeds.
    public func usageLimitCancelAutoResume(for id: ACPSession.ID) async {
        guard await confirmedWriterLease(for: id), let session = sessions[id],
              session.removeUsageLimitResume() else { return }
        persistQueue(for: session)
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    /// Clear a failed item's error so the flusher re-attempts it.
    public func queueRetry(for id: ACPSession.ID, itemId: UUID) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return }
        guard let idx = session.queue.firstIndex(where: { $0.id == itemId }) else { return }
        guard session.queue[idx].status == .pending else { return }
        guard session.retryQueueItem(id: itemId) else { return }
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    /// Pull a queued item out for editing and hand its text back. `nil` when
    /// the item is gone or `.sending` — `takeForEditing` refuses in-flight
    /// items so an edit can never duplicate a prompt already on the wire —
    /// or when its draft carries a mention or an image.
    ///
    /// The web composer is plain text: it has no authenticated way to
    /// re-stage a mention's URI or an image's bytes, so editing such an item
    /// there would silently drop that content once the user resubmits. The
    /// web client already hides Edit when `imageCount > 0 || resourceCount >
    /// 0` for exactly this reason; this mirrors that rule server-side so a
    /// client that doesn't know it (or a hand-rolled one) can't cause the
    /// same loss. The draft is inspected BEFORE calling `takeForEditing`,
    /// which removes-and-returns atomically — refusing after removal would
    /// strand the prompt outside the queue instead of just leaving it be.
    /// A pasted-text segment is plain text, so it stays editable there; the web composer just shows its full content instead of a badge.
    public func queueEdit(for id: ACPSession.ID, itemId: UUID) async -> String? {
        guard legacyRuntimeAllowed(id) else { return nil }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return nil }
        guard let idx = session.queue.firstIndex(where: { $0.id == itemId }) else { return nil }
        let hasUnrepresentableSegment = session.queue[idx].restorableDraft.segments.contains { segment in
            switch segment {
            case .text, .upstreamReference, .pastedText: return false
            case .mention, .image: return true
            }
        }
        guard !hasUnrepresentableSegment else { return nil }
        guard let draft = session.takeForEditing(id: itemId) else { return nil }
        resolveQueuedPromptDispatchWaiter(sessionId: id, itemId: itemId)
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
        return draft.remoteQueuePlainText
    }

    /// Return a pending queued prompt to the local composer without losing
    /// its structured draft. The waiter is released so later model/mode
    /// selections cannot remain blocked by an item that will not dispatch.
    public func queueEditIntoComposer(for id: ACPSession.ID, itemId: UUID) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return }
        guard let draft = session.takeForEditing(id: itemId) else { return }
        persistComposerDraft(session.composerDraft.appending(draft), for: session)
        resolveQueuedPromptDispatchWaiter(sessionId: id, itemId: itemId)
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    public func queueClear(for id: ACPSession.ID) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return }
        let removedItems = session.clearPendingQueue()
        for item in removedItems {
            resolveQueuedPromptDispatchWaiter(sessionId: id, itemId: item.id)
        }
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    /// Remote twin of the "Up next" row's move up/down and drop: `itemId`
    /// takes `targetItemId`'s slot, under the same rules as the local row.
    public func queueMove(for id: ACPSession.ID, itemId: UUID, targetItemId: UUID) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return }
        guard let src = session.queue.firstIndex(where: { $0.id == itemId }),
              let dst = session.queue.firstIndex(where: { $0.id == targetItemId }),
              ACPTranscriptQueuePolicy.canMoveQueueItem(from: src, to: dst, queue: session.queue)
        else { return }
        session.moveInQueue(from: src, to: dst)
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    /// Remote twin of the "Up next" row's "Move to front".
    public func queuePromote(for id: ACPSession.ID, itemId: UUID) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return }
        guard session.forceQueueItem(id: itemId) else { return }
        persistQueue(for: session)
        runners[id]?.flushQueueIfIdle()
        onQueueChanged?(id, retainedCleanupHasActivePromptWork(for: id))
    }

    /// Steer from the remote client: same route the composer's ⌥⏎ takes.
    /// `ACPSubmitRoute.resolve` handles the degenerate idle+empty case by
    /// falling back to a plain send.
    public func steerPrompt(
        for id: ACPSession.ID, text: String, attachments: [ACPMessage.Attachment], draft: ACPComposerDraft? = nil,
        onResult: @escaping @MainActor (Bool) -> Void
    ) async {
        let suggestionSession = sessions[id]
        suggestionSession?.nextPromptWorkCount += 1
        defer { suggestionSession?.nextPromptWorkCount -= 1 }
        guard await confirmedWriterLease(for: id) else {
            onResult(false)
            return
        }
        let accepted = submit(sessionId: id, text: text, attachments: attachments, intent: .steer, draft: draft,
                              onCompleted: { ok in onResult(ok) })
        if accepted { onQueueChanged?(id, true) }
        if !accepted { onResult(false) }
    }

    /// Pending model/mode to apply once a runner registers: the writer took
    /// over but `attach` is still in flight, or the session was created by a
    /// surface that chose a model before ever attaching (a schedule). Keyed
    /// by session id. Applied in `attach`, before any queued prompt goes out.
    /// Any model recorded here was asked for, so the session no longer starts
    /// on the curated one, even after `session/new` applied it and the
    /// entry is dropped.
    public var pendingModel: [ACPSession.ID: String] = [:] {
        didSet { startsOnCuratedModel.subtract(pendingModel.keys) }
    }
    public var pendingMode: [ACPSession.ID: String] = [:]
    public private(set) var pendingConfigOptionValues: [ACPSession.ID: [String: ACPConfigValue]] = [:]
    /// The `configOptions` each session's `session/new` carries, once decided.
    /// See `startupConfigOptions(for:cwd:using:sessionCapabilities:)`.
    private var decidedStartupConfigOptions: [ACPSession.ID: [ACPInitialConfigOption]] = [:]
    /// A delegated child's requested model and reasoning, offered to its
    /// first `session/new`. See `holdPromptsForDelegatedSelection`.
    private var delegatedStartupSelections: [ACPSession.ID: ACPDelegatedModelSelection] = [:]
    private struct DeferredConfigOptionUpdate {
        let configId: String
        let value: ACPConfigValue
        let optimisticOption: ACPConfigOption
        let rollbackOption: ACPConfigOption
        let previousModel: String?
        let editRevision: UInt64
        let updatesModel: Bool

        public init(configId: String, value: ACPConfigValue, optimisticOption: ACPConfigOption, rollbackOption: ACPConfigOption, previousModel: String?, editRevision: UInt64, updatesModel: Bool) {
            self.configId = configId
            self.value = value
            self.optimisticOption = optimisticOption
            self.rollbackOption = rollbackOption
            self.previousModel = previousModel
            self.editRevision = editRevision
            self.updatesModel = updatesModel
        }
    }
    private var deferredConfigOptionUpdates: [ACPSession.ID: [DeferredConfigOptionUpdate]] = [:]
    private var activeDeferredConfigOptionUpdates: [ACPSession.ID: [String: DeferredConfigOptionUpdate]] = [:]
    private enum DeferredModelModeUpdate {
        case model(String)
        case mode(String)
    }
    private var deferredModelModeUpdates: [ACPSession.ID: [DeferredModelModeUpdate]] = [:]

    private struct ModelModeRestorationGate {
        let token: UUID
        var inFlightEdits = 0
        var waiters: [CheckedContinuation<Void, Never>] = []

        public init(token: UUID, inFlightEdits: Int = 0, waiters: [CheckedContinuation<Void, Never>] = []) {
            self.token = token
            self.inFlightEdits = inFlightEdits
            self.waiters = waiters
        }
    }
    private var modelModeRestorationGates: [ACPSession.ID: ModelModeRestorationGate] = [:]
    private enum ModelModeSelection {
        case model(String)
        case mode(String)
    }
    private struct ModelModeSelectionQueueTail {
        let token: UUID
        let task: Task<Void, Never>

        public init(token: UUID, task: Task<Void, Never>) {
            self.token = token
            self.task = task
        }
    }
    private var modelModeSelectionTails: [ACPSession.ID: ModelModeSelectionQueueTail] = [:]
    private var modelModeSelectionGenerations: [ACPSession.ID: UUID] = [:]
    private var queuedPromptDispatchWaiters: [ACPSession.ID: [UUID: @Sendable () -> Void]] = [:]
    /// Unattended review turns waiting on their result; see `runReviewTurn`.
    var reviewTurnWaiters: [ACPSession.ID: ACPReviewTurnWaiter] = [:]

    /// Toggle auto-run for a remotely-driven session. Writer-gated; persists.
    public func setAutoRun(for id: ACPSession.ID, enabled: Bool) async {
        guard legacyRuntimeAllowed(id) else { return }
        guard await confirmedWriterLease(for: id), let session = sessions[id] else { return }
        session.autoRunEnabled = enabled
        persist(session)
    }

    /// Records a model chip pick synchronously, then applies it in per-session order.
    @discardableResult
    public func enqueueModelSelection(for id: ACPSession.ID, modelId: String) -> Task<Void, Never> {
        enqueueModelModeSelection(for: id, selection: .model(modelId))
    }

    /// Records a mode chip pick synchronously, then applies it in per-session order.
    @discardableResult
    public func enqueueModeSelection(for id: ACPSession.ID, modeId: String) -> Task<Void, Never> {
        enqueueModelModeSelection(for: id, selection: .mode(modeId))
    }

    private func enqueueModelModeSelection(
        for id: ACPSession.ID,
        selection: ModelModeSelection
    ) -> Task<Void, Never> {
        guard legacyRuntimeAllowed(id) else { return Task {} }
        let session = sessions[id]
        session?.nextPromptWorkCount += 1
        let generation = modelModeSelectionGenerations[id] ?? UUID()
        modelModeSelectionGenerations[id] = generation
        let previousTask = modelModeSelectionTails[id]?.task
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer { session?.nextPromptWorkCount -= 1 }
            await previousTask?.value
            guard let self else { return }
            guard self.modelModeSelectionGenerations[id] == generation else {
                return
            }
            switch selection {
            case .model(let modelId):
                await self.applyModelSelection(
                    for: id,
                    modelId: modelId,
                    queueGeneration: generation
                )
            case .mode(let modeId):
                await self.applyModeSelection(
                    for: id,
                    modeId: modeId,
                    queueGeneration: generation
                )
            }
            guard self.modelModeSelectionTails[id]?.token == token else { return }
            self.modelModeSelectionTails[id] = nil
            self.modelModeSelectionGenerations[id] = nil
        }
        modelModeSelectionTails[id] = ModelModeSelectionQueueTail(token: token, task: task)
        return task
    }

    /// Keeps a prompt dispatch ordered with same-session chip selections.
    private func enqueueAfterModelModeSelections(
        for id: ACPSession.ID,
        onInvalidated: @escaping @MainActor () -> Void,
        operation: @escaping @MainActor () async -> Void
    ) {
        let suggestionSession = sessions[id]
        suggestionSession?.nextPromptWorkCount += 1
        let generation = modelModeSelectionGenerations[id] ?? UUID()
        modelModeSelectionGenerations[id] = generation
        let previousTask = modelModeSelectionTails[id]?.task
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer { suggestionSession?.nextPromptWorkCount -= 1 }
            await previousTask?.value
            guard let self,
                  self.modelModeSelectionGenerations[id] == generation
            else {
                onInvalidated()
                return
            }
            await operation()
            guard self.modelModeSelectionTails[id]?.token == token
            else { return }
            self.modelModeSelectionTails[id] = nil
            self.modelModeSelectionGenerations[id] = nil
        }
        modelModeSelectionTails[id] = ModelModeSelectionQueueTail(token: token, task: task)
    }

    /// Selects a model optimistically and waits for its ordered application.
    public func setModel(for id: ACPSession.ID, modelId: String) async {
        guard legacyRuntimeAllowed(id) else { return }
        await enqueueModelSelection(for: id, modelId: modelId).value
    }

    private func applyModelSelection(
        for id: ACPSession.ID,
        modelId: String,
        queueGeneration: UUID
    ) async {
        guard let session = sessions[id] else { return }
        if runners[id] == nil {
            let awaitingLeaseClaim = observedLeases[id] == nil
                && isAwaitingInitialLeaseObservation(sessionId: id)
            guard !isMirror(sessionId: id) || awaitingLeaseClaim else { return }
            session.currentModel = modelId
            pendingModel[id] = modelId
            return
        }
        var restorationGateToken = beginModelModeRestorationEdit(for: id)
        defer {
            if let restorationGateToken {
                finishModelModeRestorationEdit(for: id, gateToken: restorationGateToken)
            }
        }
        guard await confirmedWriterLease(for: id),
              sessions[id] === session,
              modelModeSelectionGenerations[id] == queueGeneration
        else { return }
        let activeRestoreGateToken = modelModeRestorationGates[id]?.token
        if activeRestoreGateToken != restorationGateToken {
            if let restorationGateToken {
                finishModelModeRestorationEdit(for: id, gateToken: restorationGateToken)
            }
            restorationGateToken = beginModelModeRestorationEdit(for: id)
        }
        session.currentModel = modelId
        persist(session)
        guard let runner = runners[id] else {
            pendingModel[id] = modelId
            return
        }
        guard !session.isRestoringPersistedConfigOptions,
              modelModeRestorationGates[id] == nil
        else {
            deferredModelModeUpdates[id, default: []].append(.model(modelId))
            return
        }
        let remoteId = session.remoteSessionId ?? id
        try? await runner.connection.setModel(sessionId: remoteId, modelId: modelId)
    }

    /// Selects a mode optimistically and waits for its ordered application.
    public func setMode(for id: ACPSession.ID, modeId: String) async {
        guard legacyRuntimeAllowed(id) else { return }
        await enqueueModeSelection(for: id, modeId: modeId).value
    }

    private func applyModeSelection(
        for id: ACPSession.ID,
        modeId: String,
        queueGeneration: UUID
    ) async {
        guard let session = sessions[id] else { return }
        if runners[id] == nil {
            let awaitingLeaseClaim = observedLeases[id] == nil
                && isAwaitingInitialLeaseObservation(sessionId: id)
            guard !isMirror(sessionId: id) || awaitingLeaseClaim else { return }
            session.currentMode = modeId
            pendingMode[id] = modeId
            return
        }
        var restorationGateToken = beginModelModeRestorationEdit(for: id)
        defer {
            if let restorationGateToken {
                finishModelModeRestorationEdit(for: id, gateToken: restorationGateToken)
            }
        }
        guard await confirmedWriterLease(for: id),
              sessions[id] === session,
              modelModeSelectionGenerations[id] == queueGeneration
        else { return }
        let activeRestoreGateToken = modelModeRestorationGates[id]?.token
        if activeRestoreGateToken != restorationGateToken {
            if let restorationGateToken {
                finishModelModeRestorationEdit(for: id, gateToken: restorationGateToken)
            }
            restorationGateToken = beginModelModeRestorationEdit(for: id)
        }
        session.currentMode = modeId
        persist(session)
        guard let runner = runners[id] else {
            pendingMode[id] = modeId
            return
        }
        guard !session.isRestoringPersistedConfigOptions,
              modelModeRestorationGates[id] == nil
        else {
            deferredModelModeUpdates[id, default: []].append(.mode(modeId))
            return
        }
        let remoteId = session.remoteSessionId ?? id
        try? await runner.connection.setMode(sessionId: remoteId, modeId: modeId)
    }

    /// Select a config option. Applies and persists the optimistic value on
    /// the main actor, then sends the RPC immediately or queues the choice
    /// until attach restoration completes.
    @discardableResult
    public func setConfigOption(
        for id: ACPSession.ID,
        configId: String,
        value: ACPConfigValue
    ) -> Task<Void, Never>? {
        guard legacyRuntimeAllowed(id) else { return nil }
        guard !isDisposed, let session = sessions[id],
              !isMirror(sessionId: id),
              let index = session.availableConfigOptions.firstIndex(where: { $0.id == configId })
        else { return nil }

        let previousOption = session.availableConfigOptions[index]
        guard previousOption.acceptsPersistedValue(value),
              previousOption.currentValue != value
        else { return nil }

        let optimisticOption = previousOption.withCurrentValue(value)
        let updatesModel = previousOption.category == "model" || previousOption.category == "Model"
        let isConfigBackedModel: Bool = {
            guard case .configOption(let modelId) = session.chipState.models?.source else { return false }
            return modelId == configId
        }()
        let previousModel = session.currentModel
        session.markUserConfigOptionEdit(for: configId)
        let editRevision = session.userConfigOptionEditRevision(for: configId)
        session.availableConfigOptions[index] = optimisticOption
        if updatesModel, case .string(let modelId) = value {
            session.currentModel = modelId
        }

        let hasPendingValue = pendingConfigOptionValues[id]?[configId] != nil
        let hasPendingModel = isConfigBackedModel && pendingModel[id] != nil
        guard runners[id] != nil, !hasPendingValue, !hasPendingModel else {
            if isConfigBackedModel, case .string(let modelId) = value {
                pendingModel[id] = modelId
            } else {
                pendingConfigOptionValues[id, default: [:]][configId] = value
            }
            persist(session)
            return nil
        }

        if session.isRestoringPersistedConfigOptions {
            enqueueDeferredConfigOptionUpdate(
                session: session,
                configId: configId,
                value: value,
                optimisticOption: optimisticOption,
                rollbackOption: previousOption,
                previousModel: previousModel,
                editRevision: editRevision,
                updatesModel: updatesModel
            )
            return nil
        }

        persist(session)
        session.nextPromptWorkCount += 1
        return Task { @MainActor [weak self] in
            defer { session.nextPromptWorkCount -= 1 }
            guard let self else { return }
            await self.sendConfigOptionUpdate(
                session: session,
                configId: configId,
                value: value,
                optimisticOption: optimisticOption,
                rollbackOption: previousOption,
                previousModel: previousModel,
                editRevision: editRevision,
                updatesModel: updatesModel
            )
        }
    }

    /// Queues a config option value for a session that has not attached yet,
    /// before the agent has advertised its options, so `setConfigOption`
    /// cannot validate it. Attach applies it after any `pendingModel`, and
    /// skips it if the agent does not advertise the option or value then.
    public func queueInitialConfigOption(for id: ACPSession.ID, configId: String, value: ACPConfigValue) {
        guard legacyRuntimeAllowed(id) else { return }
        guard sessions[id] != nil, runners[id] == nil, !isMirror(sessionId: id) else { return }
        pendingConfigOptionValues[id, default: [:]][configId] = value
    }

    private func sendConfigOptionUpdate(
        session: ACPSession,
        configId: String,
        value: ACPConfigValue,
        optimisticOption: ACPConfigOption,
        rollbackOption: ACPConfigOption,
        previousModel: String?,
        editRevision: UInt64,
        updatesModel: Bool,
        deferDuringRestoration: Bool = true
    ) async {
        let id = session.id
        guard sessions[id] === session,
              session.userConfigOptionEditRevision(for: configId) == editRevision,
              session.availableConfigOptions.contains(where: { $0.id == configId })
        else { return }
        guard await confirmedWriterLease(for: id) else {
            rollbackConfigOptionSelection(
                session: session,
                configId: configId,
                expectedOption: optimisticOption,
                rollbackOption: rollbackOption,
                value: value,
                editRevision: editRevision,
                previousModel: previousModel,
                updatesModel: updatesModel
            )
            return
        }
        guard sessions[id] === session,
              session.userConfigOptionEditRevision(for: configId) == editRevision,
              let currentIndex = session.availableConfigOptions.firstIndex(where: { $0.id == configId })
        else { return }
        if deferDuringRestoration, session.isRestoringPersistedConfigOptions {
            enqueueDeferredConfigOptionUpdate(
                session: session,
                configId: configId,
                value: value,
                optimisticOption: optimisticOption,
                rollbackOption: rollbackOption,
                previousModel: previousModel,
                editRevision: editRevision,
                updatesModel: updatesModel
            )
            return
        }

        guard let activeRunner = runners[id] else {
            let isConfigBackedModel: Bool = {
                guard case .configOption(let modelId) = session.chipState.models?.source else { return false }
                return modelId == configId
            }()
            if isConfigBackedModel, case .string(let modelId) = value {
                pendingModel[id] = modelId
            } else {
                pendingConfigOptionValues[id, default: [:]][configId] = value
            }
            persist(session)
            return
        }

        let currentOption = session.availableConfigOptions[currentIndex]
        guard currentOption.acceptsPersistedValue(value) else {
            persist(session)
            return
        }
        let requestRollbackOption = currentOption == optimisticOption ? rollbackOption : currentOption
        let requestOption = currentOption.withCurrentValue(value)
        if currentOption != requestOption {
            session.availableConfigOptions[currentIndex] = requestOption
        }
        if updatesModel, case .string(let modelId) = value {
            session.currentModel = modelId
        }

        let remoteId = session.remoteSessionId ?? id
        let baselineConfigOptions = session.availableConfigOptions
        let baselineConfigOptionsRevision = session.availableConfigOptionsRevision
        // The effort the user had before a model switch, which the new model may keep,
        // and its edit revision: a newer pick during the switch wins.
        let effortBeforeSwitch: (id: String, value: String, revision: UInt64)? = {
            guard updatesModel, case .configOption(let effortId)? = session.chipState.thinking?.source,
                  effortId != configId, let current = session.chipState.thinking?.currentId
            else { return nil }
            return (effortId, current, session.userConfigOptionEditRevision(for: effortId))
        }()
        do {
            let updated = try await activeRunner.connection.setConfigOption(
                sessionId: remoteId,
                configId: configId,
                value: value
            )
            guard sessions[id] === session else { return }
            guard !updated.isEmpty else { return }
            guard let merged = ACPConfigOption.mergingSuccessfulSetResponse(
                updated,
                configId: configId,
                selectedValue: value,
                currentConfigOptions: session.availableConfigOptions,
                baselineConfigOptions: baselineConfigOptions,
                baselineConfigOptionsRevision: baselineConfigOptionsRevision,
                currentConfigOptionsRevision: session.availableConfigOptionsRevision
            ) else {
                persist(session)
                return
            }
            let previousModelSource = session.chipState.models?.source
            session.availableConfigOptions = merged
            if case .configOption(let modelId) = session.chipState.models?.source {
                session.currentModel = session.availableConfigOptions
                    .first { $0.id == modelId }?.currentStringValue
            } else if case .configOption = previousModelSource,
                      session.chipState.models == nil {
                session.currentModel = nil
            } else if updatesModel {
                session.currentModel = session.availableConfigOptions
                    .first { $0.id == configId }?.currentStringValue
            }
            persist(session)
            if let effortBeforeSwitch, case .string(let modelId) = value,
               session.userConfigOptionEditRevision(for: effortBeforeSwitch.id) == effortBeforeSwitch.revision,
               let keep = ACPModelEfforts.effortToKeep(
                previousEffort: effortBeforeSwitch.value,
                newModelEfforts: session.availableConfigOptions.first { $0.id == configId }?
                    .options.first { $0.id == modelId }?.reasoningEfforts,
                effortOption: session.availableConfigOptions.first { $0.id == effortBeforeSwitch.id }) {
                await setConfigOption(for: id, configId: effortBeforeSwitch.id, value: .string(keep))?.value
            }
        } catch {
            rollbackConfigOptionSelection(
                session: session,
                configId: configId,
                expectedOption: requestOption,
                rollbackOption: requestRollbackOption,
                value: value,
                editRevision: editRevision,
                previousModel: previousModel,
                updatesModel: updatesModel
            )
        }
    }
    private func enqueueDeferredConfigOptionUpdate(
        session: ACPSession,
        configId: String,
        value: ACPConfigValue,
        optimisticOption: ACPConfigOption,
        rollbackOption: ACPConfigOption,
        previousModel: String?,
        editRevision: UInt64,
        updatesModel: Bool
    ) {
        let sessionId = session.id
        let earlierUpdate = deferredConfigOptionUpdates[sessionId, default: []]
            .first { $0.configId == configId }
            ?? activeDeferredConfigOptionUpdates[sessionId]?[configId]
        deferredConfigOptionUpdates[sessionId, default: []].append(DeferredConfigOptionUpdate(
            configId: configId,
            value: value,
            optimisticOption: optimisticOption,
            rollbackOption: earlierUpdate?.rollbackOption ?? rollbackOption,
            previousModel: earlierUpdate?.previousModel ?? previousModel,
            editRevision: editRevision,
            updatesModel: updatesModel
        ))
        persist(session)
    }

    private func flushDeferredConfigOptionUpdates(
        for session: ACPSession,
        using runner: ACPSessionRunner,
        attempt: AttachmentAttempt
    ) async {
        let sessionId = session.id
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
        while var queuedUpdates = deferredConfigOptionUpdates[sessionId],
              !queuedUpdates.isEmpty {
            let update = queuedUpdates.removeFirst()
            deferredConfigOptionUpdates[sessionId] = queuedUpdates.isEmpty ? nil : queuedUpdates
            activeDeferredConfigOptionUpdates[sessionId, default: [:]][update.configId] = update
            await sendConfigOptionUpdate(
                session: session,
                configId: update.configId,
                value: update.value,
                optimisticOption: update.optimisticOption,
                rollbackOption: update.rollbackOption,
                previousModel: update.previousModel,
                editRevision: update.editRevision,
                updatesModel: update.updatesModel,
                deferDuringRestoration: false
            )
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            if activeDeferredConfigOptionUpdates[sessionId]?[update.configId]?.editRevision == update.editRevision {
                activeDeferredConfigOptionUpdates[sessionId]?[update.configId] = nil
            }
            if activeDeferredConfigOptionUpdates[sessionId]?.isEmpty == true {
                activeDeferredConfigOptionUpdates[sessionId] = nil
            }
            guard sessions[sessionId] === session, runners[sessionId] === runner else {
                deferredConfigOptionUpdates[sessionId] = nil
                activeDeferredConfigOptionUpdates[sessionId] = nil
                return
            }
        }
    }

    private func flushDeferredModelModeUpdates(
        for session: ACPSession,
        using runner: ACPSessionRunner,
        attempt: AttachmentAttempt
    ) async {
        let sessionId = session.id
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
        while var queuedUpdates = deferredModelModeUpdates[sessionId],
              !queuedUpdates.isEmpty {
            let update = queuedUpdates.removeFirst()
            deferredModelModeUpdates[sessionId] = queuedUpdates.isEmpty ? nil : queuedUpdates
            let remoteId = session.remoteSessionId ?? sessionId
            switch update {
            case .model(let modelId):
                try? await runner.connection.setModel(sessionId: remoteId, modelId: modelId)
            case .mode(let modeId):
                try? await runner.connection.setMode(sessionId: remoteId, modeId: modeId)
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            guard sessions[sessionId] === session, runners[sessionId] === runner else {
                deferredModelModeUpdates[sessionId] = nil
                return
            }
        }
    }

    private func beginModelModeRestorationEdit(for sessionId: ACPSession.ID) -> UUID? {
        guard var gate = modelModeRestorationGates[sessionId] else { return nil }
        gate.inFlightEdits += 1
        modelModeRestorationGates[sessionId] = gate
        return gate.token
    }

    private func finishModelModeRestorationEdit(
        for sessionId: ACPSession.ID,
        gateToken: UUID
    ) {
        guard var gate = modelModeRestorationGates[sessionId],
              gate.token == gateToken
        else { return }
        gate.inFlightEdits -= 1
        guard gate.inFlightEdits == 0 else {
            modelModeRestorationGates[sessionId] = gate
            return
        }
        let waiters = gate.waiters
        gate.waiters = []
        modelModeRestorationGates[sessionId] = gate
        waiters.forEach { $0.resume() }
    }

    private func waitForModelModeRestorationEdits(
        for sessionId: ACPSession.ID,
        attempt: AttachmentAttempt,
        session: ACPSession
    ) async {
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
        guard let gate = modelModeRestorationGates[sessionId],
              gate.inFlightEdits > 0
        else { return }
        let gateToken = gate.token
        await withCheckedContinuation { continuation in
            guard var currentGate = modelModeRestorationGates[sessionId],
                  currentGate.token == gateToken,
                  currentGate.inFlightEdits > 0
            else {
                continuation.resume()
                return
            }
            currentGate.waiters.append(continuation)
            modelModeRestorationGates[sessionId] = currentGate
        }
    }

    private func rollbackConfigOptionSelection(
        session: ACPSession,
        configId: String,
        expectedOption: ACPConfigOption,
        rollbackOption: ACPConfigOption,
        value: ACPConfigValue,
        editRevision: UInt64,
        previousModel: String?,
        updatesModel: Bool
    ) {
        guard sessions[session.id] === session,
              session.userConfigOptionEditRevision(for: configId) == editRevision,
              let index = session.availableConfigOptions.firstIndex(where: { $0.id == configId }),
              session.availableConfigOptions[index] == expectedOption
        else { return }

        session.availableConfigOptions[index] = rollbackOption
        if updatesModel,
           case .string(let selectedModel) = value,
           session.currentModel == selectedModel {
            if let restoredModel = rollbackOption.currentStringValue {
                session.currentModel = restoredModel
            } else {
                session.currentModel = previousModel
            }
        }
        if session.isRestoringPersistedConfigOptions,
           let persistedValue = persistedRows[session.id]?.configOptionValues[configId],
           rollbackOption.acceptsPersistedValue(persistedValue) {
            session.retainConfigOptionRestoration(
                persistedValue,
                loadedValue: rollbackOption.currentValue,
                for: configId
            )
        }
        persist(session)
    }

    private func discardDeferredConfigOptionUpdates(for sessionId: ACPSession.ID) {
        deferredConfigOptionUpdates[sessionId] = nil
        activeDeferredConfigOptionUpdates[sessionId] = nil
    }

    private func registerQueuedPromptDispatchWaiter(
        sessionId: ACPSession.ID,
        itemId: UUID,
        waiter: @escaping @Sendable () -> Void
    ) {
        queuedPromptDispatchWaiters[sessionId, default: [:]][itemId] = waiter
    }

    private func resolveQueuedPromptDispatchWaiter(sessionId: ACPSession.ID, itemId: UUID) {
        guard var waiters = queuedPromptDispatchWaiters[sessionId],
              let waiter = waiters.removeValue(forKey: itemId)
        else { return }
        queuedPromptDispatchWaiters[sessionId] = waiters.isEmpty ? nil : waiters
        waiter()
    }

    private func resolveQueuedPromptDispatchWaiters(for sessionId: ACPSession.ID) {
        let waiters = queuedPromptDispatchWaiters.removeValue(forKey: sessionId)
        waiters?.values.forEach { $0() }
    }

    private func discardDeferredModelModeUpdates(
        for sessionId: ACPSession.ID
    ) {
        deferredModelModeUpdates[sessionId] = nil
        modelModeSelectionTails[sessionId] = nil
        modelModeSelectionGenerations[sessionId] = nil
        resolveQueuedPromptDispatchWaiters(for: sessionId)
    }

    /// Sessions for which THIS instance holds the writer lease (backing store).
    public var _ownedLeases: Set<ACPSession.ID> = [] {
        willSet {
            summaryWillChange.send()
            for id in _ownedLeases.subtracting(newValue) { sessions[id]?.nextPromptActivity.send() }
        }
    }
    private var ownedLeaseTokens: [ACPSession.ID: String] = [:]
    private var observedLeases: [ACPSession.ID: ACPSessionLease?] = [:] {
        willSet {
            summaryWillChange.send()
            let previous = observedLeases
            for id in _ownedLeases where newValue[id] != previous[id] {
                let lease = newValue[id] ?? nil
                if lease?.ownerInstance != instanceId { sessions[id]?.nextPromptActivity.send() }
            }
        }
    }
    /// Per-session periodic heartbeat tasks (backing store).
    public var _heartbeatTasks: [ACPSession.ID: Task<Void, Never>] = [:]
    private var heartbeatTaskTokens: [ACPSession.ID: String] = [:]

    /// Per-session debounced write tasks for `composer_drafts`. The
    /// in-memory `session.composerDraft` updates on every keystroke;
    /// the SQLite write only fires after a brief idle (or a forced
    /// flush on submit / delete). Cancelled and re-scheduled on each
    /// further keystroke so a typing burst produces one write.
    private var pendingDraftWrites: [ACPSession.ID: Task<Void, Never>] = [:]
    private struct DraftFlushHandoff {
        let draft: ACPComposerDraft
        let sequence: UInt64

        public init(draft: ACPComposerDraft, sequence: UInt64) {
            self.draft = draft
            self.sequence = sequence
        }
    }
    private var draftFlushHandoffs: [ACPSession.ID: DraftFlushHandoff] = [:]
    /// Edits and explicit clears must win over pending saves and hydration snapshots.
    private var editedGoalDrafts: [ACPSession.ID: String] = [:]
    private static let draftDebounceNanos: UInt64 = 300_000_000
    private var v2PreviewOwners: [ACPSession.ID: (epoch: UUID, owner: ACPV2PreviewOwner)] = [:]
    private var v2PreviewCreations: [ACPSession.ID: UUID] = [:]
    private var v2PreviewProcessesEnded: Set<ACPSession.ID> = []
#if DEBUG
    public var v2PreviewStartupTimeoutForTesting: Duration?
    public var v2PreviewAdmissionRecordsForTesting: [ACPV2PreviewQualifiedAdapter]?
    public var prepareV2PreviewLaunchForTesting: (@MainActor (String) async throws -> ACPV2PreviewPreparedLaunch)?
#endif
    private let setupEvaluator: ACPSetupEvaluator
    private let resolvesManagedLaunchPath: Bool
    private let remoteAdapterResolver: ACPRemoteAdapterResolver
    private let connectionFactory: ACPConnectionFactory
    private let injectedConnectionFactory: ACPConnectionFactory?
    private let brokerServiceFactory: ACPBrokerServiceFactory?
    private let isolatedBrokerServiceFactory: ACPBrokerServiceFactory?
    private let attachmentStartupTimeout: Duration
    private let restartTeardownTimeout: Duration
    /// Answers, at attach, what to do with a delegated child's prompt hold
    /// (nil: unknown, e.g. a store read failed). Every attach path (a
    /// restored tab, startup recovery, a delegated start) runs it before the
    /// runner can drain the queue, so none can dispatch a prompt first.
    private let delegatedSelectionHoldResolver:
        (@MainActor (ACPSession.ID) async -> ACPDelegatedSelectionHoldDecision?)?
    /// How long delegated reasoning validation waits for the config options
    /// an agent publishes after `session/set_model` before rejecting.
    private let delegatedReasoningRefreshTimeout: Duration
    /// How long `answerVisualAid` waits for its prompt to register; tests shorten it.
    public var visualAidPromptRegistrationWait: Duration = ACPSessionManager.visualAidPromptRegistrationTimeout
    /// How long `createFork` waits for a detached source to attach before
    /// importing its transcript instead; tests shorten it.
    public var forkSourceAttachWait: Duration = .seconds(30)
#if DEBUG
    public func persistACPBrokerStateForTesting(sessionId: ACPSession.ID, state: ACPBrokerDurableState) {
        persistACPBrokerState(sessionId: sessionId, state: state)
    }
    public var beforeBrokerRestoreReadForTesting: (@MainActor () async -> Void)?
    public var beforeBrokerClientRegistrationForTesting: (@MainActor (_ isolated: Bool) async -> Void)?
    public var afterBrokerClientShutdownRequestedForTesting: (@MainActor (_ isolated: Bool) async -> Void)?
    public var beforeRestartRunnerStopForTesting: (@MainActor (_ sessionId: ACPSession.ID) async -> Void)?
    public var afterRestartRetiringConnectionDetachForTesting: (@MainActor (_ sessionId: ACPSession.ID) async -> Void)?
    public var beforeTakeoverAttachForTesting: (@MainActor (_ sessionId: ACPSession.ID) async -> Void)?
    public var beforePersistenceForTesting: (@MainActor () async -> Void)?
    /// Runs inside `sendPrompt`, just before the writer lease is confirmed.
    public var beforeLeaseConfirmationForTesting: (@MainActor () async -> Void)?
    public var beforeDiscoveryImportForTesting: (@MainActor () async -> Void)?
    public var beforeLeaseReadForTesting: (@MainActor () async -> Void)?
    public var afterRunnerRegistrationForTesting: (@MainActor (_ sessionId: ACPSession.ID) async -> Void)?
    public var pendingFreshBrokerNamespacesForTesting: Set<ACPSession.ID> {
        pendingFreshBrokerNamespaces
    }
#endif
    private var resolvedRemoteAdapters: [String: ACPResolvedRemoteAdapter] = [:]
    private var inFlightHydrations: [ACPSession.ID: Task<Void, Never>] = [:]
    /// Per-session task that prepends pre-tail messages after the initial
    /// tail-only paint applied by `applyHydration`. Tracked so tests (and
    /// teardown) can wait for it; production UI does not.
    private var inFlightBackfills: [ACPSession.ID: Task<Void, Never>] = [:]
    private var pendingBackfillOlderMessages: [ACPSession.ID: [ACPHydratedMessage]] = [:]
    /// Awaited by each older-message backfill before it touches the
    /// transcript. Tests use it to observe the tail-only first paint, which
    /// otherwise depends on main-actor job ordering. Nil in production.
    public var beforeBackfill: (@MainActor () async -> Void)?

    /// Per-session UI refcount. When this drops to zero AND the session is
    /// not `attached`, the cached `ACPSession` is evicted from `sessions`.
    /// Re-opening through `placeholderSession` + `hydrateIfNeeded` recreates
    /// it cleanly from SQLite.
    private var sessionRefCounts: [ACPSession.ID: Int] = [:]
    /// Per-session active tab count. Other surfaces may retain a cached
    /// session without making its transcript visible; mirror polling uses
    /// this narrower signal to back off when the ACP tab is not on screen.
    private var visibleSessionCounts: [ACPSession.ID: Int] = [:]
    /// Per-session count of on-screen chat surfaces. Narrower than
    /// `visibleSessionCounts`: a visual-aid tab keeps the mirror hot but does
    /// not show the conversation, so only the chat drives `seenTracker`.
    private var chatVisibleCounts: [ACPSession.ID: Int] = [:]
    /// Whether each session is seen (chat visible and app active). The app
    /// owns `onEvent` and the real app-active state; the manager persists
    /// `last_seen_at` whenever a session becomes unseen.
    public let seenTracker = SessionSeenTracker(now: Date.init, appActive: true)
    /// Names of paired Macs a new root session may be told it can delegate to.
    public var delegationPeerNamesProvider: @MainActor () -> [String] = { [] }
    public var remoteServerIdProvider: @MainActor () -> String? = { nil }
    private var remoteCoordinator: ACPRemoteSessionCoordinator? {
        didSet { observeRemoteAuthority() }
    }
    private var remoteAuthorityChanges: ChangeSubscription?

    /// Remote authority is part of `isWriter`, so its changes are summary changes.
    private func observeRemoteAuthority() {
        remoteAuthorityChanges = remoteCoordinator?.authorityWillChange.observe { [weak self] in
            self?.summaryWillChange.send()
        }
    }

    private func coordination() throws -> ACPRemoteSessionCoordinator? {
        guard let host = effectiveRemoteHost() else { return nil }
        if let remoteCoordinator { return remoteCoordinator }
        guard let serverId = remoteServerIdProvider(), !serverId.isEmpty else {
            throw RemoteSessionUnavailable(message: "The SSH session requires a persisted machine identity.")
        }
        let coordinator = ACPRemoteSessionCoordinator(host: host, owner: .init(serverId: serverId, instanceId: instanceId))
        remoteCoordinator = coordinator
        return coordinator
    }

    private func remoteKey(sessionId: ACPSession.ID) async throws -> RemoteSessionKey {
        let row = try await persistence.loadSession(id: sessionId)
        guard let row else { throw ACPSessionReplicaError.missingSession }
        return .init(worktreePath: RemotePath.realPath(worktreePath), agentId: row.agentId, remoteSessionId: row.remoteSessionId)
    }

    private func remoteWriterStatus(sessionId: ACPSession.ID) -> String {
        retainedCleanupHasActivePromptWork(for: sessionId) ? "busy" : "idle"
    }

    private func recoverRemoteConversation(session: ACPSession, attempt: AttachmentAttempt) async throws {
        let sessionId = session.id
        _ = try await resolveStoredBrokerRestore(sessionId: sessionId)
        guard let coordinator = remoteCoordinator, let previousLease = coordinator.lease(sessionId: sessionId),
              let previousFence = coordinator.fence(sessionId: sessionId), let oldToken = attempt.leaseToken,
              previousFence.token == oldToken else { throw RemoteSessionUnavailable.ownershipLost }
        stopHeartbeat(sessionId: sessionId)
        stopWriterWatch(sessionId: sessionId)
        cancelAutoReconnect(sessionId: sessionId)
        guard await coordinator.flush(sessionId: sessionId) else { throw RemoteSessionUnavailable.ownershipLost }
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { throw CancellationError() }
        coordinator.stopPublishing(sessionId: sessionId)
        // Retire the predecessor while its bound identity is still durable.
        // A crash after cutover must leave only the new process to rediscover.
        try await coordinator.killProc(sessionId: sessionId, expectedFence: previousFence)
        await coordinator.release(sessionId: sessionId, expectedFence: previousFence)
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { throw CancellationError() }
        coordinator.markUnavailable(sessionId: sessionId)
        let procId = Self.helperACPProcId(sessionId: sessionId) + "-" + UUID().uuidString
        guard try await persistence.prepareRemoteContextRecovery(
            fence: .init(sessionId: sessionId, ownerInstance: instanceId, token: oldToken), procId: procId
        ), isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
            throw RemoteSessionUnavailable.ownershipLost
        }
        persistedRows[sessionId]?.remoteSessionId = nil
        persistedRows[sessionId]?.contextRecoveryPending = true
        persistedRows[sessionId]?.recoveryProcId = procId
        session.remoteSessionId = nil
        let token = UUID().uuidString
        var nextFence: RemoteSessionFence?
        do {
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { throw CancellationError() }
            let claim = try await coordinator.claim(sessionId: sessionId,
                key: .init(worktreePath: previousLease.key.worktreePath, agentId: previousLease.key.agentId, remoteSessionId: nil),
                proposedProcId: procId,
                requestedToken: token)
            guard let fence = claim.fence else { throw RemoteSessionUnavailable.ownershipLost }
            nextFence = fence
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { throw CancellationError() }
            guard let lease = try await persistence.rotateRemoteRecoveryLease(
                fence: .init(sessionId: sessionId, ownerInstance: instanceId, token: oldToken), pid: pid,
                now: Int64(Date().timeIntervalSince1970), token: token
            ) else { throw RemoteSessionUnavailable.ownershipLost }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
                  coordinator.fence(sessionId: sessionId) == fence else { throw CancellationError() }
            _ownedLeases.insert(sessionId)
            ownedLeaseTokens[sessionId] = token
            observedLeases[sessionId] = lease
            attempt.connectionShutdownRequested = true
            await attempt.connection?.shutdown()
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { throw CancellationError() }
            attempt.leaseToken = nil
            _ = supersedeAttachmentAttempt(for: sessionId)
            let replacement = AttachmentAttempt()
            attachmentAttempts[sessionId] = replacement
            connectionOwnerIDs[sessionId] = replacement.id
            retireBuiltInMCPAttachment(sessionId: sessionId)
            brokerCallbackOwnerIDs[sessionId] = nil
            session.agentState = .idle
            await runAttachmentAttempt(replacement, to: sessionId, freshlyCreated: false)
        } catch {
            await releaseWriterLease(sessionId: sessionId, leaseToken: token)
            if let nextFence { await coordinator.release(sessionId: sessionId, expectedFence: nextFence) }
            throw error
        }
    }

    private func persistRemoteRecoveryBinding(sessionId: ACPSession.ID, lease: RemoteSessionLease, localFence: ACPSessionLeaseFence) async throws {
        guard let row = try await persistence.loadSession(id: sessionId),
              let procId = row.recoveryProcId, let remoteSessionId = lease.key.remoteSessionId else { return }
        guard procId == lease.procId,
              try await persistence.completeRemoteContextRecoveryBinding(
                fence: localFence, procId: procId, remoteSessionId: remoteSessionId
              ) else { throw RemoteSessionUnavailable.ownershipLost }
        persistedRows[sessionId]?.remoteSessionId = remoteSessionId
        persistedRows[sessionId]?.recoveryProcId = nil
        sessions[sessionId]?.remoteSessionId = remoteSessionId
    }

    private func acquireRemoteAuthority(sessionId: ACPSession.ID, lease: ACPSessionLease) async throws -> Bool {
        guard let row = try await persistence.loadSession(id: sessionId) else { throw ACPSessionReplicaError.missingSession }
        _ = try ACPBrokerRestorePolicy.resolve(row: row, supportedVersions: makeProtocolSelection().supportedVersions)
        guard let coordinator = try coordination() else { return true }
        let key = RemoteSessionKey(worktreePath: RemotePath.realPath(worktreePath), agentId: row.agentId, remoteSessionId: row.remoteSessionId)
        let proposedProcId = row.recoveryProcId ?? coordinator.lease(sessionId: sessionId).flatMap {
            $0.key.agentId == key.agentId && $0.key.remoteSessionId == key.remoteSessionId ? $0.procId : nil
        } ?? Self.helperACPProcId(sessionId: sessionId)
        let result = try await coordinator.claim(sessionId: sessionId, key: key, proposedProcId: proposedProcId, requestedToken: lease.token)
        guard let remoteFence = result.fence else { return false }
        guard ownedLeaseTokens[sessionId] == lease.token, !isDisposed else {
            await coordinator.release(sessionId: sessionId, expectedFence: remoteFence)
            return false
        }
        // Replica imports can span the remote lease TTL.
        startHeartbeat(sessionId: sessionId)
        try await persistRemoteRecoveryBinding(sessionId: sessionId, lease: result.lease,
            localFence: .init(sessionId: sessionId, ownerInstance: instanceId, token: lease.token))
        if !coordinator.isPublishing(sessionId: sessionId) {
            try await coordinator.syncMirror(sessionId: sessionId, lease: result.lease, persistence: persistence,
                                             localFence: .init(sessionId: sessionId, ownerInstance: instanceId, token: lease.token)) { [weak self] in
                self?.ownedLeaseTokens[sessionId] == lease.token && self?.isDisposed == false
            }
            if sessions[sessionId] != nil { await refreshMirror(sessionId: sessionId) }
        }
        guard ownedLeaseTokens[sessionId] == lease.token, !isDisposed else { return false }
        try await coordinator.startPublishing(sessionId: sessionId, persistence: persistence,
            localFence: .init(sessionId: sessionId, ownerInstance: instanceId, token: lease.token), status: { [weak self] in
            self?.remoteWriterStatus(sessionId: sessionId) ?? "idle"
        }, onLeaseLost: { [weak self] in
            await self?.standDown(sessionId: sessionId, leaseToken: lease.token)
        })
        return true
    }
    // MARK: Mirror state (read-only follower when another instance holds the lease)
    /// Sessions another process holds, followed read-only.
    private var followTasks: [ACPSession.ID: Task<Void, Never>] = [:]
    /// The connections a follow has open. Stopping shuts them down, which
    /// also fails an RPC the adapter never answers: cancelling the task
    /// alone would leave it waiting, and the adapter running.
    private var followConnections: [ACPSession.ID: [ACPConnection]] = [:]
    /// How often a followed session is read again. An unchanged session
    /// costs the agent a few file checks per read.
    public var followerPollInterval: Duration = .seconds(3)
    private var mirrorTokens: [ACPSession.ID: Int32] = [:]
    private var mirrorDebounce: [ACPSession.ID: Task<Void, Never>] = [:]
    private var mirrorPoll: [ACPSession.ID: Task<Void, Never>] = [:]
    private var inFlightMirrorRefreshes: [ACPSession.ID: Task<Void, Never>] = [:]
    private var dirtyMirrorRefreshes: Set<ACPSession.ID> = []
    private var mirrorMessageSnapshots: [ACPSession.ID: [ACPMirrorMessageFingerprint]] = [:]
    // MARK: Writer-watch state (prompt stand-down when a takeover ping arrives)
    private var writerWatchTokens: [ACPSession.ID: Int32] = [:]
    private var writerWatchDebounce: [ACPSession.ID: Task<Void, Never>] = [:]
    /// Runtime-only transcript scroll memory. Kept on the manager because
    /// idle ACP sessions can be evicted on tab switches, but returning to the
    /// tab should not reset a user-paused transcript to the top of whatever
    /// render window hydrates first.
    private var transcriptScrollMemory: [ACPSession.ID: ACPTranscriptScrollMemory] = [:]
    /// Set to true by `shutdownBackgroundTasks` so any in-flight `attach`
    /// coroutine that resumes after dispose aborts at the pre-commit guard
    /// rather than registering a runner for a session whose manager is dead.
    private var isDisposed = false
    /// Pre-runner attachments keyed by session, with the attempt that owns
    /// each marker. This keeps a superseded attempt from clearing its
    /// replacement's marker when it eventually unwinds.
    private var attachingSessions: [ACPSession.ID: UUID] = [:]
    private var disposingAttachments: Set<ACPSession.ID> = []
    /// Latches a teardown cancellation until the coalesced attach waiters
    /// have observed it. `performAttach` clears `disposingAttachments` as
    /// part of its own cleanup before those waiters resume.
    private var cancelledInFlightAttachments: Set<ACPSession.ID> = []
    private var teardownCounts: [ACPSession.ID: Int] = [:] {
        willSet { projectRebindingActivity.send() }
    }
    private var teardownWaiters: [ACPSession.ID: [CheckedContinuation<Void, Never>]] = [:]
    private struct AttachingConnection {
        let connection: ACPConnection
        var remoteSessionId: String?
        var sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?

        public init(connection: ACPConnection, remoteSessionId: String? = nil, sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities? = nil) {
            self.connection = connection
            self.remoteSessionId = remoteSessionId
            self.sessionCapabilities = sessionCapabilities
        }
    }
    private struct PendingRemoteSessionResult {
        let sessionId: String
        let connection: ACPConnection
        let sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?

        public init(sessionId: String, connection: ACPConnection, sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?) {
            self.sessionId = sessionId
            self.connection = connection
            self.sessionCapabilities = sessionCapabilities
        }
    }
    private var attachingConnections: [ACPSession.ID: AttachingConnection] = [:]
    /// Sessions whose default broker namespace a recent teardown timeout
    /// flagged as potentially wedged, but whose owning attach attempt has
    /// since been deregistered without consuming the requirement. The next
    /// attach routes through the isolated namespace until one succeeds.
    private var pendingFreshBrokerNamespaces: Set<ACPSession.ID> = []
    private struct AttachmentWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        let arrivedAfterTemporaryDetach: Bool

        public init(continuation: CheckedContinuation<Bool, Never>, arrivedAfterTemporaryDetach: Bool) {
            self.continuation = continuation
            self.arrivedAfterTemporaryDetach = arrivedAfterTemporaryDetach
        }
    }
    /// Attempt identity is separate from the session ID: a replaced attempt
    /// may resume after a new one has already claimed the same chat.
    @MainActor private final class AttachmentAttempt {
        let id = UUID()
        var hookReview: ACPCodexHooksReviewCoordinator?
        var hookReviewTask: Task<String?, Never>?
        var hookReviewTaskID: UUID?
        var hookReviewGeneration = 0
        var waiters: [AttachmentWaiter] = []
        var leaseToken: String?
        var brokerRestoreBlocked = false
        var requiresFreshBrokerNamespace = false
        var brokerClient: ACPBrokerClient?
        var brokerClientStartupID: UUID?
        var isolatedBrokerStartupIDs = Set<UUID>()
        var connection: ACPConnection?
        var retiringConnection: ACPConnection?
        var connectionIsInitializedForRemoteClose = false
        var sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?
        var connectionShutdownRequested = false
        var retiringRunner: ACPSessionRunner?
        var shutdownRequestedBrokerStartupIDs = Set<UUID>()
        var shouldCloseRemoteResultOnCompletion = false
        var remoteSessionCreationsInFlight = 0
        var pendingRemoteSessionResults: [PendingRemoteSessionResult] = []
        var remoteSessionCreationWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        var remoteSessionCreationCloseError: (any Error)?
        var remoteSessionCreationCleanupScheduled = false

        public init() {}
    }
    private var attachmentAttempts: [ACPSession.ID: AttachmentAttempt] = [:]
    // Successful attachments leave attachmentAttempts; their review owner lives until teardown.
    private var hookReviewOwners: [ACPSession.ID: AttachmentAttempt] = [:]
    /// Sessions created here whose first `attach` has not returned yet:
    /// starting, though no attempt or runner exists for them so far.
    private var awaitingFirstAttach: Set<ACPSession.ID> = []

    /// Whether a session here is starting or connecting: created and not yet
    /// attached, or with an attach in flight. Persisted sessions that nothing
    /// attaches are not starting.
    package var hasStartingSession: Bool {
        !awaitingFirstAttach.isEmpty || !attachmentAttempts.isEmpty
    }

    /// Stops counting a created session as starting when nothing will attach
    /// it: removed, torn down, or its start given up before `attach`.
    package func abandonFirstAttach(of id: ACPSession.ID) {
        awaitingFirstAttach.remove(id)
    }
    /// Invalidates takeover work suspended while mirroring the final writer snapshot.
    private var takeoverAttemptIDs: [ACPSession.ID: UUID] = [:]
    /// The queue a takeover restored from the store, until its final mirror refresh: a prompt
    /// queued after it may not have reached the store when that refresh reads it.
    private var takeoverRestoredQueueIDs: [ACPSession.ID: Set<UUID>] = [:]
    /// Identifies the latest connection generation after its attach task has
    /// returned. Long-lived callbacks use this in addition to session ID so
    /// an obsolete broker/runner cannot publish into its replacement.
    private var connectionOwnerIDs: [ACPSession.ID: UUID] = [:]
    private var brokerCallbackOwnerIDs: [ACPSession.ID: UUID] = [:]
    private var pendingQueueForceSends: [ACPSession.ID: [UUID]] = [:]
    private var delegatedMessageWatchTokens: [ACPSession.ID: Int32] = [:]

    /// A runner is the only ACP state that can write a worktree. Persisted
    /// history alone must not block a checkpoint restore, while an attach in
    /// progress must block it before its runner has been registered.
    public var hasActiveCheckpointWriter: Bool {
        !runners.isEmpty || !attachingSessions.isEmpty || !v2PreviewCreations.isEmpty
            || v2PreviewOwners.contains { _ownedLeases.contains($0.key) && $0.value.owner.status != .ended }
    }

    public var isIdleForProjectRebinding: Bool {
        !isDisposed && v2PreviewOwners.isEmpty && v2PreviewCreations.isEmpty
            && attachingSessions.isEmpty && restartingConnections.isEmpty
            && autoReconnectTasks.isEmpty && disposalTasks.isEmpty
            && activeSessionDeletionCount == 0 && activeDiscoveryImportCount == 0
            && activeDiscoveryHandles.isEmpty && teardownCounts.isEmpty
            && sideQuestions.isEmpty && activeSideQuestionWorkCount == 0
            && runners.values.allSatisfy(\.isIdleForProjectRebinding)
            && sessions.values.allSatisfy {
                $0.hydrationState != .loading && $0.agentState != .spawning
                    && $0.transcript.streamingState == .idle
                    && !$0.subagents.values.contains { $0.isRunning }
                    && $0.activeBackgroundTasks.isEmpty
                    && !$0.holdsPromptsForDelegatedSelection
                    && $0.nextPromptWorkCount == 0
                    && $0.pendingQueuePersistenceCount == 0
                    && !$0.queue.contains { $0.status == .sending }
            }
    }

    public func activeCheckpointWriterLeaseCount() -> Int {
        do {
            return try ACPSessionStore(path: persistence.path).activeLeaseCount(
                now: Int64(Date().timeIntervalSince1970),
                staleAfter: Self.leaseStaleAfter
            )
        } catch {
            return hasActiveCheckpointWriter ? 1 : 0
        }
    }

    public init(worktreeId: String, worktreePath: String, owner: SessionOwnerID? = nil, store: ACPSessionStore? = nil,
         persistence: ACPSessionPersistence? = nil,
         previousManagerDisposal: Task<Void, Never>? = nil,
         instanceId: String = UUID().uuidString,
         pid: Int64 = Int64(ProcessInfo.processInfo.processIdentifier),
         hydratorPath: String? = nil,
         remoteHost: String? = nil,
         remoteSessionCoordinator: ACPRemoteSessionCoordinator? = nil,
         usesRemoteHostRegistry: Bool = true,
         onDirtyCheck: ((String) -> Bool)? = nil,
         onLiveBufferRead: ((String) -> String?)? = nil,
         onSessionTitleUpdated: ((ACPSession.ID, String) -> Void)? = nil,
         onUserPromptRecorded: ((ACPSession.ID, String) -> Void)? = nil,
         localTitlesEnabled: @escaping @MainActor () -> Bool = { false },
         experimentalACP2Enabled: @escaping @MainActor () -> Bool = { false },
         autoResumeAfterUsageLimit: @escaping @MainActor () -> Bool = { true },
         continueInterruptedSessions: @escaping @MainActor () -> Bool = { false },
         qwenTitleFallback: ACPQwenTitleFallback? = nil,
         onInputAwaiting: ((ACPSession, ACPUserInputRequest) -> Void)? = nil,
         onPlanAwaiting: ((ACPSession, ACPCursorPlanRequest) -> Void)? = nil,
         onDelegatedMessageAvailable: ((ACPSession.ID) -> Void)? = nil,
         onSuccessfulTurn: @escaping @MainActor (NextPromptCompletedTurn) -> Void = { _ in },
         onQueueChanged: ((ACPSession.ID, Bool) -> Void)? = nil,
         onTurnCompleted: ((ACPTurnCompletion) -> Void)? = nil,
         onTurnUsage: ((ACPTurnCompletion) -> Void)? = nil,
         onChildBlocked: ((ACPChildBlocker) -> Void)? = nil,
         onCheckpointCapture: (@MainActor (_ prompt: String, _ hasAttachments: Bool) async -> CheckpointID?)? = nil,
         pluginContext: (@MainActor (_ sessionID: String) async -> [String])? = nil,
         sessionReferenceContext: (@MainActor (_ referencedSessionId: String) async -> String?)? = nil,
         changeNotifier: ACPChangeNotifier? = nil,
         delegatedMessageNotifier: ACPChangeNotifier? = nil,
         setupEvaluator: ACPSetupEvaluator? = nil,
         remoteAdapterResolver: ACPRemoteAdapterResolver? = nil,
         connectionFactory: ACPConnectionFactory? = nil,
         launchSpecTransformer: ACPLaunchSpecTransformer? = nil,
         brokerServiceFactory: ACPBrokerServiceFactory? = nil,
         isolatedBrokerServiceFactory: ACPBrokerServiceFactory? = nil,
         attachmentStartupTimeout: Duration = .seconds(2),
         restartTeardownTimeout: Duration = .seconds(2),
         delegatedSelectionHoldResolver: (@MainActor (ACPSession.ID) async -> ACPDelegatedSelectionHoldDecision?)? = nil,
         delegatedReasoningRefreshTimeout: Duration = .seconds(5),
         mcpProjectContextProvider: MCPProjectContextProvider? = nil,
         builtInMCPProvider: BuiltInMCPProvider? = nil,
         frozenMCPAttachmentProvider: FrozenMCPAttachmentProvider? = nil,
         builtInMCPHello: (@MainActor (String) -> MCPRegistrationRegistry.Record?)? = nil,
         clearMCPRegistration: (@MainActor (String) -> Void)? = nil,
         onSessionEnded: (@MainActor (ACPSession.ID) -> Void)? = nil,
         builtInMCPSessionState: BuiltInMCPSessionState? = nil,
         onChipsObserved: (@MainActor (_ agentId: String, _ host: String?, _ chips: ACPChipState) -> Void)? = nil,
         ggMCPProvider: GGMCPProvider? = nil,
         ggPreambleProvider: GGPreambleProvider? = nil,
         issuePreambleProvider: IssuePreambleProvider? = nil)
    {
        precondition(store != nil || persistence != nil, "ACPSessionManager requires persistence")
        let resolvedPersistence = persistence ?? ACPSessionPersistence(path: store!.path)
        self.instanceId = instanceId
        self.pid = pid
        let resolvedOwner = owner ?? .worktree(worktreeId)
        self.worktreeId = resolvedOwner.storageKey
        self.worktreePath = worktreePath
        self.owner = resolvedOwner
        self.remoteHost = remoteHost
        self.remoteCoordinator = remoteSessionCoordinator
        self.usesRemoteHostRegistry = usesRemoteHostRegistry
        self.persistence = resolvedPersistence
        self.previousManagerDisposal = previousManagerDisposal
        self.persistenceTail = previousManagerDisposal
        self.onDirtyCheck = onDirtyCheck
        self.onLiveBufferRead = onLiveBufferRead
        self.onSessionTitleUpdated = onSessionTitleUpdated
        self.onUserPromptRecorded = onUserPromptRecorded
        self.localTitlesEnabled = localTitlesEnabled
        self.experimentalACP2Enabled = experimentalACP2Enabled
        self.autoResumeAfterUsageLimit = autoResumeAfterUsageLimit
        self.continueInterruptedSessions = continueInterruptedSessions
        self.qwenTitleFallback = qwenTitleFallback
        self.onInputAwaiting = onInputAwaiting
        self.onPlanAwaiting = onPlanAwaiting
        self.onDelegatedMessageAvailable = onDelegatedMessageAvailable
        self.onQueueChanged = onQueueChanged
        self.onSuccessfulTurn = onSuccessfulTurn
        self.onTurnCompleted = onTurnCompleted
        self.onTurnUsage = onTurnUsage
        self.onChildBlocked = onChildBlocked
        self.onCheckpointCapture = onCheckpointCapture
        self.pluginContext = pluginContext
        self.sessionReferenceContext = sessionReferenceContext
        self.mcpProjectContextProvider = mcpProjectContextProvider
        self.frozenMCPAttachmentProvider = frozenMCPAttachmentProvider
        self.launchSpecTransformer = launchSpecTransformer ?? { spec, _ in spec }
        self.builtInMCPProvider = builtInMCPProvider
        self.builtInMCPHello = builtInMCPHello
        self.clearMCPRegistration = clearMCPRegistration
        self.onSessionEnded = onSessionEnded
        self.builtInMCPSessionState = builtInMCPSessionState ?? BuiltInMCPSessionState()
        self.onChipsObserved = onChipsObserved
        self.ggMCPProvider = ggMCPProvider
        self.ggPreambleProvider = ggPreambleProvider
        self.issuePreambleProvider = issuePreambleProvider
        self.changeNotifier = changeNotifier ?? DarwinChangeNotifier(worktreeId: resolvedOwner.storageKey)
        self.delegatedMessageNotifier = delegatedMessageNotifier
            ?? DarwinChangeNotifier(worktreeId: resolvedOwner.storageKey, channel: "delegated-inbox")
        _ = hydratorPath
        self.resolvesManagedLaunchPath = setupEvaluator == nil
        self.setupEvaluator = setupEvaluator ?? { spec in
            await ShellEnvResolver.shared.waitUntilResolved()
            let checker = ACPSetupChecker(env: ACPProcessEnvironment.baseEnvironment())
            return await checker.evaluate(spec.setupCheck)
        }
        self.remoteAdapterResolver = remoteAdapterResolver ?? { host, descriptor, setupCheck in
            await ACPRemoteAdapterManagement().resolve(
                host: host,
                descriptor: descriptor,
                setupCheck: setupCheck
            )
        }
        self.injectedConnectionFactory = connectionFactory
        self.connectionFactory = connectionFactory ?? { spec, host, worktreePath in
            try Self.makeStdioConnection(
                spec: spec, host: host, worktreePath: worktreePath,
                protocolSelection: .init(experimentalV2Enabled: experimentalACP2Enabled()))
        }
        self.brokerServiceFactory = brokerServiceFactory
        self.isolatedBrokerServiceFactory = isolatedBrokerServiceFactory
        self.attachmentStartupTimeout = attachmentStartupTimeout
        self.restartTeardownTimeout = restartTeardownTimeout
        self.delegatedSelectionHoldResolver = delegatedSelectionHoldResolver
        self.delegatedReasoningRefreshTimeout = delegatedReasoningRefreshTimeout
        let initialRecent = store.flatMap { try? $0.recentSessions() } ?? []
        self.recent = initialRecent
        self.persistedRows = Dictionary(uniqueKeysWithValues: initialRecent.map { ($0.id, $0) })
        if store == nil {
            refreshRecent()
        }
        observeRemoteAuthority()
        seenTracker.ownerObserver = { [weak self] event in
            guard case let .becameUnseen(sessionId, at) = event else { return }
            self?.persistLastSeen(sessionId: sessionId, at: at)
        }
    }

    /// Ordered behind the session's row upsert: `setLastSeenAt` only updates
    /// an existing row. Best-effort, so a failure never surfaces as an error.
    private func persistLastSeen(sessionId: ACPSession.ID, at: Date) {
        let seconds = Int64(at.timeIntervalSince1970)
        enqueuePersistence { persistence in
            try? await persistence.setLastSeenAt(id: sessionId, at: seconds)
        }
    }

    /// Stores a live session. A tab may become visible before its session
    /// exists (restored tabs on relaunch), so announce visibility on arrival.
    private func installSession(_ session: ACPSession) {
        sessions[session.id] = session
        if (visibleSessionCounts[session.id] ?? 0) > 0 {
            session.nextPromptVisibilityChanged.send(true)
        }
    }

    @discardableResult
    private func enqueuePersistence(
        _ operation: @escaping @Sendable (ACPSessionPersistence) async throws -> Void
    ) -> Task<Void, Never> {
        let previous = persistenceTail
        let persistence = persistence
#if DEBUG
        let beforePersistence = beforePersistenceForTesting
#endif
        persistenceGeneration += 1
        let task = Task { @MainActor [weak self] in
            await previous?.value
#if DEBUG
            await beforePersistence?()
#endif
            guard !Task.isCancelled else { return }
            do {
                try await operation(persistence)
            } catch {
                self?.persistenceError = error.localizedDescription
            }
        }
        persistenceTail = task
        return task
    }

    private func enqueuePersistenceResult<Result: Sendable>(
        _ operation: @escaping @Sendable (ACPSessionPersistence) async throws -> Result
    ) -> Task<Result?, Never> {
        let previous = persistenceTail
        let persistence = persistence
#if DEBUG
        let beforePersistence = beforePersistenceForTesting
#endif
        persistenceGeneration += 1
        let resultTask = Task<Result?, Never> { @MainActor [weak self] in
            await previous?.value
#if DEBUG
            await beforePersistence?()
#endif
            guard !Task.isCancelled else { return nil }
            do {
                return try await operation(persistence)
            } catch {
                self?.persistenceError = error.localizedDescription
                return nil
            }
        }
        persistenceTail = Task { @MainActor in
            _ = await resultTask.value
        }
        return resultTask
    }

    public func flushPersistence() async {
        while let tail = persistenceTail {
            let generation = persistenceGeneration
            await tail.value
            if persistenceGeneration == generation { return }
        }
    }

    public func flushAllPersistence() async {
        for entry in v2PreviewOwners.values { await entry.owner.flushDisplay() }
        for runner in runners.values {
            await runner.flushPersistence()
        }
        await flushPersistence()
    }

    public func createSession(agentId: String, autoRunDefault: Bool = false) -> ACPSession {
        let id = UUID().uuidString
        return createSession(id: id, agentId: agentId, autoRunDefault: autoRunDefault)
    }

    /// `ephemeralParentID` creates a hidden `/btw` side session titled
    /// `ephemeralTitle`, kept out of `recent`.
    public func createSession(
        id: String,
        agentId: String,
        autoRunDefault: Bool = false,
        ephemeralParentID: ACPSession.ID? = nil,
        ephemeralTitle: String? = nil
    ) -> ACPSession {
        precondition(sessions[id] == nil && persistedRows[id] == nil, "ACP session id already exists")
        let now = Int64(Date().timeIntervalSince1970)
        let isEphemeral = ephemeralParentID != nil
        let row = ACPSessionRow(
            id: id, agentId: agentId, title: isEphemeral ? ephemeralTitle ?? "/btw" : "New session",
            titleSource: isEphemeral ? .manual : .placeholder,
            currentModel: nil, currentMode: nil,
            nativeSubagentsDisabled: nativeSubagentsPreference(agentId: agentId),
            sessionInstructions: sessionInstructionsProvider?(agentId),
            sessionHooks: sessionHooksProvider?(agentId),
            ephemeralParentId: ephemeralParentID,
            autoRun: isEphemeral ? false : autoRunDefault,
            createdAt: now, updatedAt: now, lastOpenedAt: now, archived: false)
        persistedRows[id] = row
        if !isEphemeral {
            recent.removeAll { $0.id == id }
            recent.insert(row, at: 0)
        }
        unsavedCreations.insert(id)
        awaitingFirstAttach.insert(id)
        if !isEphemeral { startsOnCuratedModel.insert(id) }
        markSaved(id, once: enqueuePersistenceResult { persistence -> Bool in
            try await persistence.upsertSession(row, preserveBrokerState: true)
            return true
        })
        let session = ACPSession(
            id: id, agentId: agentId, worktreeId: worktreeId,
            title: row.title, owner: owner, titleSource: row.titleSource, origin: row.origin,
            hydrationState: .ready)
        session.autoRunEnabled = row.autoRun
        session.readOnlyRestricted = isEphemeral
        installSession(session)
        return session
    }

    /// A non-nil `ephemeralTitle` creates the hidden `/btw` side session of
    /// the source instead of a regular fork: kept out of `recent`, auto-run
    /// off, and tolerant of the source's unpersisted streaming tail.
    public func createFork(
        sourceSessionID: ACPSession.ID,
        boundary: ACPForkMessageBoundary,
        targetAgentID: String,
        autoRunDefault: Bool,
        ephemeralTitle: String? = nil
    ) async throws -> ACPSession {
        guard legacyRuntimeAllowed(sourceSessionID) else { throw ACPV2PreviewManagerError.viewOnly }
        let isEphemeral = ephemeralTitle != nil
        guard let source = sessions[sourceSessionID], source.hydrationState == .ready else {
            throw ACPSessionForkCreationError.sourceUnavailable
        }
        source.nextPromptWorkCount += 1
        defer { source.nextPromptWorkCount -= 1 }
        let reportedForkPoint = source.forkPoint
        let sourceCanForkNatively = await attachDetachedForkSourceIfNeeded(
            source,
            boundary: boundary,
            targetAgentID: targetAgentID,
            isEphemeral: isEphemeral
        )
        let acquiredSnapshotLease: Bool
        if !_ownedLeases.contains(sourceSessionID) {
            guard await acquireWriterLease(sessionId: sourceSessionID) else {
                throw ACPSessionForkCreationError.sourceReadOnly
            }
            acquiredSnapshotLease = true
        } else {
            guard await confirmedWriterLease(for: sourceSessionID) else {
                throw ACPSessionForkCreationError.sourceReadOnly
            }
            acquiredSnapshotLease = false
        }

        let result: Result<ACPSession, Error>
        do {
            await awaitBackfill(id: sourceSessionID)
            await flushAllPersistence()
            let storedMessages = try await persistence.loadMessages(sessionId: sourceSessionID)
            // Rows a source imported as a transcript, itself or through the
            // native forks before it, were never in its agent's own history.
            let remoteHistoryStart = source.forkRecord?.remoteHistoryStart ?? 0
            let snapshot = try ACPSessionForkSnapshotResolver.resolve(
                boundary: boundary,
                liveMessages: source.transcript.messages,
                storedMessages: storedMessages,
                allowsUnpersistedTail: isEphemeral,
                remoteHistoryStart: remoteHistoryStart
            )
            let boundaryIsRemoteHead = snapshot.sourceBoundarySequence == storedMessages.last?.seq
            let sourceContextDeliveryPending = source.forkRecord?.mechanism == .transcriptTransfer
                && source.forkRecord?.contextDeliveryPending == true
            // A failed attach forgets what the agent reported before it; the
            // import of a targeted fork still saves why.
            let forkPointCapability = sourceCanForkNatively ? source.forkPoint : source.forkPoint ?? reportedForkPoint
            // A cursor the agent announced cuts where the turn ends without
            // a `forkPoint` target, and is preferred to one.
            let forkCursor = snapshot.forkPointTarget == nil ? nil : source.forkCursor(after: boundary)
            let policyCandidate = sourceContextDeliveryPending
                ? ACPSessionForkCandidate.transcript
                : ACPSessionForkCandidatePolicy.candidate(
                    sourceAgentID: source.agentId,
                    targetAgentID: targetAgentID,
                    boundaryIsRemoteHead: boundaryIsRemoteHead,
                    sourceRemoteSessionID: source.remoteSessionId,
                    forkCapability: source.sessionCapabilities?.supportsFork,
                    forkPoint: forkPointCapability,
                    historicalTarget: snapshot.forkPointTarget,
                    hasForkCursor: forkCursor != nil
                )
            // A detached source that couldn't be attached is imported; a
            // targeted fork saves why it wasn't forked at its message.
            let candidate = sourceCanForkNatively ? policyCandidate : .transcript
            var forkPoint: ACPSessionForkPoint? = if case .nativeAtMessage(let target) = policyCandidate {
                if let forkCursor {
                    ACPSessionForkPoint.cursor(forkCursor.cursorId, target: target)
                } else if let capability = forkPointCapability {
                    ACPSessionForkPoint(target: target, boundary: capability.boundary)
                } else {
                    nil
                }
            } else {
                nil
            }
            if candidate == .transcript { forkPoint?.outcome = .unmatched(.unavailable) }

            let targetID = UUID().uuidString
            let now = Int64(Date().timeIntervalSince1970)
            // A native fork's history carries the agent's own message ids.
            let copiedMessages = try snapshot.copiedMessages(
                targetSessionID: targetID,
                createdAt: now,
                keepsProviderMessageIDs: candidate != .transcript
            )
            // A same-agent fork keeps the instructions its source runs with;
            // another agent starts from its own configured instructions.
            let targetInstructions = targetAgentID == source.agentId
                ? await capturedSessionInstructions(sessionId: sourceSessionID)
                : sessionInstructionsProvider?(targetAgentID)
            let targetHooks = targetAgentID == source.agentId
                ? await capturedSessionHooks(sessionId: sourceSessionID)
                : sessionHooksProvider?(targetAgentID)
            let targetTitle = ephemeralTitle ?? (source.title == "New session"
                ? "New session (fork)"
                : "\(source.title) (fork)")
            let targetRow = ACPSessionRow(
                id: targetID,
                agentId: targetAgentID,
                title: targetTitle,
                titleSource: isEphemeral ? .manual : .generated,
                currentModel: nil,
                currentMode: nil,
                nativeSubagentsDisabled: nativeSubagentsPreference(agentId: targetAgentID),
                sessionInstructions: targetInstructions,
                sessionHooks: targetHooks,
                // Seed the fork's composer suggestions only when the target
                // agent is the SAME agent: its attach would re-advertise the
                // identical list. A cross-agent fork gets nothing — the
                // source agent's commands wouldn't exist on the new agent,
                // and a persisted non-empty list would keep them offered
                // until that agent broadcasts its own.
                promptSuggestions: targetAgentID == source.agentId && !source.promptSuggestions.isEmpty
                    ? source.promptSuggestions
                    : nil,
                ephemeralParentId: isEphemeral ? sourceSessionID : nil,
                autoRun: isEphemeral ? false : autoRunDefault,
                createdAt: now,
                updatedAt: now,
                lastOpenedAt: now,
                archived: false
            )
            let forkRecord = ACPSessionForkRecord(
                targetSessionID: targetID,
                sourceSessionID: sourceSessionID,
                sourceAgentID: source.agentId,
                sourceBoundarySequence: snapshot.sourceBoundarySequence,
                inheritedMessageCount: copiedMessages.count,
                phase: candidate == .transcript ? .ready : .negotiatingNative,
                mechanism: candidate == .transcript ? .transcriptTransfer : nil,
                contextDeliveryPending: candidate == .transcript,
                via: isEphemeral ? .btw : nil,
                forkPoint: forkPoint,
                // A native fork's agent history starts where its source's
                // does. The rows before that start are inherited conversation
                // rows, which the snapshot copies one for one.
                nativeRemoteHistoryStart: candidate == .transcript || remoteHistoryStart == 0
                    ? nil
                    : min(remoteHistoryStart, copiedMessages.count)
            )

            // The adapters start a fork mostly on their defaults, not on its
            // source's settings (though `session/options` previews the
            // source's; Claude 0.117.1+ keeps only the permission mode), so a
            // same-agent fork asks for the source's values.
            let forkConfigOptions = targetAgentID == source.agentId
                && source.sessionCapabilities?.supportsOptions == true
                ? ACPInitialConfigOption.entries(
                    model: nil,
                    values: source.configOptionValuesForPersistence(),
                    preview: source.availableConfigOptions)
                : []
            try await persistence.createFork(
                session: targetRow,
                messages: copiedMessages,
                record: forkRecord,
                initialConfigOptions: forkConfigOptions
            )

            let target = ACPSession(
                id: targetRow.id,
                agentId: targetRow.agentId,
                worktreeId: worktreeId,
                title: targetRow.title,
                owner: owner,
                titleSource: targetRow.titleSource,
                origin: targetRow.origin,
                createdAt: Date(timeIntervalSince1970: TimeInterval(targetRow.createdAt)),
                hydrationState: .ready
            )
            target.autoRunEnabled = targetRow.autoRun
            target.readOnlyRestricted = isEphemeral
            target.forkRecord = forkRecord
            // Same-agent forks start with the source's command/skill list
            // (carried on the persisted row); pills render before the attach
            // re-advertises the identical list. Cross-agent forks seed
            // nothing — see the targetRow comment above.
            if let suggestions = targetRow.promptSuggestions {
                target.promptSuggestions = suggestions
            }
            for message in copiedMessages {
                target.transcript.appendMessage(try ACPMessageCodec.decode(
                    kind: message.kind,
                    payload: message.payload
                ))
            }
            installSession(target)
            persistedRows[targetID] = targetRow
            if !isEphemeral {
                recent.removeAll { $0.id == targetID }
                recent.insert(targetRow, at: 0)
            }
            result = .success(target)
        } catch {
            result = .failure(error)
        }
        if acquiredSnapshotLease {
            await releaseWriterLease(sessionId: sourceSessionID)
        }
        return try result.get()
    }

    /// Only the source runner's native-fork barrier proves a source idle and
    /// persisted, and a detached source (one whose tab hasn't attached since a
    /// relaunch, say) may still be running in its broker. Such a source is
    /// attached the way opening its tab attaches it, and stays attached, unless
    /// the fork can't be native anyway. False when it was attached but can't
    /// fork natively: the attach failed or didn't settle in time, another
    /// instance holds the source, or its agent no longer had the session.
    private func attachDetachedForkSourceIfNeeded(
        _ source: ACPSession,
        boundary: ACPForkMessageBoundary,
        targetAgentID: String,
        isEphemeral: Bool
    ) async -> Bool {
        let id = source.id
        guard runners[id] == nil || source.agentState != .ready,
              await detachedForkSourceMayForkNatively(
                  source,
                  boundary: boundary,
                  targetAgentID: targetAgentID,
                  isEphemeral: isEphemeral
              )
        else { return true }
        let remoteSessionID = source.remoteSessionId
        // The attach isn't cancelled on timeout: it settles as an opened tab's would.
        let settled = await Self.raceWithTimeout({ [weak self] in
            await self?.attach(to: id, freshlyCreated: false)
        }, timeout: forkSourceAttachWait)
        // An agent that lost the session gets a fresh one, which only has the
        // transcript the attach sends it to recover.
        return settled
            && sessions[id] === source
            && runners[id] != nil
            && source.agentState == .ready
            && source.remoteSessionId == remoteSessionID
            && source.contextRecoveryStatus == nil
    }

    /// Whether a detached source's fork could be native, judged from what its
    /// agent last reported: an agent not attached since launch might fork.
    private func detachedForkSourceMayForkNatively(
        _ source: ACPSession,
        boundary: ACPForkMessageBoundary,
        targetAgentID: String,
        isEphemeral: Bool
    ) async -> Bool {
        if source.forkRecord?.mechanism == .transcriptTransfer, source.forkRecord?.contextDeliveryPending == true {
            return false
        }
        // Announced fork cursors serve a targeted fork as well as `forkPoint`.
        let supportsForkPoint = source.sessionCapabilities == nil ? nil
            : source.forkPoint != nil || source.forkCursor(after: boundary) != nil
        func mayForkNatively(boundaryIsRemoteHead: Bool, hasHistoricalTarget: Bool) -> Bool {
            ACPSessionForkCandidatePolicy.mayForkNatively(
                sourceAgentID: source.agentId,
                targetAgentID: targetAgentID,
                boundaryIsRemoteHead: boundaryIsRemoteHead,
                sourceRemoteSessionID: source.remoteSessionId,
                forkCapability: source.sessionCapabilities?.supportsFork,
                supportsForkPoint: supportsForkPoint,
                hasHistoricalTarget: hasHistoricalTarget
            )
        }
        // Rule out what needs no transcript read first.
        guard mayForkNatively(boundaryIsRemoteHead: true, hasHistoricalTarget: true) else { return false }
        await awaitBackfill(id: source.id)
        guard let storedMessages = try? await persistence.loadMessages(sessionId: source.id),
              let snapshot = try? ACPSessionForkSnapshotResolver.resolve(
                  boundary: boundary,
                  liveMessages: source.transcript.messages,
                  storedMessages: storedMessages,
                  allowsUnpersistedTail: isEphemeral,
                  remoteHistoryStart: source.forkRecord?.remoteHistoryStart ?? 0
              )
        else { return false }
        return mayForkNatively(
            boundaryIsRemoteHead: snapshot.sourceBoundarySequence == storedMessages.last?.seq,
            hasHistoricalTarget: snapshot.forkPointTarget != nil
        )
    }

    /// Queues a durable context transfer before optionally archiving the fork.
    public func mergeForkBack(id: ACPSession.ID, archive: Bool) async throws -> ACPSession.ID {
        guard !isDisposed, let session = sessions[id],
              session.hydrationState == .ready, let fork = session.forkRecord,
              fork.phase == .ready, fork.sourceSessionID != id else {
            throw ACPSessionForkMergeError.forkUnavailable
        }
        guard mergingForks.insert(id).inserted else { throw ACPSessionForkMergeError.forkBusy }
        defer { mergingForks.remove(id) }
        session.nextPromptWorkCount += 1
        defer { session.nextPromptWorkCount -= 1 }
        let hadForkLease = _ownedLeases.contains(id)
        guard await acquireWriterLease(sessionId: id) else {
            throw ACPSessionForkMergeError.forkUnavailable
        }
        startHeartbeat(sessionId: id)
        do {
            guard await confirmedWriterLease(for: id) else {
                throw ACPSessionForkMergeError.forkUnavailable
            }
            let sourceID = try await mergeOwnedForkBack(session: session, fork: fork, archive: archive)
            if !hadForkLease { await releaseWriterLease(sessionId: id) }
            return sourceID
        } catch {
            if !hadForkLease { await releaseWriterLease(sessionId: id) }
            throw error
        }
    }

    private func mergeOwnedForkBack(
        session: ACPSession, fork: ACPSessionForkRecord, archive: Bool
    ) async throws -> ACPSession.ID {
        let id = session.id
        await awaitBackfill(id: id)
        await flushAllPersistence()
        guard session.transcript.streamingState == .idle, session.queue.isEmpty,
              session.agentState != .spawning else { throw ACPSessionForkMergeError.forkBusy }
        guard sessions[id] === session, !isMirror(sessionId: id),
              let forkRow = try await persistence.loadSession(id: id), !forkRow.archived else {
            throw ACPSessionForkMergeError.forkUnavailable
        }
        guard ACPSessionForkMergeContext.prompt(fork: fork, messages: session.transcript.messages) != nil else {
            throw ACPSessionForkMergeError.noConversation
        }
        let messageCount = session.transcript.messages.count
        let deliveryIdentity = try ACPSessionForkMergeContext.deliveryIdentity(fork: fork, messages: session.transcript.messages)
        let sourceID = fork.sourceSessionID
        guard let sourceRow = try await persistence.loadSession(id: sourceID), !sourceRow.archived else {
            throw ACPSessionForkMergeError.sourceUnavailable
        }
        persistedRows[sourceID] = sourceRow
        guard let source = placeholderSession(id: sourceID) else { throw ACPSessionForkMergeError.sourceUnavailable }
        await hydrateIfNeeded(id: sourceID)
        guard source.hydrationState == .ready, !source.readOnlyRestricted else {
            throw ACPSessionForkMergeError.sourceReadOnly
        }
        let canExpand = effectiveRemoteHost() == nil
            && source.builtInMCPRegistration == .registered
            && source.mcpAttachmentSummary?.statuses.contains {
                $0.id == BuiltInAlasMCP.statusId && $0.disposition == .requested
            } == true
        guard let prompt = ACPSessionForkMergeContext.prompt(
            fork: fork, messages: session.transcript.messages, canExpand: canExpand
        ) else { throw ACPSessionForkMergeError.sourceReadUnavailable }
        let hadLease = _ownedLeases.contains(sourceID)
        guard await acquireWriterLease(sessionId: sourceID) else {
            throw ACPSessionForkMergeError.sourceReadOnly
        }
        startHeartbeat(sessionId: sourceID)
        guard await confirmedWriterLease(for: sourceID) else {
            if !hadLease { await releaseWriterLease(sessionId: sourceID) }
            throw ACPSessionForkMergeError.sourceReadOnly
        }
        guard await confirmedWriterLease(for: id) else {
            if !hadLease { await releaseWriterLease(sessionId: sourceID) }
            throw ACPSessionForkMergeError.forkUnavailable
        }
        guard sessions[id] === session, session.transcript.streamingState == .idle,
              session.queue.isEmpty, session.transcript.messages.count == messageCount else {
            if !hadLease { await releaseWriterLease(sessionId: sourceID) }
            throw ACPSessionForkMergeError.forkBusy
        }
        let accepted = await enqueueDelegatedPrompt(
            text: prompt,
            source: .init(sessionId: id, messageId: deliveryIdentity),
            into: sourceID,
            requiringWriter: true
        )
        if !hadLease { await releaseWriterLease(sessionId: sourceID) }
        guard accepted else { throw ACPSessionForkMergeError.deliveryFailed }
        if archive {
            // A turn started while delivery was suspended must keep its tab and runner.
            guard sessions[id] === session, session.transcript.streamingState == .idle,
                  session.queue.isEmpty, session.transcript.messages.count == messageCount else {
                throw ACPSessionForkMergeError.forkBusy
            }
            guard await confirmedWriterLease(for: id), let fence = leaseFence(sessionId: id) else {
                throw ACPSessionForkMergeError.archiveFailed
            }
            guard sessions[id] === session, session.transcript.streamingState == .idle,
                  session.queue.isEmpty, session.transcript.messages.count == messageCount else {
                throw ACPSessionForkMergeError.forkBusy
            }
            // Subsequent session writes must carry the archive flag too.
            if var row = persistedRows[id] {
                row.archived = true
                persistedRows[id] = row
            }
            let archived = await enqueuePersistenceResult { persistence in
                try await persistence.setArchived(id: id, archived: true, fence: fence)
            }.value == true
            if !archived, var row = persistedRows[id] {
                row.archived = false
                persistedRows[id] = row
                replaceRecentRow(row)
            }
            if archived { recent.removeAll { $0.id == id } }
            guard archived else { throw ACPSessionForkMergeError.archiveFailed }
        }
        return sourceID
    }

    /// Opens an empty side-question card on `parentID`, replacing its current
    /// side question; the question is asked from the card.
    public func composeSideQuestion(parentID: ACPSession.ID) async {
        await replaceSideQuestion(parentID: parentID, with: ACPSideQuestion(question: ""))
    }

    /// Asks `question` in a hidden side session forked from `parentID` at its
    /// last answer, replacing the parent's current side question. The entry
    /// is registered before any await, so a dismissal or a newer question
    /// during creation makes this call discard its side session. `id` names
    /// the question for a later scoped dismissal.
    @discardableResult
    public func startSideQuestion(parentID: ACPSession.ID, question: String, id: UUID = UUID()) async throws -> ACPSession {
        guard legacyRuntimeAllowed(parentID) else { throw ACPV2PreviewManagerError.viewOnly }
        activeSideQuestionWorkCount += 1
        defer { activeSideQuestionWorkCount -= 1 }
        let entry = ACPSideQuestion(id: id, question: question)
        await replaceSideQuestion(parentID: parentID, with: entry)
        let side: ACPSession
        do {
            guard let parent = sessions[parentID], parent.hydrationState == .ready else {
                throw ACPSessionForkCreationError.sourceUnavailable
            }
            let title = ACPSideQuestionBoundaryPolicy.title(for: question)
            if let boundary = ACPSideQuestionBoundaryPolicy.boundary(
                messages: parent.transcript.messages,
                isTurnActive: parent.transcript.streamingState != .idle
            ) {
                side = try await createFork(
                    sourceSessionID: parentID,
                    boundary: boundary,
                    targetAgentID: parent.agentId,
                    autoRunDefault: false,
                    ephemeralTitle: title
                )
            } else {
                side = createSession(
                    id: UUID().uuidString,
                    agentId: parent.agentId,
                    ephemeralParentID: parentID,
                    ephemeralTitle: title
                )
            }
        } catch {
            failSideQuestion(entry, parentID: parentID, error: error)
            throw error
        }
        guard sideQuestions[parentID]?.id == entry.id else {
            await discardSideSession(id: side.id)
            return side
        }
        sideQuestions[parentID]?.sessionID = side.id
        await attach(to: side.id, freshlyCreated: true)
        guard sideQuestions[parentID]?.id == entry.id else { return side }
        // Attach enters the read-only mode before it marks the session ready;
        // a failed attach would otherwise queue the question for a later one.
        guard side.agentState == .ready, await enterSideSessionMode(side) else {
            // A failed attach says why; only a live session refused the mode.
            let error = if case .failed(let reason) = side.agentState {
                ACPSideQuestionError.attachFailed(reason)
            } else {
                ACPSideQuestionError.unsafeMode
            }
            await discardSideSession(id: side.id)
            failSideQuestion(entry, parentID: parentID, error: error)
            throw error
        }
        guard sideQuestions[parentID]?.id == entry.id else { return side }
        guard submit(sessionId: side.id, text: question, attachments: [], intent: .auto, onCompleted: { _ in }) else {
            await discardSideSession(id: side.id)
            failSideQuestion(entry, parentID: parentID, error: ACPSideQuestionError.notAccepted)
            throw ACPSideQuestionError.notAccepted
        }
        sideQuestions[parentID]?.isSubmitted = true
        return side
    }

    /// Enters a read-only mode where the agent offers one. Only agents whose
    /// read-only mode Alas relies on fail without it; the rest ask anyway,
    /// and the card says read-only isn't guaranteed.
    private func enterSideSessionMode(_ side: ACPSession) async -> Bool {
        await enterReadOnlyMode(side) || !ACPSideQuestionSupportPolicy.enforcesReadOnly(agentId: side.agentId)
    }

    /// Moves a side session out of modes that run tool calls without asking,
    /// through whichever source backs its mode chip, and waits for the agent
    /// to accept. False when the session would stay in such a mode.
    func enterReadOnlyMode(_ side: ACPSession) async -> Bool {
        // Supported agents always advertise modes once attached; none means
        // the attach failed or the mode can't be checked.
        guard let mode = side.chipState.mode else { return false }
        guard let target = ACPSideQuestionModePolicy.preferredModeID(
            options: mode.options,
            currentID: mode.currentId
        ) else {
            return ACPSideQuestionModePolicy.allows(options: mode.options, currentID: mode.currentId)
        }
        guard let runner = runners[side.id] else { return false }
        let remoteID = side.remoteSessionId ?? side.id
        do {
            switch mode.source {
            case .mode:
                try await runner.connection.setMode(sessionId: remoteID, modeId: target)
                guard runners[side.id] === runner, sessions[side.id] === side else { return false }
                side.currentMode = target
            case .configOption(let configID):
                let echoed = try await runner.connection.setConfigOption(
                    sessionId: remoteID,
                    configId: configID,
                    value: .string(target)
                )
                guard runners[side.id] === runner, sessions[side.id] === side else { return false }
                guard ACPSideQuestionModePolicy.acceptsEcho(echoed, configID: configID, target: target) else {
                    return false
                }
                if !echoed.isEmpty {
                    side.availableConfigOptions = echoed
                } else if let index = side.availableConfigOptions.firstIndex(where: { $0.id == configID }) {
                    let option = side.availableConfigOptions[index]
                    side.availableConfigOptions[index] = option.withCurrentValue(.string(target))
                }
            case .model:
                return false
            }
        } catch {
            return false
        }
        return true
    }

    /// Installs `entry` as the parent's side question, then discards the one
    /// it replaces. Installing first lets the latest command win even while
    /// the old session's teardown is still awaited.
    public func replaceSideQuestion(parentID: ACPSession.ID, with entry: ACPSideQuestion) async {
        activeSideQuestionWorkCount += 1
        defer { activeSideQuestionWorkCount -= 1 }
        if let previous = sideQuestions.updateValue(entry, forKey: parentID)?.sessionID {
            await discardSideSession(id: previous)
        }
    }

    /// Keeps a failed question's entry, with its error and without a session.
    private func failSideQuestion(_ entry: ACPSideQuestion, parentID: ACPSession.ID, error: Error) {
        guard sideQuestions[parentID]?.id == entry.id else { return }
        sideQuestions[parentID]?.sessionID = nil
        sideQuestions[parentID]?.error = error.localizedDescription
    }

    /// Closes the parent's side session and deletes it with its transcript.
    /// With `id`, only while that question is the open one, even mid-creation.
    public func dismissSideQuestion(parentID: ACPSession.ID, id: UUID? = nil) async {
        activeSideQuestionWorkCount += 1
        defer { activeSideQuestionWorkCount -= 1 }
        if let id, sideQuestions[parentID]?.id != id { return }
        guard let entry = sideQuestions.removeValue(forKey: parentID),
              let sideID = entry.sessionID
        else { return }
        await discardSideSession(id: sideID)
    }

    /// SSH dismissal keeps a durable cleanup reservation until both the
    /// native process and its replica are deleted. Failed teardown retires
    /// the local runner without erasing the identity needed by a cold purge.
    func discardSideSession(id: ACPSession.ID) async {
        if effectiveRemoteHost() != nil {
            await flushPersistence()
            do {
                _ = try await persistence.markEphemeralCleanupPending(id: id)
            } catch {
                persistenceError = error.localizedDescription
            }
            do {
                try await disposeSession(id: id)
                if let row = try await persistence.loadSession(id: id),
                   try await cleanupRemoteOrphan(row) {
                    forgetSession(id: id)
                }
            } catch {
                persistenceError = error.localizedDescription
            }
            return
        }
        do {
            try await deletePersistedSession(id: id)
        } catch {
            await detach(sessionId: id)
            try? await persistence.deleteSession(id: id)
            forgetSession(id: id)
        }
    }

    /// Keeps the parent's side session as a regular forked session, listed in
    /// history. Returns nil unless its question was sent and the side
    /// question is still current once the promotion is stored, so a second
    /// Keep, a dismissal, or a newer question in the meantime wins.
    public func promoteSideQuestion(parentID: ACPSession.ID) async throws -> ACPSession? {
        activeSideQuestionWorkCount += 1
        defer { activeSideQuestionWorkCount -= 1 }
        guard let entry = sideQuestions[parentID], entry.isSubmitted, !entry.isPromoting,
              let sideID = entry.sessionID, let side = sessions[sideID]
        else { return nil }
        sideQuestions[parentID]?.isPromoting = true
        await flushPersistence()
        let promoted: Bool
        do {
            promoted = try await persistence.promoteEphemeralSession(id: sideID)
        } catch {
            // Let the user retry Keep.
            if sideQuestions[parentID]?.id == entry.id {
                sideQuestions[parentID]?.isPromoting = false
            }
            throw error
        }
        guard promoted, sideQuestions[parentID]?.id == entry.id, sessions[sideID] === side else {
            return nil
        }
        sideQuestions[parentID] = nil
        // Auto-run stays off; the session keeps running without the bypass
        // flag until its next launch.
        side.readOnlyRestricted = false
        if var row = persistedRows[sideID] {
            row.ephemeralParentId = nil
            persistedRows[sideID] = row
            recent.removeAll { $0.id == sideID }
            recent.insert(row, at: 0)
        }
        return side
    }

    /// Returns a cached session or a `.loading` placeholder. Cache hits
    /// are O(1); cache misses do a single indexed `loadSession` query
    /// against SQLite so we don't insert orphan loading entries for
    /// typo'd ids. The heavy work (loading every message, decoding,
    /// reading the queue + draft) is deferred to `hydrateIfNeeded`.
    public func placeholderSession(id: ACPSession.ID) -> ACPSession? {
        if let s = sessions[id] { return s }
        guard let row = persistedRows[id] else {
            loadPersistedRowIfNeeded(id: id)
            return nil
        }
        let session = ACPSession(
            id: row.id, agentId: row.agentId, worktreeId: worktreeId,
            title: row.title, runtimeKind: row.runtimeKind, owner: owner, titleSource: row.titleSource, origin: row.origin,
            hydrationState: .loading,
            restoredFromPersistence: true)
        session.remoteSessionId = row.remoteSessionId
        session.goalDraft = editedGoalDrafts[id] ?? row.goalDraft
        session.continuesInterruptedTurns = { [weak self] in self?.continueInterruptedSessions() ?? false }
        if let memory = transcriptScrollMemory[id] {
            session.followsTranscriptTail = memory.followsTail
        }
        if let handoff = draftFlushHandoffs[id] {
            session.replaceComposerDraft(handoff.draft)
        }
        installSession(session)
        return session
    }

    public func isKnownMissingSession(id: ACPSession.ID) -> Bool {
        missingPersistedSessionIds.contains(id)
    }

    private func loadPersistedRowIfNeeded(id: ACPSession.ID) {
        guard rowLoadTasks[id] == nil else { return }
        let persistence = persistence
        let previousManagerDisposal = previousManagerDisposal
        rowLoadTasks[id] = Task { @MainActor [weak self] in
            defer { self?.rowLoadTasks[id] = nil }
            await previousManagerDisposal?.value
            do {
                guard let row = try await persistence.loadSession(id: id) else {
                    self?.missingPersistedSessionIds.insert(id)
                    return
                }
                self?.persistedRows[id] = row
                self?.missingPersistedSessionIds.remove(id)
            } catch {
                self?.persistenceError = error.localizedDescription
            }
        }
    }

    /// The stored row already loaded for `id`, without touching the store.
    public func cachedPersistedSessionRow(id: ACPSession.ID) -> ACPSessionRow? {
        persistedRows[id]
    }

    /// Loads one row for an explicit open request. Unlike `sessionRows`, this
    /// covers rows outside the lazy recent-session cache before a tab title is
    /// chosen.
    public func persistedSessionRow(id: ACPSession.ID) async -> ACPSessionRow? {
        do {
            return try await storedSessionRow(id: id)
        } catch {
            persistenceError = error.localizedDescription
            return nil
        }
    }

    /// Like `persistedSessionRow`, but a failed read throws instead of
    /// looking like a session that does not exist.
    public func storedSessionRow(id: ACPSession.ID) async throws -> ACPSessionRow? {
        await previousManagerDisposal?.value
        if let row = persistedRows[id] { return row }
        guard let row = try await persistence.loadSession(id: id) else { return nil }
        persistedRows[id] = row
        missingPersistedSessionIds.remove(id)
        return row
    }

    /// Awaits any in-flight background backfill of older transcript messages
    /// for `id`. After `hydrateIfNeeded` returns, only the tail window has
    /// been applied to the transcript so the UI can paint immediately; the
    /// rest is prepended on a separate task. Production callers rarely need
    /// to wait for it (the UI is happy with the tail), but tests use this to
    /// observe the fully-materialised transcript.
    public func awaitBackfill(id: ACPSession.ID) async {
        while let task = inFlightBackfills[id] {
            await task.value
        }
    }

    /// Drives a session from `.loading` to `.ready` (or `.failed`). Safe to
    /// call multiple times concurrently — duplicate callers await the same
    /// in-flight task. No-op when the session is already `.ready` or
    /// `.failed`.
    public func hydrateIfNeeded(id: ACPSession.ID) async {
        await previousManagerDisposal?.value
        guard let session = sessions[id] else { return }
        guard session.hydrationState == .loading else { return }
        if session.runtimeKind != .v1 { await hydrateV2Preview(session)
        return }
        if let existing = inFlightHydrations[id] {
            await existing.value
            // The in-flight task captured an earlier session instance; if
            // it was closed + reopened while we awaited, the new placeholder
            // (still `.loading`) needs its own hydration pass. Recurse once
            // so the visible session reaches `.ready`. The guards at the
            // top prevent runaway recursion — they'll see the just-applied
            // `.ready` from a happy-path completion and exit. The task body
            // clears `inFlightHydrations[id]` before returning, so the
            // recursive call won't re-await the completed task.
            await hydrateIfNeeded(id: id)
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runHydration(id: id, session: session)
            // Clear the map from inside the task body so any waiter that
            // resumes from `await existing.value` observes a clean slate
            // and can spawn a fresh hydration for a reopened placeholder
            // rather than re-awaiting this completed task.
            self.inFlightHydrations[id] = nil
        }
        inFlightHydrations[id] = task
        await task.value
    }

    private func runHydration(id: ACPSession.ID, session: ACPSession) async {
        do {
            let result = try await persistence.hydrate(sessionId: id)
            // Drop the result if the captured session was closed (or closed
            // and reopened — the cached entry now points to a different
            // ACPSession instance) while we awaited. The fresh placeholder
            // will be hydrated by the recursive call in `hydrateIfNeeded`.
            guard sessions[id] === session else { return }
            applyHydration(result, to: session)
        } catch {
            guard sessions[id] === session else { return }
            session.hydrationState = .failed(error.localizedDescription)
        }
    }

    private func applyHydration(_ result: HydrationResult, to session: ACPSession) {
        session.goalDraft = editedGoalDrafts[session.id] ?? result.row.goalDraft
        persistedRows[result.row.id] = result.row
        for row in result.recent {
            persistedRows[row.id] = row
        }
        // Tail-first hydration: a long transcript would otherwise force an
        // O(N) main-actor pass to wrap every wire message in `StreamingText`
        // (a `@MainActor` class) before the first paint can land, freezing
        // the UI on every tab switch into a session with hundreds of stored
        // messages. We instead apply only the messages SwiftUI will draw on
        // first paint — the tail window — and prepend the rest from a
        // background task once the tab has painted.
        //
        // The visible window is intentionally placed at index 0 of the
        // initial array (rather than the natural `count - tailWindow`
        // offset) so the tail array IS the visible window. When backfill
        // later prepends the older entries, `visibleHead` is shifted by
        // the prepended count so the same tail messages stay on screen
        // without a layout jump.
        let messages = result.messages
        let tailStart = replaceTranscriptWithTail(messages, in: session, markCompletedBoundary: true)
        applyRememberedTranscriptScrollWindow(to: session, messageIndexOffset: tailStart)
        Self.restoreSubagents(from: result, in: session)
        session.deliveredQueuedPromptIDs = result.deliveredQueuedPromptIDs
        session.directTurnInFlight = result.row.directTurnInFlight
        let queueChangedAtRestore = session.restoreQueue(
            result.queue,
            markLegacySendingUncertain: true,
            persistedUsageLimit: result.row.usageLimit
        )
        if queueChangedAtRestore {
            persistQueue(for: session)
        }
        // The composer is rendered (and focused) the moment the placeholder
        // appears, so the user can start typing before hydration finishes.
        // Only restore the draft when the live composer is still pristine
        // (revision == 0); an intentional clear still bumps the revision, so
        // it's distinguishable from "never edited" even though both leave
        // `composerDraft.isEmpty == true`.
        if session.composerDraftRevision == 0 {
            if let handoff = draftFlushHandoffs[session.id] {
                session.replaceComposerDraft(handoff.draft)
            } else if let draft = result.draft {
                session.replaceComposerDraft(draft)
                if result.draftAwaitsAgentReply {
                    clearRestoredSubmittedDraftOnAgentReply(in: session)
                }
            }
        }
        session.currentModel = result.row.currentModel
        session.currentMode = result.row.currentMode
        session.forkRecord = result.forkRecord
        if session.remoteSessionId == nil || session.remoteSessionId == result.row.remoteSessionId {
            session.remoteSessionId = result.row.remoteSessionId
        }
        let forkContextPending = result.forkRecord?.phase == .ready
            && result.forkRecord?.mechanism == .transcriptTransfer
            && result.forkRecord?.contextDeliveryPending == true
        if result.row.contextRecoveryPending, !forkContextPending {
            // Compute `canSendTranscript` against the FULL wire list rather
            // than `session.hasConversationTranscript`. Tail-first hydration
            // leaves only the last 30 messages in the in-memory transcript
            // when this runs, so a long session whose tail is all tool
            // calls / file edits would look conversation-less here and
            // permanently disable the "Send transcript" action — the
            // warning is set once and never recomputed after backfill.
            let canSendTranscript = Self.wireMessagesHaveConversation(result.wireMessages)
            if canSendTranscript {
                session.contextRestoreWarning = .init(
                    message: "Agent context could not be restored.",
                    canSendTranscript: true
                )
                session.contextRecoveryStatus = .sendingTranscript
            } else if isWriter(for: session.id) {
                // Hydration may finish after attach deferred recovery cleanup.
                persistContextRecoveryPending(sessionId: session.id, pending: false)
            }
        }
        session.pendingMCPPreamble = result.row.mcpPreamblePending
        session.mcpPreambleSent = result.row.mcpPreambleSent
        session.authStatus = result.row.authStatus
        session.autoRunEnabled = result.row.autoRun
        // Restored before any attach: pills and chips for the agent's own
        // commands/skills render against the persisted list until a live
        // `available_commands_update` replaces it.
        if let suggestions = result.row.promptSuggestions, session.promptSuggestions.isEmpty {
            session.promptSuggestions = suggestions
        }
        // Title intentionally NOT overwritten: `placeholderSession` already
        // seeded it from the same row, and a rename made through the
        // toolbar during the hydration window should win against the value
        // we captured before the user typed it.
        session.hydrationState = .ready
        // Save what restoring changed. The restore-time save above is skipped
        // while loading, and a scheduled session may never attach, so nothing
        // else would write it. With the setting off this launch's interruption
        // is also held now. Left stored as `.sending`, enabling the setting
        // before the next launch would resend a prompt that may already have
        // been delivered.
        let heldDirectTurn = session.directTurnInFlight && !continueInterruptedSessions()
        let heldInterruption = !continueInterruptedSessions() && session.consumeInterruptedTurns(resume: false)
        if queueChangedAtRestore || heldInterruption {
            persistQueue(for: session)
        }
        if heldDirectTurn { persistDirectTurnInFlight(for: session) }
        self.recent = result.recent
        scheduleBackfillIfNeeded(olderMessages: Array(messages.prefix(tailStart)),
                                 sessionId: session.id, session: session)
    }

    /// Apply only the visible tail of a wire transcript on the main actor.
    /// The caller can schedule older-message backfill after it has applied
    /// any surrounding session state.
    @discardableResult
    private func replaceTranscriptWithTail(
        _ messages: [ACPHydratedMessage],
        in session: ACPSession,
        markCompletedBoundary: Bool
    ) -> Int {
        let total = messages.count
        let tailWindow = ACPTranscript.tailWindow
        let tailStart = max(0, total - tailWindow)

        var tail: [ACPMessage] = []
        var tailCreatedAts: [Date] = []
        tail.reserveCapacity(total - tailStart)
        tailCreatedAts.reserveCapacity(total - tailStart)
        for i in tailStart..<total {
            tail.append(messages[i].wire.toMessage())
            tailCreatedAts.append(messages[i].createdAt)
        }
        session.replaceTranscriptMessages(
            tail,
            createdAts: tailCreatedAts,
            messageIndexOffset: tailStart
        )
        session.transcript.visibleHead = 0
        if markCompletedBoundary {
            // Seed completedOutputBoundaryMessageIds from loaded history so
            // replay guards can detect a completed previous turn after restart.
            session.markCompletedOutputBoundary()
        }
        return tailStart
    }

    /// Rebuilds the session's native subagents from a hydration snapshot.
    /// Reads the FULL wire transcript rather than the hydrated tail so a
    /// subagent row revealed by later backfill still finds its child
    /// transcript in memory.
    private static func restoreSubagents(from result: HydrationResult, in session: ACPSession) {
        session.restoreBackgroundTasks(rows: result.messages.compactMap {
            if case .toolCall(let row) = $0.wire { return row }
            return nil
        })
        var rows: [ACPMessage.ToolCall] = []
        for message in result.messages {
            guard case .toolCall(let toolCall) = message.wire,
                  ACPSubagentRowDescriptor(toolCall: toolCall) != nil
            else { continue }
            rows.append(toolCall)
        }
        guard !rows.isEmpty || !result.subagentMessages.isEmpty else {
            session.restoreSubagents(rows: [], messages: [:])
            return
        }
        var restored: [String: [(message: ACPMessage, createdAt: Date, seq: Int64)]] = [:]
        for stored in result.subagentMessages {
            restored[stored.subagentSessionId, default: []]
                .append((stored.wire.toMessage(), stored.createdAt, stored.seq))
        }
        session.restoreSubagents(rows: rows, messages: restored)
    }

    /// Mirror of `ACPSession.hasConversationTranscript` that operates on the
    /// wire (Sendable) representation, so callers can ask the question
    /// before the in-memory transcript has been fully reassembled — i.e.
    /// during the tail-only window of tail-first hydration.
    private static func wireMessagesHaveConversation(_ wires: [ACPMessageWire]) -> Bool {
        wires.contains { wire in
            switch wire {
            case let .user(_, text, _, _, _):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case let .agent(_, text, _, _):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default:
                return false
            }
        }
    }

    /// Materialise the pre-tail messages on a follow-up task. The task
    /// converts wires to `ACPMessage`s in chunks, yielding between batches
    /// so SwiftUI gets cycles to lay out the just-painted tail and respond
    /// to user input. When the conversion is done it prepends them all in
    /// one transcript mutation — incremental prepends would re-render the
    /// list once per batch for no visible benefit (the older messages are
    /// hidden behind `visibleHead`).
    ///
    /// Bail out if the cached session for `sessionId` no longer points at
    /// the same instance: the user closed-then-reopened the tab and the
    /// fresh placeholder will run its own hydration.
    private func scheduleBackfillIfNeeded(
        olderMessages: [ACPHydratedMessage],
        sessionId: ACPSession.ID,
        session: ACPSession
    ) {
        if let existing = inFlightBackfills[sessionId], !existing.isCancelled {
            if olderMessages.isEmpty {
                existing.cancel()
                inFlightBackfills[sessionId] = nil
                pendingBackfillOlderMessages[sessionId] = nil
                session.transcript.isBackfillingOlderMessages = false
            } else {
                pendingBackfillOlderMessages[sessionId] = olderMessages
                session.transcript.isBackfillingOlderMessages = true
            }
            return
        }

        inFlightBackfills[sessionId] = nil
        pendingBackfillOlderMessages[sessionId] = nil
        guard !olderMessages.isEmpty else { return }
        session.transcript.isBackfillingOlderMessages = true

        // Capture a stable handle the task body can compare against the
        // current entry in `inFlightBackfills` before clearing it. Without
        // this guard, a backfill that is cancelled and then immediately
        // superseded (close + reopen, or a re-hydrate) would still run its
        // cleanup when the cancelled task finally returns from its yield,
        // clearing the slot that now holds the NEWER task. `awaitBackfill`
        // would then observe no task and let `attach`/export proceed
        // against the tail-only transcript — exactly the index-corruption
        // path the gating exists to prevent.
        final class TaskHandle { var task: Task<Void, Never>? }
        let handle = TaskHandle()
        let task = Task { @MainActor [weak self, weak session] in
            defer {
                if let me = handle.task, self?.inFlightBackfills[sessionId] == me {
                    session?.transcript.isBackfillingOlderMessages = false
                    self?.inFlightBackfills[sessionId] = nil
                }
            }
            // Yield once so the tail paint reaches the screen before we
            // start allocating older messages on the main actor.
            await Task.yield()
            if let beforeBackfill = self?.beforeBackfill { await beforeBackfill() }
            guard !Task.isCancelled else { return }

            var older: [ACPMessage] = []
            older.reserveCapacity(olderMessages.count)
            var olderCreatedAts: [Date] = []
            olderCreatedAts.reserveCapacity(olderMessages.count)
            let batchSize = 100
            var index = 0
            while index < olderMessages.count {
                let end = min(index + batchSize, olderMessages.count)
                for i in index..<end {
                    older.append(olderMessages[i].wire.toMessage())
                    olderCreatedAts.append(olderMessages[i].createdAt)
                }
                index = end
                if index < olderMessages.count {
                    await Task.yield()
                    if Task.isCancelled { return }
                }
            }
            guard let self, let session,
                  let me = handle.task,
                  self.inFlightBackfills[sessionId] == me,
                  self.sessions[sessionId] === session
            else { return }
            if let newerMessages = self.pendingBackfillOlderMessages.removeValue(forKey: sessionId) {
                self.inFlightBackfills[sessionId] = nil
                self.scheduleBackfillIfNeeded(
                    olderMessages: newerMessages,
                    sessionId: sessionId,
                    session: session)
                return
            }
            session.prependTranscriptMessages(older, createdAts: olderCreatedAts)
            self.applyRememberedTranscriptScrollWindow(to: session)
        }
        handle.task = task
        inFlightBackfills[sessionId] = task
    }

    /// Called once when a session's runtime ends: from `closeSession(id:)`, or
    /// from a detach teardown (which does not go through `closeSession`).
    /// Distinct from the init-time `onSessionEnded`, which fires on permanent removal.
    public var onSessionRuntimeEnded: ((ACPSession.ID) -> Void)?

    public func closeSession(id: ACPSession.ID) {
        // A view switch must retain the same live preview installation.
        guard v2PreviewOwners[id] == nil else { return }
        abandonFirstAttach(of: id)
        cancelAutoReconnect(sessionId: id)
        scheduledReconnectTasks.removeValue(forKey: id)?.task.cancel()
        // Flush any pending draft write before dropping the in-memory
        // session reference — otherwise a tab-switch-while-typing
        // window can lose the last ~300ms of input.
        flushPendingDraftWrite(for: id)
        inFlightBackfills[id]?.cancel()
        inFlightBackfills[id] = nil
        pendingBackfillOlderMessages[id] = nil
        sessions[id]?.transcript.discardRenderState()
        sessions[id] = nil
        mirrorMessageSnapshots.removeValue(forKey: id)
        sessionRefCounts.removeValue(forKey: id)
        visibleSessionCounts.removeValue(forKey: id)
        chatVisibleCounts.removeValue(forKey: id)
        seenTracker.setVisible(false, sessionId: id)
        transcriptScrollMemory.removeValue(forKey: id)
        pendingModel.removeValue(forKey: id)
        pendingMode.removeValue(forKey: id)
        pendingConfigOptionValues.removeValue(forKey: id)
        decidedStartupConfigOptions.removeValue(forKey: id)
        delegatedStartupSelections.removeValue(forKey: id)
        discardDeferredConfigOptionUpdates(for: id)
        discardDeferredModelModeUpdates(for: id)
        onSessionRuntimeEnded?(id)
    }

    public func deleteSession(id: ACPSession.ID) async throws {
        try await deletePersistedSession(id: id)
    }

    public func deletePersistedSession(id: ACPSession.ID) async throws {
        activeSessionDeletionCount += 1
        defer { activeSessionDeletionCount -= 1 }
        // A side session can't outlive its parent; nothing could reach it.
        await dismissSideQuestion(parentID: id)
        try await disposeSession(id: id)
        let previous = persistenceTail
        let persistence = persistence
        persistenceGeneration += 1
        let deletion = Task { @MainActor [weak self] in
            await previous?.value
            do {
                try await persistence.deleteSession(id: id)
            } catch {
                self?.persistenceError = error.localizedDescription
                throw error
            }
        }
        persistenceTail = Task { @MainActor in
            _ = try? await deletion.value
        }
        try await deletion.value
        forgetSession(id: id)
    }

    public func closeActiveSessionForDeletion(
        localSessionId: ACPSession.ID?,
        agentId: String,
        remoteSessionId: String
    ) async throws {
        let localSessionId = localSessionId ?? runners.keys.first {
            sessions[$0]?.agentId == agentId && sessions[$0]?.remoteSessionId == remoteSessionId
        }
        guard let localSessionId,
              runners[localSessionId] != nil || attachingSessions[localSessionId] != nil
                || disposalTasks[localSessionId] != nil
        else { return }
        try await disposeSession(id: localSessionId)
    }

    private func forgetSession(id: ACPSession.ID) {
        endReviewTurn(sessionId: id)
        abandonFirstAttach(of: id)
        killRemoteHelperACPProcIfPossible(sessionId: id)
        onSessionEnded?(id)
        builtInMCPSessionState.forget(sessionId: id)
        builtInMCPOutdatedAgentRestarts.remove(id)
        blockedBuiltInPreambles[id] = nil
        cancelAutoReconnect(sessionId: id)
        scheduledReconnectTasks.removeValue(forKey: id)?.task.cancel()
        cancelPendingDraftWrite(for: id)
        inFlightBackfills[id]?.cancel()
        inFlightBackfills[id] = nil
        pendingBackfillOlderMessages[id] = nil
        sessions[id]?.transcript.discardRenderState()
        sessions[id] = nil
        mirrorMessageSnapshots.removeValue(forKey: id)
        sessionRefCounts.removeValue(forKey: id)
        visibleSessionCounts.removeValue(forKey: id)
        chatVisibleCounts.removeValue(forKey: id)
        seenTracker.setVisible(false, sessionId: id)
        transcriptScrollMemory.removeValue(forKey: id)
        pendingModel.removeValue(forKey: id)
        pendingMode.removeValue(forKey: id)
        pendingConfigOptionValues.removeValue(forKey: id)
        decidedStartupConfigOptions.removeValue(forKey: id)
        delegatedStartupSelections.removeValue(forKey: id)
        discardDeferredConfigOptionUpdates(for: id)
        discardDeferredModelModeUpdates(for: id)

        pendingQueueForceSends.removeValue(forKey: id)
        persistedRows.removeValue(forKey: id)
        recent.removeAll { $0.id == id }
    }

    /// Increment the UI refcount for `id`. No-op if the session isn't
    /// currently cached (e.g. typo'd id, or already evicted by a prior
    /// release). Callers must pair every retain with exactly one release.
    public func retainSession(id: ACPSession.ID) {
        guard sessions[id] != nil else { return }
        sessionRefCounts[id, default: 0] += 1
    }

    /// Marks an ACP tab as actively visible for `id`. This is intentionally
    /// separate from `retainSession`: sidebars can retain rows for cache
    /// lifetime without needing the mirror poller to stay hot. Counts are
    /// kept even before the session is loaded, so a tab restored on relaunch
    /// is visible from its first appearance.
    public func markSessionVisible(id: ACPSession.ID) {
        let wasHidden = (visibleSessionCounts[id] ?? 0) == 0
        visibleSessionCounts[id, default: 0] += 1
        if wasHidden {
            sessions[id]?.nextPromptVisibilityChanged.send(true)
            wakeVisibleMirror(sessionId: id)
        }
    }

    public func unmarkSessionVisible(id: ACPSession.ID) {
        guard let current = visibleSessionCounts[id], current > 0 else { return }
        let next = current - 1
        if next == 0 {
            visibleSessionCounts.removeValue(forKey: id)
            sessions[id]?.nextPromptVisibilityChanged.send(false)
        } else {
            visibleSessionCounts[id] = next
        }
    }

    /// Marks the chat transcript for `id` as on screen. Only this signal
    /// makes a session "seen"; `markSessionVisible` also covers surfaces
    /// such as visual-aid tabs that do not show the conversation. Like
    /// `markSessionVisible`, counts are kept before the session loads.
    public func markChatVisible(id: ACPSession.ID) {
        let wasHidden = (chatVisibleCounts[id] ?? 0) == 0
        chatVisibleCounts[id, default: 0] += 1
        if wasHidden {
            seenTracker.setVisible(true, sessionId: id)
        }
    }

    public func unmarkChatVisible(id: ACPSession.ID) {
        guard let current = chatVisibleCounts[id], current > 0 else { return }
        let next = current - 1
        if next == 0 {
            chatVisibleCounts.removeValue(forKey: id)
            seenTracker.setVisible(false, sessionId: id)
        } else {
            chatVisibleCounts[id] = next
        }
    }

    /// Decrement the UI refcount for `id`. When it reaches zero AND the
    /// session is not `attached`, the cached `ACPSession` is evicted
    /// (markdown caches torn down). Releases beyond the retain count are
    /// silently ignored so a missed retain (e.g. id-typo) can't underflow.
    public func releaseSession(id: ACPSession.ID) {
        guard let current = sessionRefCounts[id], current > 0 else { return }
        let next = current - 1
        if next == 0 {
            sessionRefCounts.removeValue(forKey: id)
            evictIfIdle(id: id)
        } else {
            sessionRefCounts[id] = next
        }
    }

    public func rememberedTranscriptScrollAnchor(for id: ACPSession.ID) -> String? {
        guard transcriptScrollMemory[id]?.followsTail == false else { return nil }
        return transcriptScrollMemory[id]?.anchorMessageId
    }

    public func rememberTranscriptScrollAnchor(
        sessionId id: ACPSession.ID,
        anchorMessageId: String?,
        anchorMessageIndex: Int? = nil,
        followsTail: Bool
    ) {
        if followsTail {
            transcriptScrollMemory.removeValue(forKey: id)
        } else {
            let memory = ACPTranscriptScrollMemory(
                anchorMessageId: anchorMessageId,
                anchorMessageIndex: anchorMessageIndex,
                followsTail: false
            )
            if transcriptScrollMemory[id] != memory {
                transcriptScrollMemory[id] = memory
            }
        }
        if sessions[id]?.followsTranscriptTail != followsTail {
            sessions[id]?.followsTranscriptTail = followsTail
        }
    }

    private func applyRememberedTranscriptScrollWindow(
        to session: ACPSession,
        messageIndexOffset: Int = 0
    ) {
        guard let memory = transcriptScrollMemory[session.id], !memory.followsTail else { return }
        if let index = memory.anchorMessageIndex {
            let localIndex = index - messageIndexOffset
            guard localIndex >= 0, localIndex < session.transcript.messages.count else { return }
            session.transcript.setVisibleWindow(containing: localIndex)
            return
        }
        guard let anchor = memory.anchorMessageId,
              let index = session.transcript.messages.firstIndex(where: { $0.stableId == anchor })
        else { return }
        session.transcript.setVisibleWindow(containing: index)
    }

    /// Drops the cached `ACPSession` when its refcount is zero AND no live
    /// runner is attached. Sessions whose agent process is spawning or ready
    /// stay resident so in-flight streaming still has somewhere to land.
    private func evictIfIdle(id: ACPSession.ID) {
        guard let session = sessions[id] else { return }
        switch session.agentState {
        case .spawning, .ready: return
        case .idle, .disconnected, .failed: break
        }
        guard (sessionRefCounts[id] ?? 0) == 0 else { return }
        // Submit the debounced composer-draft write before dropping the
        // in-memory session. Otherwise a typing burst that
        // ends within the 300ms debounce window loses its tail when the
        // session is evicted — the timer task fires on a nil `sessions[id]`
        // and silently returns.
        flushPendingDraftWrite(for: id)
        inFlightBackfills[id]?.cancel()
        inFlightBackfills[id] = nil
        pendingBackfillOlderMessages[id] = nil
        // Stop any active mirror poll/subscription so the 2.5s poll task
        // doesn't keep waking after a mirrored tab closes. Idempotent —
        // no-op for writer sessions.
        endMirroring(sessionId: id)
        session.transcript.discardRenderState()
        sessions[id] = nil
        visibleSessionCounts.removeValue(forKey: id)
        chatVisibleCounts.removeValue(forKey: id)
        seenTracker.setVisible(false, sessionId: id)
    }

    /// Archives a session and stops it, unless another live instance drives
    /// it. The row is written under a lease fence, this instance's own or one
    /// claimed for the write, so no instance can start driving the session
    /// between the decision and the write. Returns false, archiving nothing,
    /// when another instance holds the lease.
    public func archiveUnlessDrivenElsewhere(id: ACPSession.ID) async throws -> Bool {
        // A session created a moment ago may not have its row yet.
        await flushAllPersistence()
        // On a remote host the local lease is half of authority; the other half
        // is the host's, which only a writer here holds. Confirmed with the
        // host rather than from the last heartbeat, as other destructive
        // remote transitions do.
        if effectiveRemoteHost() != nil {
            guard isWriter(for: id), await confirmedWriterLease(for: id) else { return false }
        }
        // An attachment of this instance, such as the one a session created a
        // moment ago is still starting, can replace or drop the lease between
        // the claim and the fenced write. That fence is lost to this instance,
        // not to another one, so the write is fenced again with a fresh claim,
        // which still refuses a lease another live instance holds. A remote
        // session's authority was confirmed for the fence it started with.
        let attempts = effectiveRemoteHost() == nil ? 3 : 1
        var archived = false
        for attempt in 0..<attempts where !archived {
            let fence: ACPSessionLeaseFence
            var claimedToken: String?
            if attempt == 0, let owned = leaseFence(sessionId: id) {
                fence = owned
            } else {
                let token = UUID().uuidString
                guard let lease = try await persistence.claimLease(
                    sessionId: id, instanceId: instanceId, pid: pid,
                    now: Int64(Date().timeIntervalSince1970), staleAfter: Self.leaseStaleAfter, leaseToken: token
                ) else { return false }
                // An attachment of this instance may hold the lease already, with
                // its own token: the fence is whatever the store holds, and only a
                // lease this call created is released after.
                fence = ACPSessionLeaseFence(sessionId: id, ownerInstance: instanceId, token: lease.token)
                claimedToken = lease.token == token ? token : nil
            }
            do {
                archived = try await persistence.setArchived(id: id, archived: true, fence: fence)
            } catch {
                // Nobody heartbeats a lease claimed only for this write.
                if let claimedToken {
                    try? await persistence.releaseLease(sessionId: id, instanceId: instanceId, leaseToken: claimedToken)
                }
                throw error
            }
            if let claimedToken {
                try? await persistence.releaseLease(sessionId: id, instanceId: instanceId, leaseToken: claimedToken)
            }
        }
        guard archived else { return false }
        if var row = persistedRows[id] {
            row.archived = true
            persistedRows[id] = row
        }
        recent.removeAll { $0.id == id }
        if sessions[id] != nil {
            try await disposeSession(id: id)
        }
        return true
    }

    public func setArchived(id: ACPSession.ID, archived: Bool) {
        if var row = persistedRows[id] {
            row.archived = archived
            persistedRows[id] = row
        }
        recent.removeAll { $0.id == id }
        enqueuePersistence { persistence in
            try await persistence.setArchived(id: id, archived: archived)
        }
    }

    /// Persist a fresh trailing chunk of messages (`from..<session.transcript.messages.count`)
    /// to the store. Used by code paths that mutate the session outside the
    /// runner's update loop (composer fallback when no runner is attached
    /// yet, or any direct manager call) so the messages survive a reload.
    public func persistTrailingMessages(_ session: ACPSession, fromIndex from: Int) {
        let now = Int64(Date().timeIntervalSince1970)
        let messages = session.transcript.messages
        guard from < messages.count else { return }
        var rows: [ACPStoredMessage] = []
        for i in from..<messages.count {
            let m = messages[i]
            guard let payload = try? ACPMessageCodec.encode(m) else { continue }
            let id = "msg-\(session.id)-\(i)"
            let sessionId = session.id
            rows.append(ACPStoredMessage(
                id: id,
                sessionId: sessionId,
                kind: m.kind,
                seq: Int64(i),
                payload: payload,
                createdAt: now
            ))
        }
        let messageRows = rows
        let fence = leaseFence(sessionId: session.id)
        if !messageRows.isEmpty {
            enqueuePersistence { persistence in
                _ = try await persistence.persistMessages(messageRows, fence: fence)
            }
        }
    }

    /// Persist session-level changes and bump updated_at.
    /// Pending model/mode picks remain memory-only until attach acquires
    /// the writer lease.
    public func persist(_ s: ACPSession, preserveTitle: Bool = true) {
        guard !isMirror(sessionId: s.id) else { return }
        guard var row = persistedRows[s.id] else { return }
        let now = Int64(Date().timeIntervalSince1970)
        if !preserveTitle {
            row.title = s.title
            row.titleSource = s.titleSource
        }
        if pendingModel[s.id] == nil {
            row.currentModel = s.currentModel
        }
        if pendingMode[s.id] == nil {
            row.currentMode = s.currentMode
        }
        if s.hasReceivedConfigOptions {
            if s.isRestoringPersistedConfigOptions {
                for (configId, value) in pendingConfigOptionValues[s.id] ?? [:] {
                    row.configOptionValues[configId] = value
                }
                if let activeUpdates = activeDeferredConfigOptionUpdates[s.id] {
                    for update in activeUpdates.values {
                        row.configOptionValues[update.configId] = update.value
                    }
                }
                for update in deferredConfigOptionUpdates[s.id] ?? [] {
                    row.configOptionValues[update.configId] = update.value
                }

            } else {
                row.configOptionValues = s.configOptionValuesForPersistence()
            }
        }

        row.autoRun = s.autoRunEnabled
        row.updatedAt = now
        persistedRows[s.id] = row
        replaceRecentRow(row)
        let rowToPersist = row
        let fence = leaseFence(sessionId: s.id)
        markSaved(s.id, once: enqueuePersistenceResult { persistence in
            try await persistence.upsertSession(
                rowToPersist,
                preserveTitle: preserveTitle,
                preserveBrokerState: true,
                fence: fence
            )
        })
    }

    /// Clears a creation's not-yet-saved marker once `saving` lands its row,
    /// whichever save that turns out to be.
    private func markSaved(_ id: ACPSession.ID, once saving: Task<Bool?, Never>) {
        guard unsavedCreations.contains(id) else { return }
        Task { @MainActor [weak self] in
            if await saving.value == true {
                self?.unsavedCreations.remove(id)
            }
        }
    }

    private func persistSessionRemoteId(_ s: ACPSession, attempt: AttachmentAttempt) async -> Bool {
        guard var row = persistedRows[s.id] else { return false }
        row.remoteSessionId = s.remoteSessionId
        let rowToPersist = row
        let fence = leaseFence(sessionId: s.id)
        let result = await enqueuePersistenceResult { persistence in
            try await persistence.upsertSession(rowToPersist, preserveBrokerState: true, fence: fence)
        }.value
        if result == true {
            unsavedCreations.remove(s.id)
        }
        guard result == true,
              isCurrentAttachment(sessionId: s.id, attempt: attempt, session: s)
        else { return false }
        if var currentRow = persistedRows[s.id] {
            currentRow.remoteSessionId = s.remoteSessionId
            persistedRows[s.id] = currentRow
            replaceRecentRow(currentRow)
        }
        return true
    }

    private func persistContextRecoveryPending(sessionId: ACPSession.ID, pending: Bool) {
        if var row = persistedRows[sessionId] {
            row.contextRecoveryPending = pending
            persistedRows[sessionId] = row
        }
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            _ = try await persistence.setContextRecoveryPending(
                sessionId: sessionId,
                pending: pending,
                fence: fence
            )
        }
    }

    private func persistMCPPreamble(sessionId: ACPSession.ID, pendingText: String?, sent: Bool) {
        if var row = persistedRows[sessionId] {
            row.mcpPreamblePending = pendingText
            row.mcpPreambleSent = sent
            persistedRows[sessionId] = row
        }
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            _ = try await persistence.setMCPPreamble(
                sessionId: sessionId,
                pendingText: pendingText,
                sent: sent,
                fence: fence
            )
        }
    }

    /// Once the agent's policy turns out to block the built-in server, swaps
    /// a still-unsent MCP-mode preamble for its CLI-mode twin, so the agent
    /// drives Alas with the `alas` CLI instead of searching for tools that
    /// never load.
    private func useCLIPreambleForBlockedBuiltIn(sessionId: ACPSession.ID, session: ACPSession) {
        guard let preambles = blockedBuiltInPreambles.removeValue(forKey: sessionId),
              !session.mcpPreambleSent,
              session.pendingMCPPreamble == preambles.mcp,
              isWriter(for: sessionId)
        else { return }
        session.pendingMCPPreamble = preambles.cli
        persistMCPPreamble(sessionId: sessionId, pendingText: preambles.cli, sent: false)
    }

    private func persistHelperProcOffsets(
        sessionId: ACPSession.ID,
        offsets: RemoteHelperACPTransport.OutputOffsets
    ) {
        guard !isMirror(sessionId: sessionId) else { return }
        let stdoutOffset = offsets.stdout.flatMap(Self.sqliteOffset)
        let stderrOffset = offsets.stderr.flatMap(Self.sqliteOffset)
        guard stdoutOffset != nil || stderrOffset != nil else { return }
        if var row = persistedRows[sessionId] {
            if let stdoutOffset,
               row.helperProcStdoutOffset == nil || row.helperProcStdoutOffset! < stdoutOffset {
                row.helperProcStdoutOffset = stdoutOffset
            }
            if let stderrOffset,
               row.helperProcStderrOffset == nil || row.helperProcStderrOffset! < stderrOffset {
                row.helperProcStderrOffset = stderrOffset
            }
            persistedRows[sessionId] = row
        }
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            _ = try await persistence.updateHelperProcOffsets(
                sessionId: sessionId,
                stdoutOffset: stdoutOffset,
                stderrOffset: stderrOffset,
                fence: fence
            )
        }
    }

    private static func sqliteBrokerInt64(_ value: UInt64) -> Int64? {
        guard value <= UInt64(Int64.max) else { return nil }
        return Int64(value)
    }

    private func resetHelperProcOffsets(sessionId: ACPSession.ID) async {
        guard !isMirror(sessionId: sessionId) else { return }
        if var row = persistedRows[sessionId] {
            row.helperProcStdoutOffset = 0
            row.helperProcStderrOffset = 0
            persistedRows[sessionId] = row
        }
        let fence = leaseFence(sessionId: sessionId)
        let task = enqueuePersistence { persistence in
            _ = try await persistence.resetHelperProcOffsets(
                sessionId: sessionId,
                fence: fence
            )
        }
        await task.value
    }

    private func persistACPBrokerState(sessionId: ACPSession.ID, state: ACPBrokerDurableState) {
        guard !isMirror(sessionId: sessionId) else { return }
        guard let generation = Self.sqliteBrokerInt64(state.generation.rawValue),
              Self.sqliteBrokerInt64(state.acknowledgedCursor.rawValue) != nil else {
            persistenceError = "ACP broker cursor state is out of SQLite Int64 range."
            return
        }
        let matchesCurrentGeneration: Bool
        do {
            let row = persistedRows[sessionId]
            let sameGeneration = row?.acpBrokerId == state.brokerId.rawValue && row?.acpBrokerGeneration == generation
            if sameGeneration, try ACPBrokerRestorePolicy.context(from: row?.acpBrokerWireContextJSON) != state.wireContext {
                throw ACPBrokerRestoreError.invalidDescriptor(contextJSON: row?.acpBrokerWireContextJSON)
            }
            matchesCurrentGeneration = sameGeneration
        } catch { persistenceError = error.localizedDescription
        return }
        let fence = leaseFence(sessionId: sessionId)
        let connectionOwner = connectionOwnerIDs[sessionId]
        let callbackOwner = brokerCallbackOwnerIDs[sessionId]
        enqueuePersistence { [weak self] persistence in
            let applied: Bool
            if matchesCurrentGeneration {
                applied = try await persistence.updateACPBrokerAcknowledgedCursor(sessionId: sessionId, state: state, fence: fence)
            } else {
                applied = try await persistence.updateACPBrokerState(sessionId: sessionId, state: state, fence: fence)
            }
            guard applied else { return }
            let stored = try await persistence.loadSession(id: sessionId)
            await MainActor.run { [weak self] in
                guard let self, let stored,
                      self.connectionOwnerIDs[sessionId] == connectionOwner,
                      self.brokerCallbackOwnerIDs[sessionId] == callbackOwner,
                      var row = self.persistedRows[sessionId] else { return }
                row.acpBrokerId = stored.acpBrokerId
                row.acpBrokerGeneration = stored.acpBrokerGeneration
                row.acpBrokerWireContextJSON = stored.acpBrokerWireContextJSON
                row.acpBrokerAcknowledgedCursor = stored.acpBrokerAcknowledgedCursor
                self.persistedRows[sessionId] = row
                self.replaceRecentRow(row)
            }
        }
    }

    /// Rename a session with the given title and source. Updates both
    /// the in-memory session and SQLite in one call. No-ops only when
    /// another live instance owns the writer lease (this pane is a mirror).
    public func renameSession(id: ACPSession.ID, title: String, source: ACPSessionTitleSource) {
        guard !isMirror(sessionId: id) else { return }
        guard let session = sessions[id] else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.title = trimmed
        session.titleSource = source
        persist(session, preserveTitle: false)
    }

    @discardableResult
    public func renameSessionCosmetic(id: ACPSession.ID, title: String, source: ACPSessionTitleSource) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var row = persistedRows[id],
              !row.archived else { return false }
        let now = Int64(Date().timeIntervalSince1970)
        row.title = trimmed
        row.titleSource = source
        row.updatedAt = now
        persistedRows[id] = row
        replaceRecentRow(row)
        if let session = sessions[id] {
            session.title = trimmed
            session.titleSource = source
        }
        enqueuePersistence { persistence in
            _ = try await persistence.renameSession(
                id: id,
                title: trimmed,
                titleSource: source,
                updatedAt: now
            )
        }
        return true
    }

    public func persistComposerDraft(_ draft: ACPComposerDraft, for session: ACPSession) {
        // In-memory state updates instantly so cross-tab restore is live.
        // The SQLite write is debounced so a typing burst produces at
        // most one upsert per ~300ms instead of one per keystroke.
        session.replaceComposerDraft(draft)
        scheduleDraftPersistence(for: session.id)
    }

    /// Hydration keeps a submitted prompt with no stored reply in the
    /// composer, because the agent may never have received it. A reattached
    /// turn that then produces output proves delivery, so the draft goes,
    /// unless the user has touched it since (even retyping the same prompt).
    /// A newer prompt ends the watch, since its output says nothing about
    /// this one.
    private func clearRestoredSubmittedDraftOnAgentReply(in session: ACPSession) {
        let restoredRevision = session.composerDraftRevision
        session.transcript.onMessageAdded = { [weak self, weak session] message in
            guard let self, let session else { return }
            if case .user = message {
                session.transcript.onMessageAdded = nil
                return
            }
            guard message.isAgentSideProgress else { return }
            session.transcript.onMessageAdded = nil
            guard session.composerDraftRevision == restoredRevision else { return }
            self.clearComposerDraft(for: session)
        }
    }

    public func clearComposerDraft(for session: ACPSession) {
        session.replaceComposerDraft(.empty)
        cancelPendingDraftWrite(for: session.id)
        let sessionId = session.id
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            _ = try await persistence.deleteComposerDraft(sessionId: sessionId, fence: fence)
        }
    }

    private func scheduleDraftPersistence(for sessionId: ACPSession.ID) {
        pendingDraftWrites[sessionId]?.cancel()
        pendingDraftWrites[sessionId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.draftDebounceNanos)
            guard !Task.isCancelled else { return }
            self?.flushPendingDraftWrite(for: sessionId)
        }
    }

    private func flushPendingDraftWrite(for sessionId: ACPSession.ID) {
        pendingDraftWrites[sessionId] = nil
        // Write the LATEST in-memory state, not whatever was captured at
        // schedule time — additional keystrokes may have come in during
        // the debounce window.
        guard let session = sessions[sessionId] else { return }
        let draft = session.composerDraft
        let fence = leaseFence(sessionId: sessionId)
        draftFlushHandoffSequence += 1
        let handoffSequence = draftFlushHandoffSequence
        draftFlushHandoffs[sessionId] = DraftFlushHandoff(draft: draft, sequence: handoffSequence)
        let persistenceTask: Task<Void, Never>
        if draft.isEmpty {
            persistenceTask = enqueuePersistence { persistence in
                _ = try await persistence.deleteComposerDraft(sessionId: sessionId, fence: fence)
            }
        } else {
            let now = Int64(Date().timeIntervalSince1970)
            persistenceTask = enqueuePersistence { persistence in
                try await persistence.upsertComposerDraft(
                    sessionId: sessionId,
                    draft: draft,
                    updatedAt: now,
                    fence: fence
                )
            }
        }
        Task { @MainActor [weak self] in
            await persistenceTask.value
            guard self?.draftFlushHandoffs[sessionId]?.sequence == handoffSequence else { return }
            self?.draftFlushHandoffs.removeValue(forKey: sessionId)
        }
    }

    private func cancelPendingDraftWrite(for sessionId: ACPSession.ID) {
        pendingDraftWrites[sessionId]?.cancel()
        pendingDraftWrites[sessionId] = nil
    }

    /// Submit every pending debounced draft write to the ordered persistence
    /// pipeline. Callers that require durability then await `flushPersistence`.
    public func flushPendingDraftWrites() {
        for sessionId in Array(pendingDraftWrites.keys) {
            flushPendingDraftWrite(for: sessionId)
        }
    }

    /// Flush the debounced draft write for one session. Hook for the
    /// tab-close path (single session goes away while the worktree's
    /// manager stays alive).
    public func flushPendingDraftWrite(forSession sessionId: ACPSession.ID) {
        flushPendingDraftWrite(for: sessionId)
    }

    private func queueSnapshotForPersistence(for session: ACPSession) -> @MainActor @Sendable () async -> [QueuedPrompt] {
        if let runner = runners[session.id], runner.session === session {
            return runner.queueSnapshotForPersistence(waitForPendingConfirmations: true)
        }
        let items = session.queue
        return { items }
    }

    /// Persist the in-memory queue to SQLite. The runner has the same
    /// `persistQueue` method, but UI actions on a session that has no
    /// runner yet (setup nudge, launch failure) must still reach the
    /// store directly — otherwise removing or clearing queue items
    /// only mutates the cached `ACPSession`, and the supposedly-removed
    /// prompts reappear on relaunch.
    ///
    /// No-ops only when another live instance owns the writer lease — a
    /// mirror must not overwrite the active owner's queue. The writer and
    /// not-yet-leased cases persist normally.
    public func persistQueue(for session: ACPSession) {
        guard !isMirror(sessionId: session.id) else { return }
        let sessionId = session.id
        scheduleScheduledQueueReconnect(sessionId: sessionId)
        if !hasManagerQueuePersistence(sessionId: sessionId),
           let runner = runners[sessionId] {
            runner.persistQueue()
            return
        }
        let queueSnapshot = queueSnapshotForPersistence(for: session)
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            let items = await queueSnapshot()
            _ = try await persistence.upsertQueue(
                sessionId: sessionId,
                items: items,
                fence: fence
            )
        }
    }

    /// Persist `session.directTurnInFlight` through the same writer as
    /// `persistQueue(for:)`, so a continuation queued for the turn is saved
    /// before its marker is cleared.
    private func persistDirectTurnInFlight(for session: ACPSession) {
        guard !isMirror(sessionId: session.id) else { return }
        let sessionId = session.id
        if !hasManagerQueuePersistence(sessionId: sessionId),
           let runner = runners[sessionId] {
            runner.persistDirectTurnInFlight()
            return
        }
        let fence = leaseFence(sessionId: sessionId)
        let inFlight = session.directTurnInFlight
        enqueuePersistence { persistence in
            _ = try await persistence.setDirectTurnInFlight(sessionId: sessionId, inFlight: inFlight, fence: fence)
        }
    }

    /// Persist the agent's advertised commands/skills (`promptSuggestions`)
    /// whenever they change at attach time, so their pills survive an app
    /// restart and reach mirror sessions. Only a non-empty list is written —
    /// a retracted list never erases the stored one, matching
    /// `ACPSessionRunner.persistPromptSuggestions`.
    private func persistPromptSuggestions(_ suggestions: [ACPPromptSuggestion], for sessionId: ACPSession.ID) {
        guard !suggestions.isEmpty else { return }
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            _ = try await persistence.setPromptSuggestions(
                sessionId: sessionId, suggestions: suggestions, fence: fence
            )
        }
    }

    /// Eager-clear hook for an accepted composer submission. Synchronously
    /// flushes the submitted draft to SQLite (so a crash or detach before
    /// the prompt is recorded can still recover the user's text on next
    /// hydration), cancels the debounced timer so a delayed wake-up can't
    /// overwrite the suspended row, then clears the in-memory draft.
    ///
    /// Eager in-memory clearing prevents the ACP composer from re-showing
    /// the sent text when its NSView is dismantled and re-mounted while
    /// the agent's RPC is still in flight (e.g. user switches worktrees
    /// and comes back). Pair with `purgeSuspendedComposerDraft` on success
    /// or `reinstateSuspendedComposerDraft` on failure.
    ///
    /// Returns the post-clear revision; the completion handler uses it as
    /// the conditional token so a draft the user has typed since the
    /// suspension survives untouched.
    @discardableResult
    public func suspendComposerDraftForSubmission(
        _ submitted: ACPComposerDraft, for session: ACPSession
    ) -> Int {
        let sid = session.id
        pendingDraftWrites[sid]?.cancel()
        pendingDraftWrites[sid] = nil
        if !submitted.isEmpty {
            let now = Int64(Date().timeIntervalSince1970)
            let submittedAfterSeq = session.transcript.messages.isEmpty
                ? nil
                : Int64(session.transcript.messages.count - 1)
            let fence = leaseFence(sessionId: sid)
            enqueuePersistence { persistence in
                try await persistence.upsertComposerDraft(
                    sessionId: sid,
                    draft: submitted,
                    updatedAt: now,
                    submittedRecovery: true,
                    submittedAfterSeq: submittedAfterSeq,
                    fence: fence
                )
            }
        }
        session.replaceComposerDraft(.empty)
        return session.composerDraftRevision
    }

    /// Delete the SQLite row left by `suspendComposerDraftForSubmission`
    /// once the prompt has been durably recorded. Guarded on the post-
    /// suspend revision so a draft the user has typed since the suspension
    /// (which is now what `composerDraft` holds) survives untouched.
    public func purgeSuspendedComposerDraft(
        for session: ACPSession, suspendedRevision: Int
    ) {
        guard session.composerDraftRevision == suspendedRevision,
              session.composerDraft.isEmpty
        else { return }
        let sessionId = session.id
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            _ = try await persistence.deleteComposerDraft(sessionId: sessionId, fence: fence)
        }
    }

    /// Restore the suspended draft back into memory when the prompt
    /// failed to record. SQLite already holds the suspended row, so this
    /// only needs to bring the in-memory state back into agreement so the
    /// composer (if still mounted, or on next mount) shows the text.
    /// Guarded on the post-suspend revision so a draft the user has typed
    /// since the suspension wins.
    public func reinstateSuspendedComposerDraft(
        _ submitted: ACPComposerDraft,
        for session: ACPSession,
        suspendedRevision: Int
    ) {
        guard session.composerDraftRevision == suspendedRevision,
              session.composerDraft.isEmpty
        else { return }
        session.replaceComposerDraft(submitted)
        let now = Int64(Date().timeIntervalSince1970)
        let sessionId = session.id
        let fence = leaseFence(sessionId: sessionId)
        enqueuePersistence { persistence in
            try await persistence.upsertComposerDraft(
                sessionId: sessionId,
                draft: submitted,
                updatedAt: now,
                fence: fence
            )
        }
    }

    public func refreshRecent() {
        Task { @MainActor [weak self] in
            await self?.refreshRecentNow()
        }
    }

    public func refreshRecentNow() async {
        await previousManagerDisposal?.value
        let persistence = persistence
        do {
            // Read once every write this manager queued has landed, again if
            // it queued more meanwhile: a list read before a write, such as a
            // rename, would otherwise bring back what it changed.
            var listedBefore: Set<ACPSession.ID>
            var rows: [ACPSessionRow]
            var settled: Bool
            repeat {
                let tail = persistenceTail
                await tail?.value
                listedBefore = Set(recent.map(\.id))
                rows = try await persistence.recentSessions()
                settled = persistenceTail == tail
            } while !settled
            // A live session missing from the store's list stays listed while
            // the store holds it unarchived, or while its first save here has
            // not landed. One another instance archived or deleted goes.
            let loaded = Set(rows.map(\.id))
            var kept: [ACPSessionRow] = []
            for row in recent where !loaded.contains(row.id) && sessions[row.id] != nil {
                if let stored = try await persistence.loadSession(id: row.id) {
                    unsavedCreations.remove(row.id)
                    persistedRows[row.id] = stored
                    if !stored.archived {
                        kept.append(stored)
                    }
                } else if unsavedCreations.contains(row.id) {
                    kept.append(row)
                } else {
                    persistedRows[row.id] = nil
                }
            }
            // The list may have changed while this read: sessions created
            // meanwhile stay, and ones removed meanwhile stay removed.
            let listedNow = Set(recent.map(\.id))
            let added = recent.filter { !listedBefore.contains($0.id) && !loaded.contains($0.id) }
            let addedIDs = Set(added.map(\.id))
            recent = (added + kept.filter { !addedIDs.contains($0.id) } + rows).filter {
                listedNow.contains($0.id) || !listedBefore.contains($0.id)
            }
            // Only rows still listed: one archived meanwhile keeps its newer cache.
            let listed = Set(recent.map(\.id))
            for row in rows where listed.contains(row.id) {
                persistedRows[row.id] = row
            }
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    /// Cleans hidden `/btw` sessions left by a crash. SSH rows retain the
    /// agent and conversation identity until fenced native cleanup succeeds.
    public func purgeOrphanedEphemeralSessions() async {
        guard !isDisposed else { return }
        activeSessionDeletionCount += 1
        defer { activeSessionDeletionCount -= 1 }
        await flushPersistence()
        do {
            let rows = try await persistence.orphanedEphemeralSessions(
                now: Int64(Date().timeIntervalSince1970),
                staleAfter: Self.leaseStaleAfter
            )
            for row in rows where orphanCleanupIsInactive(sessionId: row.id) {
                do {
                    let deleted: Bool
                    if effectiveRemoteHost() != nil {
                        deleted = try await cleanupRemoteOrphan(row)
                    } else {
                        deleted = try await persistence.deleteOrphanedEphemeralSession(
                            id: row.id, now: Int64(Date().timeIntervalSince1970), staleAfter: Self.leaseStaleAfter
                        )
                    }
                    if deleted { forgetSession(id: row.id) }
                } catch {
                    persistenceError = error.localizedDescription
                }
            }
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    private func orphanCleanupIsInactive(sessionId: ACPSession.ID) -> Bool {
        runners[sessionId] == nil && attachingSessions[sessionId] == nil
            && disposalTasks[sessionId] == nil && !_ownedLeases.contains(sessionId)
    }

    private func cleanupRemoteOrphan(_ row: ACPSessionRow) async throws -> Bool {
        guard let coordinator = try coordination() else { return false }
        // A separate local owner prevents another ordinary attachment on this
        // Mac from adopting the cleanup reservation while native calls await.
        let cleanupOwner = "\(instanceId)-orphan-\(UUID().uuidString)"
        guard let lease = try await persistence.claimLease(
            sessionId: row.id, instanceId: cleanupOwner, pid: pid,
            now: Int64(Date().timeIntervalSince1970), staleAfter: Self.leaseStaleAfter,
            leaseToken: UUID().uuidString
        ) else { return false }
        let localFence = ACPSessionLeaseFence(sessionId: row.id, ownerInstance: cleanupOwner, token: lease.token)
        var nativeFence: RemoteSessionFence?
        var didKill = false
        func finish() async {
            if let nativeFence {
                if didKill {
                    await coordinator.release(sessionId: row.id, expectedFence: nativeFence)
                } else {
                    // A failed kill must not make a still-running process
                    // ownerless. Preserve its fence for a safe later claim.
                    coordinator.markUnavailable(sessionId: row.id)
                }
            }
            try? await persistence.releaseLease(sessionId: row.id, instanceId: cleanupOwner, leaseToken: lease.token)
        }
        do {
            guard orphanCleanupIsInactive(sessionId: row.id),
                  let current = try await persistence.loadSession(id: row.id),
                  current.ephemeralParentId != nil, current.agentId == row.agentId,
                  current.remoteSessionId == row.remoteSessionId
            else {
                await finish()
                return false
            }
            let result = try await coordinator.claim(
                sessionId: row.id,
                key: .init(worktreePath: RemotePath.realPath(worktreePath), agentId: current.agentId, remoteSessionId: current.remoteSessionId),
                proposedProcId: current.recoveryProcId ?? Self.helperACPProcId(sessionId: row.id), requestedToken: lease.token
            )
            nativeFence = result.fence
            guard let fence = nativeFence,
                  orphanCleanupIsInactive(sessionId: row.id),
                  let reservation = try await persistence.loadLease(sessionId: row.id),
                  reservation.ownerInstance == cleanupOwner, reservation.token == lease.token,
                  let latest = try await persistence.loadSession(id: row.id),
                  latest.ephemeralParentId != nil, latest.agentId == current.agentId,
                  latest.remoteSessionId == current.remoteSessionId, latest.recoveryProcId == current.recoveryProcId
            else {
                await finish()
                return false
            }
            try await coordinator.killProc(sessionId: row.id, expectedFence: fence)
            didKill = true
            guard orphanCleanupIsInactive(sessionId: row.id) else {
                await finish()
                return false
            }
            try await coordinator.delete(sessionId: row.id, expectedFence: fence)
            nativeFence = nil
            guard orphanCleanupIsInactive(sessionId: row.id) else {
                await finish()
                return false
            }
            let deleted = try await persistence.deleteOrphanedEphemeralSession(
                id: row.id, now: Int64(Date().timeIntervalSince1970), staleAfter: Self.leaseStaleAfter, fence: localFence
            )
            await finish()
            return deleted
        } catch {
            await finish()
            throw error
        }
    }

    private func killRemoteHelperACPProcIfPossible(sessionId: ACPSession.ID) {
        guard effectiveRemoteHost() != nil, let coordinator = remoteCoordinator,
              coordinator.hasAuthority(sessionId: sessionId), let fence = coordinator.fence(sessionId: sessionId) else { return }
        Task {
            try? await coordinator.killProc(sessionId: sessionId, expectedFence: fence)
        }
    }

    /// Mirrors the SQLite-side activity bump (`ACPSessionStore.upsertMessages`)
    /// into the in-memory cache the sidebar reads. Ordinary message
    /// persistence only posts `changeNotifier` (a cross-process/lease
    /// signal), so without this a session that disconnects in the same app
    /// run would keep showing whatever `updatedAt` its last title/model/mode
    /// change left behind until the next `refreshRecentNow()`. Never moves
    /// the timestamp backward.
    public func noteMessageActivity(sessionId: ACPSession.ID, at timestamp: Int64 = Int64(Date().timeIntervalSince1970)) {
        guard var row = persistedRows[sessionId], row.updatedAt < timestamp else { return }
        row.updatedAt = timestamp
        persistedRows[sessionId] = row
        replaceRecentRow(row)
    }

    private func nativeSubagentsPreference(agentId: String) -> Bool {
        nativeSubagentsPreferenceProvider?(agentId) ?? false
    }

    /// The native-delegation policy this session was created with. The
    /// stored value is write-once and authoritative; the cached row covers a
    /// session whose creation write is still queued. Rows from before the
    /// policy existed (nil in both) allow native subagents.
    private func capturedNativeSubagentsPolicy(sessionId: ACPSession.ID) async -> Bool {
        let stored = try? await persistence.loadSession(id: sessionId)
        return (stored?.nativeSubagentsDisabled ?? persistedRows[sessionId]?.nativeSubagentsDisabled) == true
    }

    /// The session instructions this session was created with; see
    /// `capturedNativeSubagentsPolicy` for the lookup order.
    private func capturedSessionInstructions(sessionId: ACPSession.ID) async -> String? {
        let stored = try? await persistence.loadSession(id: sessionId)
        return stored?.sessionInstructions ?? persistedRows[sessionId]?.sessionInstructions
    }

    /// The Claude session hooks this session was created with; see
    /// `capturedNativeSubagentsPolicy` for the lookup order.
    private func capturedSessionHooks(sessionId: ACPSession.ID) async -> String? {
        let stored = try? await persistence.loadSession(id: sessionId)
        return stored?.sessionHooks ?? persistedRows[sessionId]?.sessionHooks
    }

    private func replaceRecentRow(_ row: ACPSessionRow) {
        recent.removeAll { $0.id == row.id }
        // Hidden `/btw` side sessions join history only once promoted.
        guard !row.archived, row.ephemeralParentId == nil else { return }
        let insertionIndex = recent.firstIndex { $0.lastOpenedAt < row.lastOpenedAt } ?? recent.endIndex
        recent.insert(row, at: insertionIndex)
    }

    /// Asks `agentId` what a session in this worktree would offer, through
    /// `session/options`, without starting one, and reports it like a live
    /// session's chips so the model catalog has real values for surfaces
    /// that configure a session before it exists. False when the agent has
    /// no `session/options`, or could not be reached.
    @discardableResult
    public func previewSessionOptions(agentId: String) async -> Bool {
        guard !isDisposed, let spec = ACPLaunchCatalog.spec(for: agentId) else { return false }
        await previousManagerDisposal?.value
        guard !isDisposed else { return false }
        let host = effectiveRemoteHost()
        guard case .ready = await evaluateSetup(for: launchSpecTransformer(spec, true)),
              let resolved = try? await resolvedLaunchSpec(for: spec, host: host),
              let connection = try? connectionFactory(launchSpecTransformer(resolved, true), host, worktreePath)
        else { return false }
        let preview: ACPSessionNewResult?
        do {
            let initialized = try await connection.initialize()
            preview = initialized.sessionCapabilities.supportsOptions
                ? try await connection.sessionOptions(cwd: worktreePath)
                : nil
        } catch {
            preview = nil
        }
        await connection.shutdown()
        guard let preview, !isDisposed else { return false }
        onChipsObserved?(agentId, host, ACPChipState.normalize(
            agentId: agentId,
            availableModels: preview.availableModels,
            currentModel: preview.currentModel,
            availableModes: preview.availableModes,
            currentMode: preview.currentMode,
            configOptions: preview.configOptions
        ))
        return true
    }

    /// `worktreeResolver` maps a listed session's cwd to the Alas worktree
    /// whose path it is, for the linked-worktree scope of the session index.
    public func makeSessionDiscoveryHandle(
        agentId: String,
        worktreeResolver: (@MainActor (String) -> ACPSessionBrowserTarget?)? = nil
    ) async throws -> ACPSessionDiscoveryHandle {
        guard !isDisposed else { throw CancellationError() }
        let activityID = UUID()
        activeDiscoveryHandles.insert(activityID)
        var transferredToHandle = false
        defer {
            if !transferredToHandle { activeDiscoveryHandles.remove(activityID) }
        }
        await previousManagerDisposal?.value
        guard !isDisposed else { throw CancellationError() }
        guard let spec = ACPLaunchCatalog.spec(for: agentId) else {
            throw ACPSessionDiscoveryError.noLaunchSpec(agentId)
        }
        let host = effectiveRemoteHost()
        let setupSpec = launchSpecTransformer(spec, true)
        let setup = await evaluateSetup(for: setupSpec)
        guard case .ready = setup else { throw setup.discoveryError }

        let launchSpec = launchSpecTransformer(try await resolvedLaunchSpec(for: spec, host: host), true)
        let connection = try connectionFactory(launchSpec, host, worktreePath)
        do {
            let initialized = try await connection.initialize()
            guard initialized.sessionCapabilities.supportsList else {
                throw ACPSessionDiscoveryError.listingUnsupported
            }
            transferredToHandle = true
            return ACPSessionDiscoveryHandle(
                worktreeId: worktreeId,
                agentId: agentId,
                cwd: worktreePath,
                persistence: persistence,
                connection: connection,
                capabilities: .init(
                    canLoad: initialized.loadSession,
                    canResume: initialized.sessionCapabilities.supportsResume,
                    canFork: initialized.sessionCapabilities.supportsFork,
                    canDelete: initialized.sessionCapabilities.supportsDelete,
                    canSetTitle: initialized.sessionCapabilities.supportsTitle
                ),
                sessionIndex: initialized.sessionIndex,
                worktreeResolver: worktreeResolver,
                onClosed: { [weak self] in self?.activeDiscoveryHandles.remove(activityID) }
            )
        } catch {
            await connection.shutdown()
            throw error
        }
    }

    /// Returns false for local discovery. SSH deletion uses the session's
    /// fenced helper process, never the unfenced listing connection.
    public func deleteCoordinatedAgentHistory(_ discovered: ACPDiscoveredSession) async throws -> Bool {
        await previousManagerDisposal?.value
        activeSessionDeletionCount += 1
        defer { activeSessionDeletionCount -= 1 }
        guard let host = effectiveRemoteHost(), let coordinator = try coordination() else { return false }
        let existing = try await persistence.loadSession(agentId: discovered.agentId, remoteSessionId: discovered.remoteSessionId)
        let sessionId = existing?.id ?? UUID().uuidString
        let key = RemoteSessionKey(worktreePath: RemotePath.realPath(worktreePath), agentId: discovered.agentId, remoteSessionId: discovered.remoteSessionId)
        if let lease = try await coordinator.observe(sessionId: sessionId, key: key),
           lease.isFresh, let owner = lease.owner, owner != coordinator.owner { throw RemoteSessionUnavailable.ownershipLost }
        if existing != nil {
            try await closeActiveSessionForDeletion(localSessionId: sessionId, agentId: discovered.agentId, remoteSessionId: discovered.remoteSessionId)
            guard await acquireWriterLease(sessionId: sessionId) else { throw RemoteSessionUnavailable.ownershipLost }
        } else {
            let result = try await coordinator.claim(sessionId: sessionId, key: key, proposedProcId: Self.helperACPProcId(sessionId: sessionId), requestedToken: UUID().uuidString)
            guard result.fence != nil else { throw RemoteSessionUnavailable.ownershipLost }
        }
        guard let fence = coordinator.fence(sessionId: sessionId), let lease = coordinator.lease(sessionId: sessionId) else { throw RemoteSessionUnavailable.ownershipLost }
        let localToken = existing == nil ? nil : ownedLeaseTokens[sessionId]
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                guard coordinator.fence(sessionId: sessionId) == fence else { return }
                _ = try? await coordinator.heartbeat(sessionId: sessionId, status: "idle")
                try? await Task.sleep(for: .seconds(5))
            }
        }
        defer { heartbeat.cancel() }
        var connection: ACPConnection?
        func finish() async {
            await connection?.shutdown()
            if let localToken { await releaseWriterLease(sessionId: sessionId, leaseToken: localToken) }
            else { await coordinator.release(sessionId: sessionId, expectedFence: fence) }
        }
        do {
            guard let spec = ACPLaunchCatalog.spec(for: discovered.agentId) else { throw ACPSessionDiscoveryError.noLaunchSpec(discovered.agentId) }
            let setup = await evaluateSetup(for: launchSpecTransformer(spec, true))
            guard case .ready = setup else { throw setup.discoveryError }
            let launch = launchSpecTransformer(try await resolvedLaunchSpec(for: spec, host: host), true)
            guard coordinator.fence(sessionId: sessionId) == fence, coordinator.hasAuthority(sessionId: sessionId) else { throw RemoteSessionUnavailable.ownershipLost }
            guard await coordinator.flush(sessionId: sessionId) else { throw RemoteSessionUnavailable.ownershipLost }
            guard coordinator.fence(sessionId: sessionId) == fence, coordinator.hasAuthority(sessionId: sessionId) else { throw RemoteSessionUnavailable.ownershipLost }
            coordinator.stopPublishing(sessionId: sessionId)
            if let localToken {
                try await persistence.disableReplicaExport(sessionId: sessionId,
                    localFence: .init(sessionId: sessionId, ownerInstance: instanceId, token: localToken))
            }
            try await coordinator.killProc(sessionId: sessionId, expectedFence: fence)
            let deletionConnection: ACPConnection
            if let injectedConnectionFactory { deletionConnection = try injectedConnectionFactory(launch, host, worktreePath) }
            else {
                deletionConnection = try Self.makeDefaultConnection(spec: launch, host: host, worktreePath: worktreePath,
                    sessionId: sessionId, useHelperProc: true, remoteProcId: lease.procId, remoteLeaseFence: fence,
                    protocolSelection: makeProtocolSelection())
            }
            connection = deletionConnection
            let initialized = try await deletionConnection.initialize()
            guard initialized.sessionCapabilities.supportsDelete else { throw ACPSessionDiscoveryError.deletionUnsupported }
            guard try await coordinator.heartbeat(sessionId: sessionId, status: "idle"),
                  coordinator.fence(sessionId: sessionId) == fence else { throw RemoteSessionUnavailable.ownershipLost }
            try await deletionConnection.deleteSession(sessionId: discovered.remoteSessionId)
            try await coordinator.killProc(sessionId: sessionId, expectedFence: fence)
            try await coordinator.delete(sessionId: sessionId, expectedFence: fence)
            await finish()
            return true
        } catch {
            await finish()
            throw error
        }
    }

    @discardableResult
    public func materializeDiscoveredSession(
        _ discovered: ACPDiscoveredSession,
        autoRunDefault: Bool = false,
        origin: ACPSessionOrigin = .agentImported
    ) async -> ACPSessionRow? {
        guard !isDisposed else { return nil }
        activeDiscoveryImportCount += 1
        defer { activeDiscoveryImportCount -= 1 }
        await previousManagerDisposal?.value
        guard !isDisposed else { return nil }
        let discoveredCWD = ACPSessionBrowserPaths.key(discovered.cwd, context: worktreePath)
        let managerCWD = ACPSessionBrowserPaths.key(worktreePath, context: worktreePath)
        guard discovered.worktreeId == worktreeId, discoveredCWD == managerCWD else { return nil }
        if let existing = try? await persistence.loadSession(
            agentId: discovered.agentId,
            remoteSessionId: discovered.remoteSessionId
        ) {
            return existing
        }
        guard discovered.isCompatibleWithAlas else { return nil }

        let now = Int64(Date().timeIntervalSince1970)
        let remoteUpdatedAt = discovered.updatedAt.map { Int64($0.timeIntervalSince1970) } ?? now
        let title = discovered.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let row = ACPSessionRow(
            id: UUID().uuidString,
            agentId: discovered.agentId,
            title: title.isEmpty ? "Agent session" : title,
            titleSource: title.isEmpty ? .placeholder : .provider,
            remoteSessionId: discovered.remoteSessionId,
            origin: origin,
            currentModel: nil,
            currentMode: nil,
            nativeSubagentsDisabled: nativeSubagentsPreference(agentId: discovered.agentId),
            autoRun: autoRunDefault,
            createdAt: remoteUpdatedAt,
            updatedAt: remoteUpdatedAt,
            lastOpenedAt: now,
            archived: false
        )
        do {
#if DEBUG
            await beforeDiscoveryImportForTesting?()
#endif
            try await persistence.upsertSession(row, preserveBrokerState: true)
            try await persistence.resolveReplicaRelations()
            persistedRows[row.id] = row
            replaceRecentRow(row)
            return row
        } catch {
            persistenceError = error.localizedDescription
            return nil
        }
    }

    /// Loads the full persisted `content` for a tool call. Used by the
    /// tool-call card when expanding a message whose in-memory content
    /// was truncated to save memory. Returns nil if the row is gone or
    /// the payload can't be decoded.
    public func reloadFullToolCallContent(sessionId: ACPSession.ID, toolCallId: String) async -> String? {
        await previousManagerDisposal?.value
        return try? await persistence.loadToolCallContent(sessionId: sessionId, toolCallId: toolCallId)
    }

    private static func makeStdioConnection(
        spec: ACPLaunchSpec,
        host: String?,
        worktreePath: String,
        protocolSelection: ACPProtocolSelection
    ) throws -> ACPConnection {
        try makeDefaultConnection(
            spec: spec,
            host: host,
            worktreePath: worktreePath,
            sessionId: nil,
            useHelperProc: false,
            protocolSelection: protocolSelection
        )
    }

    private func resolveStoredBrokerRestore(sessionId: ACPSession.ID) async throws -> ACPBrokerRestoreDescriptor? {
#if DEBUG
        await beforeBrokerRestoreReadForTesting?()
#endif
        await flushPersistence()
        let row = try await persistence.loadSession(id: sessionId)
        try Task.checkCancellation()
        guard row?.runtimeKind == nil || row?.runtimeKind == .v1 else { throw ACPV2PreviewManagerError.viewOnly }
        return try ACPBrokerRestorePolicy.resolve(row: row, supportedVersions: makeProtocolSelection().supportedVersions)
    }

    private func surfaceBrokerRestoreFailure(_ error: any Error, sessionId: ACPSession.ID) {
        let message = error.localizedDescription
        sessions[sessionId]?.lastError = message
        if runners[sessionId] == nil { sessions[sessionId]?.agentState = .failed(message) }
        cancelAutoReconnect(sessionId: sessionId)
    }

    private func permitsStoredBrokerRestore(sessionId: ACPSession.ID) async -> Bool {
        do { _ = try await resolveStoredBrokerRestore(sessionId: sessionId)
        return true }
        catch { surfaceBrokerRestoreFailure(error, sessionId: sessionId)
        return false }
    }

    private func makeProtocolSelection() -> ACPProtocolSelection {
        ACPProtocolSelection(experimentalV2Enabled: experimentalACP2Enabled())
    }

    private func makeBrokerConnection(
        service: ACPBrokerServicing,
        launchSpec: ACPLaunchSpec,
        sessionId: ACPSession.ID,
        session: ACPSession,
        environment: [String: String],
        attempt: AttachmentAttempt,
        startupID: UUID,
        brokerIdOverride: ACPBrokerID? = nil
    ) async throws -> ACPConnection {
#if DEBUG
        await beforeBrokerClientRegistrationForTesting?(brokerIdOverride != nil)
#endif
        let descriptor = try await resolveStoredBrokerRestore(sessionId: sessionId)
        guard !attempt.shutdownRequestedBrokerStartupIDs.contains(startupID),
              !Task.isCancelled,
              isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
        else {
            throw CancellationError()
        }
        let callbackOwnerID = UUID()
        brokerCallbackOwnerIDs[sessionId] = callbackOwnerID
        let connectionOwnerID = attempt.id
        let usesPersistedBrokerNamespace = brokerIdOverride == nil
        let brokerId = brokerIdOverride ?? ACPBrokerID(
            rawValue: descriptor?.brokerId.rawValue ?? Self.defaultBrokerId(for: sessionId)
        )
        // The callback reads the client it belongs to; the runner that will
        // own it is not installed until after initialize.
        let attachingClient = WeakBrokerClientBox()
        let client = ACPBrokerClient(
            service: service,
            brokerId: brokerId,
            sessionId: sessionId,
            command: launchSpec.command,
            args: launchSpec.arguments,
            cwd: session.workingDirectory ?? worktreePath,
            env: environment,
            operationKeyPrefix: "\(instanceId):\(sessionId):\(UUID().uuidString)",
            initialBrokerGeneration: usesPersistedBrokerNamespace
                ? descriptor?.generation
                : nil,
            initialAcknowledgedCursor: usesPersistedBrokerNamespace
                ? (descriptor?.acknowledgedCursor ?? ACPBrokerEventCursor(rawValue: 0))
                : ACPBrokerEventCursor(rawValue: 0),
            onDurableStateChanged: { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.connectionOwnerIDs[sessionId] == connectionOwnerID,
                          self.brokerCallbackOwnerIDs[sessionId] == callbackOwnerID
                    else { return }
                    self.persistACPBrokerState(sessionId: sessionId, state: state)
                }
            },
            onTurnStateChanged: { [weak self] turnState in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.connectionOwnerIDs[sessionId] == connectionOwnerID,
                          self.brokerCallbackOwnerIDs[sessionId] == callbackOwnerID,
                          let session = self.sessions[sessionId]
                    else { return }
                    session.applyBrokerTurnState(
                        turnState, promptInFlight: attachingClient.client?.hasPromptInFlight ?? false)
                    if Self.brokerTurnStateAllowsQueueFlush(turnState) {
                        self.runners[sessionId]?.flushQueueIfIdle()
                    }
                }
            },
            wireContext: descriptor?.wireContext ?? .legacyV1
        )
        attachingClient.client = client
        let connection = ACPConnection(client: client, protocolSelection: makeProtocolSelection())
        guard !attempt.shutdownRequestedBrokerStartupIDs.contains(startupID),
              !Task.isCancelled,
              isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
        else {
            await client.shutdown()
            throw CancellationError()
        }
        attempt.brokerClientStartupID = startupID
        if brokerIdOverride != nil {
            attempt.isolatedBrokerStartupIDs.insert(startupID)
        }
        attempt.brokerClient = client
        attempt.connection = connection
        // The restored queue may still hold a `.pending` item that was
        // `.sending` when the app last quit (see `QueuedPrompt.
        // normalizedAfterRestore()`) — its `brokerOperationKey` didn't
        // change, and the broker may have already completed it before the
        // crash. Register it before start() so that replay can't have its
        // completion cursor acked past before the queue flusher (which only
        // runs once this function returns and the runner is registered)
        // gets a chance to claim it. A negotiating fork has the same replay
        // gap: its stable startup key must be protected until attach calls
        // `session/fork` and persists the final mechanism.
        var awaitedOperationKeys = session.queue.map(\.brokerOperationKey)
        var negotiatingForkOperationKey: String?
        if let fork = session.forkRecord,
           fork.phase == .negotiatingNative,
           let source = try await persistence.loadSession(id: fork.sourceSessionID),
           let sourceRemoteSessionID = source.remoteSessionId,
           !sourceRemoteSessionID.isEmpty {
            guard !attempt.shutdownRequestedBrokerStartupIDs.contains(startupID),
                  !Task.isCancelled,
                  isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
            else {
                throw CancellationError()
            }
            let operationKey = Self.brokerStartupOperationKey(
                sessionId: sessionId,
                method: "session/fork",
                remoteSessionId: sourceRemoteSessionID
            )
            awaitedOperationKeys.append(operationKey)
            negotiatingForkOperationKey = operationKey
        }
        client.preRegisterAwaitedOperationKeys(awaitedOperationKeys)
        guard !attempt.shutdownRequestedBrokerStartupIDs.contains(startupID),
              !Task.isCancelled,
              isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
        else {
            await client.shutdown()
            throw CancellationError()
        }
        do {
            let opened = try await client.start()
            guard !attempt.shutdownRequestedBrokerStartupIDs.contains(startupID),
                  !Task.isCancelled,
                  isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
            else {
                throw CancellationError()
            }
            if session.markQueuedPromptsUncertain(
                afterBrokerGeneration: opened.snapshot.metadata.generation
            ) {
                persistQueue(for: session)
            }
        } catch {
            // `open` may reveal a completed fork in its operation snapshot
            // before the following replay fails. Preserve that terminal
            // classification across this construction boundary: otherwise
            // the caller sees an ordinary launch failure and durably selects
            // transcript fallback even when the native fork already exists.
            let terminalOutcome = negotiatingForkOperationKey.flatMap {
                client.terminalOutcome(forPreRegisteredOperationKey: $0)
            }
            if attempt.shutdownRequestedBrokerStartupIDs.contains(startupID) || Task.isCancelled {
                await client.shutdown()
            } else {
                Task { await client.detach() }
            }
            if let terminalOutcome {
                throw ACPBrokerDurableCompletionReplayError(
                    outcome: terminalOutcome,
                    underlying: error
                )
            }
            throw error
        }
        guard !attempt.shutdownRequestedBrokerStartupIDs.contains(startupID),
              !Task.isCancelled,
              isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
              connectionOwnerIDs[sessionId] == connectionOwnerID,
              brokerCallbackOwnerIDs[sessionId] == callbackOwnerID
        else {
            if attempt.shutdownRequestedBrokerStartupIDs.contains(startupID) || Task.isCancelled {
                await client.shutdown()
            } else {
                Task { await client.detach() }
            }
            throw CancellationError()
        }
        session.applyBrokerTurnState(client.currentTurnState, promptInFlight: client.hasPromptInFlight)
        return connection
    }

    private func makeBrokerConnectionWithRecovery(
        launchSpec: ACPLaunchSpec,
        sessionId: ACPSession.ID,
        session: ACPSession,
        environment: [String: String],
        attempt: AttachmentAttempt
    ) async throws -> ACPConnection {
        _ = try await resolveStoredBrokerRestore(sessionId: sessionId)
        if attempt.requiresFreshBrokerNamespace {
            guard let serviceFactory = isolatedBrokerServiceFactory ?? brokerServiceFactory else {
                throw ACPBrokerStartupTimedOutError()
            }
            return try await makeIsolatedBrokerConnection(
                launchSpec: launchSpec,
                sessionId: sessionId,
                session: session,
                environment: environment,
                attempt: attempt,
                serviceFactory: serviceFactory
            )
        }
        guard let brokerServiceFactory else { throw ACPBrokerStartupTimedOutError() }
        let serviceOutcome = await runBoundedValue(timeout: attachmentStartupTimeout) {
            try await brokerServiceFactory()
        }
        let service: ACPBrokerServicing
        switch serviceOutcome {
        case .succeeded(let serviceValue):
            service = serviceValue
        case .failed(let error):
            throw error
        case .timedOut:
            return try await makeIsolatedBrokerConnection(
                launchSpec: launchSpec,
                sessionId: sessionId,
                session: session,
                environment: environment,
                attempt: attempt
            )
        }

        let startupID = UUID()
        let connectionOutcome = await runBoundedValue(timeout: attachmentStartupTimeout) {
            try await self.makeBrokerConnection(
                service: service,
                launchSpec: launchSpec,
                sessionId: sessionId,
                session: session,
                environment: environment,
                attempt: attempt,
                startupID: startupID
            )
        }
        switch connectionOutcome {
        case .succeeded(let connection):
            return connection
        case .failed(let error):
            throw error
        case .timedOut:
            await shutdownBrokerClient(for: attempt, startupID: startupID, isolated: false)
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                throw CancellationError()
            }
            return try await makeIsolatedBrokerConnection(
                launchSpec: launchSpec,
                sessionId: sessionId,
                session: session,
                environment: environment,
                attempt: attempt
            )
        }
    }

    private func makeIsolatedBrokerConnection(
        launchSpec: ACPLaunchSpec,
        sessionId: ACPSession.ID,
        session: ACPSession,
        environment: [String: String],
        attempt: AttachmentAttempt,
        serviceFactory: ACPBrokerServiceFactory? = nil
    ) async throws -> ACPConnection {
        _ = try await resolveStoredBrokerRestore(sessionId: sessionId)
        guard let serviceFactory = serviceFactory ?? isolatedBrokerServiceFactory else {
            throw ACPBrokerStartupTimedOutError()
        }
        let serviceOutcome = await runBoundedValue(timeout: attachmentStartupTimeout) {
            try await serviceFactory()
        }
        let service: ACPBrokerServicing
        switch serviceOutcome {
        case .succeeded(let serviceValue):
            service = serviceValue
        case .failed(let error):
            throw error
        case .timedOut:
            throw ACPBrokerStartupTimedOutError()
        }
        let startupID = UUID()
        let connectionOutcome = await runBoundedValue(timeout: attachmentStartupTimeout) {
            try await self.makeBrokerConnection(
                service: service,
                launchSpec: launchSpec,
                sessionId: sessionId,
                session: session,
                environment: environment,
                attempt: attempt,
                startupID: startupID,
                brokerIdOverride: ACPBrokerID(rawValue: "fallback-\(UUID().uuidString)")
            )
        }
        switch connectionOutcome {
        case .succeeded(let connection):
            return connection
        case .failed(let error):
            throw error
        case .timedOut:
            await shutdownBrokerClient(for: attempt, startupID: startupID, isolated: true)
            throw ACPBrokerStartupTimedOutError()
        }
    }

    private func shutdownBrokerClient(
        for attempt: AttachmentAttempt,
        startupID: UUID,
        isolated: Bool
    ) async {
        attempt.shutdownRequestedBrokerStartupIDs.insert(startupID)
#if DEBUG
        await afterBrokerClientShutdownRequestedForTesting?(isolated)
#endif
        guard attempt.brokerClientStartupID == startupID,
              let client = attempt.brokerClient
        else { return }
        _ = await runBounded(timeout: restartTeardownTimeout) {
            await client.shutdown()
        }
    }

    private static func defaultBrokerId(for sessionId: ACPSession.ID) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let sanitized = sessionId.map { allowed.contains($0) ? $0 : "_" }
        return String(("local-" + String(sanitized)).prefix(160))
    }

    private static func brokerStartupOperationKey(
        sessionId: ACPSession.ID,
        method: String,
        remoteSessionId: String? = nil
    ) -> String {
        if let remoteSessionId, !remoteSessionId.isEmpty {
            return "startup:\(sessionId):\(method):\(remoteSessionId)"
        }
        return "startup:\(sessionId):\(method)"
    }

    @discardableResult
    private func downgradeNegotiatingForkToTranscript(session: ACPSession) async throws -> Bool {
        guard var fork = session.forkRecord, fork.phase == .negotiatingNative else { return false }
        do {
            try await finalizeForkAsTranscript(session: session, fork: &fork, reason: nil)
        } catch {
            persistenceError = error.localizedDescription
            throw ACPForkFallbackPersistenceError(underlying: error)
        }
        return true
    }

    /// Durably settles a negotiating fork as a transcript import. A targeted
    /// fork always records why it wasn't forked natively at its message:
    /// `reason`, or `.unavailable` when the fallback wasn't about the message.
    private func finalizeForkAsTranscript(
        session: ACPSession,
        fork: inout ACPSessionForkRecord,
        reason: ACPForkPointFailure?
    ) async throws {
        var forkPoint = fork.forkPoint
        forkPoint?.outcome = .unmatched(reason ?? .unavailable)
        try await persistence.finalizeFork(
            targetSessionID: session.id,
            mechanism: .transcriptTransfer,
            remoteSessionID: nil,
            forkPoint: forkPoint
        )
        fork.phase = .ready
        fork.mechanism = .transcriptTransfer
        fork.contextDeliveryPending = true
        fork.forkPoint = forkPoint
        session.forkRecord = fork
    }

    private func surfaceForkFallbackPersistenceFailure(
        _ error: any Error,
        on session: ACPSession
    ) {
        let message = (error as? ACPForkFallbackPersistenceError)?.localizedDescription
            ?? ACPForkFallbackPersistenceError(underlying: error).localizedDescription
        session.lastError = message
        session.contextRecoveryStatus = nil
        session.agentState = .failed(message)
    }

    private func releaseReplayedForkCompletionForTranscriptFallback(
        targetSessionID: ACPSession.ID,
        sourceRemoteSessionID: String,
        connection: ACPConnection,
        sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities
    ) async {
        guard let brokerClient = connection.client as? ACPBrokerClient else { return }
        let operationKey = Self.brokerStartupOperationKey(
            sessionId: targetSessionID,
            method: "session/fork",
            remoteSessionId: sourceRemoteSessionID
        )
        guard let replayed = brokerClient.replayedCompletion(
            forPreRegisteredOperationKey: operationKey
        ) else {
            return
        }
        if replayed.outcome.error == nil,
           let result = replayed.outcome.result,
           let forked = try? JSONDecoder().decode(
               ACPSessionNewResult.self,
               from: result.data
           ),
           !forked.sessionId.isEmpty {
            try? await closeRemoteSession(
                id: forked.sessionId,
                using: connection,
                sessionCapabilities: sessionCapabilities
            )
        }
        replayed.acknowledgeDurableConsumption()
    }

    private func startTranscriptFallbackSession(
        targetSessionID: ACPSession.ID,
        sourceRemoteSessionID: String,
        attempt: AttachmentAttempt,
        connection: ACPConnection,
        sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities,
        wireMCPServers: [ACPMCPServer]
    ) async throws -> ACPSessionNewResult {
        await releaseReplayedForkCompletionForTranscriptFallback(
            targetSessionID: targetSessionID,
            sourceRemoteSessionID: sourceRemoteSessionID,
            connection: connection,
            sessionCapabilities: sessionCapabilities
        )
        do {
            let startupConfigOptions = await startupConfigOptions(
                for: targetSessionID, cwd: worktreePath, using: connection, sessionCapabilities: sessionCapabilities)
            let result = try await performRemoteSessionCreation(
                for: attempt,
                using: connection,
                sessionCapabilities: sessionCapabilities
            ) {
                try await connection.newSession(
                    cwd: worktreePath,
                    mcpServers: wireMCPServers,
                    configOptions: startupConfigOptions,
                    brokerOperationKey: Self.brokerStartupOperationKey(
                        sessionId: targetSessionID,
                        method: "session/new"
                    )
                )
            }
            await releaseReplayedForkCompletionForTranscriptFallback(
                targetSessionID: targetSessionID,
                sourceRemoteSessionID: sourceRemoteSessionID,
                connection: connection,
                sessionCapabilities: sessionCapabilities
            )
            return result
        } catch {
            await releaseReplayedForkCompletionForTranscriptFallback(
                targetSessionID: targetSessionID,
                sourceRemoteSessionID: sourceRemoteSessionID,
                connection: connection,
                sessionCapabilities: sessionCapabilities
            )
            throw error
        }
    }

    private func startForkTarget(
        session: ACPSession,
        fork: ACPSessionForkRecord,
        initialized: ACPInitializeOutcome,
        attempt: AttachmentAttempt,
        connection: ACPConnection,
        wireMCPServers: [ACPMCPServer]
    ) async throws -> (result: ACPSessionNewResult, createdFreshRemoteSession: Bool) {
        var fork = fork
        // The fork point is read only from the saved record: a durable fork
        // key replayed with a different payload is rejected by the broker.
        let forkPoint = fork.forkPoint
        // An adapter that can't cut where this fork was planned (an older
        // version, or another agent build) never sees the target.
        // A cursor fork needs no `forkPoint` support: an agent that no longer
        // holds the cursor refuses it, which imports the conversation.
        let forkPointUnsupported = forkPoint.map {
            $0.cursorId == nil && initialized.forkPoint?.boundary != $0.boundary
        } ?? false
        let canAttemptNativeFork = !forkPointUnsupported
            && initialized.sessionCapabilities.supportsFork
            && connection.client.providesDurableOperationKeyDeduplication
        let source = canAttemptNativeFork
            ? try await persistence.loadSession(id: fork.sourceSessionID)
            : nil
        let sourceRemoteSessionID = source?.remoteSessionId
        let forkOperationKey = sourceRemoteSessionID.flatMap { remoteSessionID in
            remoteSessionID.isEmpty ? nil : Self.brokerStartupOperationKey(
                sessionId: session.id,
                method: "session/fork",
                remoteSessionId: remoteSessionID
            )
        }
        let hasReplayedForkCompletion = if let forkOperationKey,
                                           let brokerClient = connection.client as? ACPBrokerClient {
            brokerClient.replayedCompletion(
                forPreRegisteredOperationKey: forkOperationKey
            ) != nil
        } else {
            false
        }
        let sourceRunner = runners[fork.sourceSessionID]
        let nativeForkBarrierAcquired = canAttemptNativeFork && !hasReplayedForkCompletion
            ? await sourceRunner?.beginNativeForkBarrier() ?? false
            : false
        defer {
            if nativeForkBarrierAcquired {
                sourceRunner?.endNativeForkBarrier()
            }
        }
        if nativeForkBarrierAcquired {
            await sourceRunner?.flushPersistence()
        }
        // With the source idle and persisted: an untargeted fork needs the
        // boundary to still be the source's head; a targeted one needs the
        // targeted message unchanged, and later items to check the echo.
        var laterSourceItemIDs: Set<String> = []
        let sourceBoundaryMatches: Bool
        if !canAttemptNativeFork {
            sourceBoundaryMatches = false
        } else if let forkPoint {
            let storedSource = try await persistence.loadMessages(sessionId: fork.sourceSessionID)
            // A row that no longer decodes can't be checked either.
            if let later = try? ACPSessionForkSourceCheck.laterItemIDs(
                storedMessages: storedSource,
                boundarySequence: fork.sourceBoundarySequence,
                target: forkPoint.target,
                boundary: forkPoint.boundary
            ) {
                laterSourceItemIDs = later
                sourceBoundaryMatches = true
            } else {
                sourceBoundaryMatches = false
            }
        } else {
            sourceBoundaryMatches = try await persistence.latestMessageSeq(sessionId: fork.sourceSessionID)
                == fork.sourceBoundarySequence
        }
        let hasNativeForkAuthority = if hasReplayedForkCompletion {
            true
        } else if nativeForkBarrierAcquired,
                  let sourceRunner,
                  runners[fork.sourceSessionID] === sourceRunner {
            await sourceRunner.confirmNativeForkBarrier()
        } else {
            false
        }
        if canAttemptNativeFork,
           hasNativeForkAuthority,
           let sourceRemoteSessionID,
           !sourceRemoteSessionID.isEmpty,
           sourceBoundaryMatches {
            let result: ACPSessionNewResult
            let startupConfigOptions = await startupConfigOptions(
                for: session.id, cwd: worktreePath, using: connection,
                sessionCapabilities: initialized.sessionCapabilities)
            do {
                result = try await performRemoteSessionCreation(
                    for: attempt,
                    using: connection,
                    sessionCapabilities: initialized.sessionCapabilities
                ) {
                    let forked = try await connection.forkSession(
                        cwd: worktreePath,
                        sessionId: sourceRemoteSessionID,
                        mcpServers: wireMCPServers,
                        forkPoint: forkPoint?.target,
                        cursorId: forkPoint?.cursorId,
                        configOptions: startupConfigOptions,
                        brokerOperationKey: Self.brokerStartupOperationKey(
                            sessionId: session.id,
                            method: "session/fork",
                            remoteSessionId: sourceRemoteSessionID
                        )
                    )
                    // Newer Claude adapters only copy the transcript and
                    // answer with a bare id; the fork isn't live, and has no
                    // modes or options, until it is resumed. ACP allows a bare
                    // answer from a live fork, so other agents are left alone.
                    guard session.agentId == ACPManagedAdapterDescriptor.claude.agentID,
                          forked.isBareSessionID,
                          initialized.sessionCapabilities.supportsResume
                    else {
                        return forked
                    }
                    do {
                        // Where the fork was cut is only on the fork answer.
                        return try await connection.resumeSession(
                            cwd: worktreePath,
                            sessionId: forked.sessionId,
                            mcpServers: wireMCPServers,
                            configOptions: startupConfigOptions,
                            brokerOperationKey: Self.brokerStartupOperationKey(
                                sessionId: session.id,
                                method: "session/resume",
                                remoteSessionId: forked.sessionId
                            )
                        ).withForkPoint(forked.forkPoint)
                    } catch {
                        // The transcript fallback below starts another
                        // session; don't leave this fork behind.
                        try? await closeRemoteSession(
                            id: forked.sessionId,
                            using: connection,
                            sessionCapabilities: initialized.sessionCapabilities
                        )
                        throw error
                    }
                }
            } catch {
                // A successful durable broker completion must retry the
                // stable fork key so its returned session can be persisted.
                // A terminal JSON-RPC completion is equally durable, but it
                // selects transcript fallback and its replayed cursor must be
                // consumed there. A plain transport error may have happened
                // before the broker accepted the send and also falls back.
                if error is CancellationError || error is ACPCodexHooksBrokerMismatchError { throw error }
                let durableReplay = error as? ACPBrokerDurableCompletionReplayError
                if let durableReplay, durableReplay.outcome.error == nil {
                    throw error
                }
                let fallbackError: any Error
                if let terminalError = durableReplay?.outcome.error {
                    fallbackError = ACPClientError.jsonrpc(terminalError)
                } else {
                    fallbackError = error
                }
                // A refused target is imported, never retried as a fork of
                // the whole session.
                try await finalizeForkAsTranscript(
                    session: session,
                    fork: &fork,
                    reason: ACPForkPointFailure.rejection(from: fallbackError)
                )
                connection.acknowledgeDurableSessionResponses()
                await releaseReplayedForkCompletionForTranscriptFallback(
                    targetSessionID: session.id,
                    sourceRemoteSessionID: sourceRemoteSessionID,
                    connection: connection,
                    sessionCapabilities: initialized.sessionCapabilities
                )
                if ACPAuthFailure.message(from: fallbackError) != nil {
                    throw fallbackError
                }
                let fallback = try await startTranscriptFallbackSession(
                    targetSessionID: session.id,
                    sourceRemoteSessionID: sourceRemoteSessionID,
                    attempt: attempt,
                    connection: connection,
                    sessionCapabilities: initialized.sessionCapabilities,
                    wireMCPServers: wireMCPServers
                )
                return (fallback, true)
            }

            var matchedForkPoint: ACPSessionForkPoint?
            if var forkPoint, let cursorMatch = forkPoint.cursorMatch {
                forkPoint.outcome = cursorMatch
                matchedForkPoint = forkPoint
            } else if var forkPoint {
                switch ACPForkPointVerifier.verify(
                    echo: result.forkPoint,
                    target: forkPoint.target,
                    boundary: forkPoint.boundary,
                    laterSourceItemIDs: laterSourceItemIDs
                ) {
                case .success(let echo):
                    forkPoint.outcome = .matched(echo)
                    matchedForkPoint = forkPoint
                case .failure(let reason):
                    // A fork cut elsewhere, or not known to be cut at the
                    // target, could hold the whole session: discard it.
                    await closeTrackedRemoteSessionResult(
                        result,
                        sessionId: session.id,
                        attempt: attempt,
                        using: connection,
                        sessionCapabilities: initialized.sessionCapabilities
                    )
                    try await finalizeForkAsTranscript(session: session, fork: &fork, reason: reason)
                    connection.acknowledgeDurableSessionResponses()
                    let fallback = try await startTranscriptFallbackSession(
                        targetSessionID: session.id,
                        sourceRemoteSessionID: sourceRemoteSessionID,
                        attempt: attempt,
                        connection: connection,
                        sessionCapabilities: initialized.sessionCapabilities,
                        wireMCPServers: wireMCPServers
                    )
                    return (fallback, true)
                }
            }

            do {
                try await persistence.finalizeFork(
                    targetSessionID: session.id,
                    mechanism: .nativeACP,
                    remoteSessionID: result.sessionId,
                    forkPoint: matchedForkPoint
                )
            } catch {
                await closeTrackedRemoteSessionResult(
                    result,
                    sessionId: session.id,
                    attempt: attempt,
                    using: connection,
                    sessionCapabilities: initialized.sessionCapabilities
                )
                do {
                    try await finalizeForkAsTranscript(session: session, fork: &fork, reason: nil)
                    connection.acknowledgeDurableSessionResponses()
                } catch {
                    persistenceError = error.localizedDescription
                }
                throw error
            }
            fork.phase = .ready
            fork.mechanism = .nativeACP
            fork.contextDeliveryPending = false
            if let matchedForkPoint { fork.forkPoint = matchedForkPoint }
            session.forkRecord = fork
            session.markAsAgentForked()
            if var row = persistedRows[session.id] {
                row.remoteSessionId = result.sessionId
                row.origin = .agentForked
                persistedRows[session.id] = row
                replaceRecentRow(row)
            }
            connection.acknowledgeDurableSessionResponses()
            return (result, false)
        }

        // A targeted fork says why it wasn't forked at its message: the agent
        // couldn't cut there or the message changed; any other fallback (no
        // durable connection, source runner or lease) saves `.unavailable`.
        let fallbackReason: ACPForkPointFailure? = if forkPointUnsupported {
            .unsupported
        } else if hasNativeForkAuthority, sourceRemoteSessionID?.isEmpty == false, !sourceBoundaryMatches {
            .sourceChanged
        } else {
            nil
        }
        try await finalizeForkAsTranscript(session: session, fork: &fork, reason: fallbackReason)
        if let source = try await persistence.loadSession(id: fork.sourceSessionID),
           let sourceRemoteSessionID = source.remoteSessionId,
           !sourceRemoteSessionID.isEmpty {
            let result = try await startTranscriptFallbackSession(
                targetSessionID: session.id,
                sourceRemoteSessionID: sourceRemoteSessionID,
                attempt: attempt,
                connection: connection,
                sessionCapabilities: initialized.sessionCapabilities,
                wireMCPServers: wireMCPServers
            )
            return (result, true)
        }
        let startupConfigOptions = await startupConfigOptions(
            for: session.id, cwd: worktreePath, using: connection, sessionCapabilities: initialized.sessionCapabilities)
        let result = try await performRemoteSessionCreation(
            for: attempt,
            using: connection,
            sessionCapabilities: initialized.sessionCapabilities
        ) {
            try await connection.newSession(
                cwd: worktreePath,
                mcpServers: wireMCPServers,
                configOptions: startupConfigOptions,
                brokerOperationKey: Self.brokerStartupOperationKey(
                    sessionId: session.id,
                    method: "session/new"
                )
            )
        }
        return (result, true)
    }

    private static func brokerTurnStateAllowsQueueFlush(_ turnState: ACPBrokerTurnState) -> Bool {
        switch turnState {
        // Older brokers report awaiting input for a child's request outside
        // any turn; the runner's own state checks still hold the queue while
        // a turn really waits.
        case .idle, .completed, .ambiguous, .unknown, .awaitingInput:
            return true
        case .sending, .streaming, .cancelling:
            return false
        }
    }

    private static func makeDefaultConnection(
        spec: ACPLaunchSpec,
        host: String?,
        worktreePath: String,
        sessionId: ACPSession.ID?,
        useHelperProc: Bool,
        remoteProcId: String? = nil,
        remoteLeaseFence: RemoteSessionFence? = nil,
        onRemoteLeaseLost: @escaping @MainActor @Sendable () async -> Void = {},
        initialHelperProcOffsets: RemoteHelperACPTransport.OutputOffsets? = nil,
        onFreshHelperProcSpawn: @escaping @MainActor @Sendable () async -> Void = {},
        onHelperProcOffsetsChanged: @escaping @MainActor @Sendable (RemoteHelperACPTransport.OutputOffsets) -> Void = { _ in },
        onHelperProcReattached: @escaping @MainActor @Sendable () -> Void = {},
        protocolSelection: ACPProtocolSelection = .init()
    ) throws -> ACPConnection {
        let client: ACPStdioClient
        if let host, useHelperProc, let sessionId {
            let transport = RemoteHelperACPTransport(
                host: host,
                procId: remoteProcId ?? helperACPProcId(sessionId: sessionId),
                command: spec.command,
                arguments: spec.arguments,
                cwd: worktreePath,
                environment: ACPProcessEnvironment.remoteOverridesForACP(extra: spec.extraEnv),
                pathPrefixDirectories: spec.remoteNodeBinDirectory.map { [$0] } ?? [],
                initialOutputOffsets: initialHelperProcOffsets,
                onFreshProcSpawn: onFreshHelperProcSpawn,
                onReattached: onHelperProcReattached,
                onOutputOffsetsChanged: onHelperProcOffsetsChanged,
                leaseFence: remoteLeaseFence,
                onLeaseLost: onRemoteLeaseLost
            )
            client = ACPStdioClient(transport: RemotePathStrippingTransport(host: host, inner: transport))
        } else if let host {
            let invocation = ACPRemoteLaunch.channelInvocation(
                host: host,
                worktreePath: worktreePath,
                command: spec.command,
                arguments: spec.arguments,
                environment: ACPProcessEnvironment.remoteOverridesForACP(extra: spec.extraEnv),
                nodeBinDirectory: spec.remoteNodeBinDirectory
            )
            // Keep ssh's parent environment intact for SSH_AUTH_SOCK,
            // HOME, and any host-specific connection configuration.
            client = ACPStdioClient(transport: RemotePathStrippingTransport(
                host: host,
                inner: JSONRPCStdioTransport(
                    executable: URL(fileURLWithPath: invocation.executable),
                    arguments: invocation.args,
                    environment: nil,
                    framing: .newline,
                    replaceEnv: true
                )
            ))
        } else if spec.command.hasPrefix("/") {
            client = try ACPStdioClient(
                executable: URL(fileURLWithPath: spec.command),
                arguments: spec.arguments,
                environment: ACPProcessEnvironment.sanitizedForACP(extra: spec.extraEnv))
        } else {
            client = try ACPStdioClient(
                executable: URL(fileURLWithPath: "/usr/bin/env"),
                arguments: [spec.command] + spec.arguments,
                environment: ACPProcessEnvironment.sanitizedForACP(extra: spec.extraEnv))
        }
        try client.start()
        return ACPConnection(client: client, protocolSelection: protocolSelection)
    }

    private static func helperACPProcId(sessionId: ACPSession.ID) -> String {
        let allowed = sessionId.map { char -> Character in
            if char.isLetter || char.isNumber || char == "-" || char == "_" {
                return char
            }
            return "-"
        }
        return "acp-" + String(allowed)
    }

    private static func helperProcOffsets(from row: ACPSessionRow?) -> RemoteHelperACPTransport.OutputOffsets? {
        guard let row else { return nil }
        let stdout = row.helperProcStdoutOffset.flatMap { $0 >= 0 ? UInt64($0) : nil }
        let stderr = row.helperProcStderrOffset.flatMap { $0 >= 0 ? UInt64($0) : nil }
        guard stdout != nil || stderr != nil else { return nil }
        return RemoteHelperACPTransport.OutputOffsets(stdout: stdout, stderr: stderr)
    }

    private static func sqliteOffset(_ offset: UInt64) -> Int64? {
        guard offset <= UInt64(Int64.max) else { return nil }
        return Int64(offset)
    }
}

// MARK: - Writer lease + heartbeat

extension ACPSessionManager {
    private func waitForTeardown(sessionId: ACPSession.ID) async {
        guard teardownCounts[sessionId, default: 0] > 0 else { return }
        await withCheckedContinuation { continuation in
            teardownWaiters[sessionId, default: []].append(continuation)
        }
    }

    private enum BoundedOperationOutcome {
        case succeeded
        case failed(any Error)
        case timedOut
    }

    private enum BoundedValueOutcome<Value: Sendable>: Sendable {
        case succeeded(Value)
        case failed(any Error)
        case timedOut
    }

    private struct ACPBrokerStartupTimedOutError: LocalizedError {
        var errorDescription: String? {
            "The local ACP broker did not respond in time. Try again to start a fresh connection."
        }

        public init() {
        }
    }

    private enum SessionDisposalError: LocalizedError {
        case timedOut

        var errorDescription: String? {
            "Timed out while closing the adapter session."
        }
    }

    /// Seconds after which a lease whose owner stopped heart-beating is
    /// considered abandoned and reclaimable.
    public static let leaseStaleAfter: Int64 = 15

    /// Attempt to become the writer for `sessionId`. Returns true if we
    /// now hold the lease. Idempotent for a lease we already own.
    @discardableResult
    public func acquireWriterLease(sessionId: ACPSession.ID) async -> Bool {
        guard await permitsStoredBrokerRestore(sessionId: sessionId) else { return false }
        await flushPersistence()
        let now = Int64(Date().timeIntervalSince1970)
        let requestedToken = ownedLeaseTokens[sessionId] ?? UUID().uuidString
        do {
            guard let lease = try await persistence.claimLease(
                sessionId: sessionId,
                instanceId: instanceId,
                pid: pid,
                now: now,
                staleAfter: Self.leaseStaleAfter,
                leaseToken: requestedToken
            ) else {
                let current = try? await persistence.loadLease(sessionId: sessionId)
                observedLeases[sessionId] = current
                _ownedLeases.remove(sessionId)
                ownedLeaseTokens.removeValue(forKey: sessionId)
                return false
            }
            observedLeases[sessionId] = lease
            _ownedLeases.insert(sessionId)
            ownedLeaseTokens[sessionId] = lease.token
            guard try await acquireRemoteAuthority(sessionId: sessionId, lease: lease) else {
                await releaseWriterLease(sessionId: sessionId, leaseToken: lease.token)
                return false
            }
            return true
        } catch {
            persistenceError = error.localizedDescription
            await releaseWriterLease(sessionId: sessionId, leaseToken: requestedToken)
            if ownedLeaseTokens[sessionId] == requestedToken {
                _ownedLeases.remove(sessionId)
                ownedLeaseTokens.removeValue(forKey: sessionId)
            }
            return false
        }
    }

    private func acquireWriterLease(
        sessionId: ACPSession.ID,
        attempt: AttachmentAttempt,
        session: ACPSession
    ) async -> Bool {
        do { _ = try await resolveStoredBrokerRestore(sessionId: sessionId) }
        catch {
            attempt.brokerRestoreBlocked = true
            surfaceBrokerRestoreFailure(error, sessionId: sessionId)
            return false
        }
        await flushPersistence()
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
            return false
        }
        let now = Int64(Date().timeIntervalSince1970)
        let requestedToken = attempt.leaseToken ?? UUID().uuidString
        attempt.leaseToken = requestedToken
        do {
            guard let lease = try await persistence.claimLease(
                sessionId: sessionId,
                instanceId: instanceId,
                pid: pid,
                now: now,
                staleAfter: Self.leaseStaleAfter,
                leaseToken: requestedToken,
                replaceOwnedToken: true
            ) else {
                let current = try? await persistence.loadLease(sessionId: sessionId)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                    return false
                }
                observedLeases[sessionId] = current
                _ownedLeases.remove(sessionId)
                ownedLeaseTokens.removeValue(forKey: sessionId)
                return false
            }
            attempt.leaseToken = lease.token
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                await releaseWriterLease(sessionId: sessionId, leaseToken: lease.token)
                return false
            }
            observedLeases[sessionId] = lease
            _ownedLeases.insert(sessionId)
            ownedLeaseTokens[sessionId] = lease.token
            guard try await acquireRemoteAuthority(sessionId: sessionId, lease: lease),
                  isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                await releaseWriterLease(sessionId: sessionId, leaseToken: lease.token)
                return false
            }
            return true
        } catch {
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                return false
            }
            if error is ACPBrokerRestoreError {
                attempt.brokerRestoreBlocked = true
                surfaceBrokerRestoreFailure(error, sessionId: sessionId)
            }
            persistenceError = error.localizedDescription
            await releaseWriterLease(sessionId: sessionId, leaseToken: requestedToken)
            if ownedLeaseTokens[sessionId] == requestedToken {
                _ownedLeases.remove(sessionId)
                ownedLeaseTokens.removeValue(forKey: sessionId)
            }
            return false
        }
    }

    public func releaseWriterLease(sessionId: ACPSession.ID) async {
        await releaseWriterLease(sessionId: sessionId, leaseToken: ownedLeaseTokens[sessionId])
    }

    private func releaseWriterLease(
        sessionId: ACPSession.ID,
        attempt: AttachmentAttempt
    ) async {
        guard let leaseToken = attempt.leaseToken
        else { return }
        await releaseWriterLease(sessionId: sessionId, leaseToken: leaseToken)
        attempt.leaseToken = nil
    }

    private func releaseWriterLease(
        sessionId: ACPSession.ID,
        leaseToken: String?
    ) async {
        guard let leaseToken else { return }
        await flushAllPersistence()
        if ownedLeaseTokens[sessionId] == leaseToken, let coordinator = remoteCoordinator,
           let fence = coordinator.fence(sessionId: sessionId), fence.token == leaseToken {
            if await coordinator.flush(sessionId: sessionId) {
                do {
                    try await coordinator.killProc(sessionId: sessionId, expectedFence: fence)
                    await coordinator.release(sessionId: sessionId, expectedFence: fence)
                } catch {
                    coordinator.stopPublishing(sessionId: sessionId)
                    coordinator.markUnavailable(sessionId: sessionId)
                }
            }
        }
        if ownedLeaseTokens[sessionId] == leaseToken, effectiveRemoteHost() != nil {
            try? await persistence.disableReplicaExport(sessionId: sessionId,
                localFence: .init(sessionId: sessionId, ownerInstance: instanceId, token: leaseToken))
        }
        do {
            try await persistence.releaseLease(
                sessionId: sessionId,
                instanceId: instanceId,
                leaseToken: leaseToken
            )
        } catch {
            persistenceError = error.localizedDescription
        }
        if ownedLeaseTokens[sessionId] == leaseToken {
            stopHeartbeat(sessionId: sessionId)
            _ownedLeases.remove(sessionId)
            ownedLeaseTokens.removeValue(forKey: sessionId)
            observedLeases[sessionId] = nil
        }
        if isDisposed, _ownedLeases.isEmpty { remoteCoordinator?.shutdown() }
    }

    /// True when this session is open here and the latest observed lease is
    /// owned by another live instance.
    public func isMirror(sessionId: ACPSession.ID) -> Bool {
        if effectiveRemoteHost() != nil { return remoteCoordinator?.hasAuthority(sessionId: sessionId) != true }
        if _ownedLeases.contains(sessionId) { return false }
        guard let observed = observedLeases[sessionId] else {
            return isAwaitingInitialLeaseObservation(sessionId: sessionId)
        }
        guard let lease = observed else { return false }
        return lease.ownerInstance != instanceId
            && ACPProcessLiveness.pidAlive(lease.pid)
            && lease.heartbeatAt >= Int64(Date().timeIntervalSince1970) - Self.leaseStaleAfter
    }

    public func showsTakeoverBanner(sessionId: ACPSession.ID) -> Bool {
        // Missing authority also covers setup failures and unavailable helpers.
        // Only an observed foreign owner warrants offering a takeover.
        if effectiveRemoteHost() != nil {
            return remoteCoordinator?.isForeignMirror(sessionId: sessionId) == true
        }
        return isMirror(sessionId: sessionId)
    }

    private func isAwaitingInitialLeaseObservation(sessionId: ACPSession.ID) -> Bool {
        guard let session = sessions[sessionId],
              session.restoredFromPersistence
        else { return false }
        return session.hydrationState == .loading || session.agentState == .spawning
    }

    /// True when the latest off-main lease read observed a different live
    /// owner. This never performs SQLite work on the main actor.
    private func anotherLiveInstanceOwnsLease(sessionId: ACPSession.ID) -> Bool {
        guard let observed = observedLeases[sessionId], let lease = observed else { return false }
        return lease.ownerInstance != instanceId
            && ACPProcessLiveness.pidAlive(lease.pid)
            && lease.heartbeatAt >= Int64(Date().timeIntervalSince1970) - Self.leaseStaleAfter
    }

    private func leaseFence(sessionId: ACPSession.ID) -> ACPSessionLeaseFence? {
        guard _ownedLeases.contains(sessionId),
              let token = ownedLeaseTokens[sessionId] else { return nil }
        return ACPSessionLeaseFence(
            sessionId: sessionId,
            ownerInstance: instanceId,
            token: token
        )
    }

    /// Whether the instance currently writing this mirrored session is
    /// actively streaming (drives the mirror's busy spinner). Reads the
    /// lease status written by the owner's heartbeat.
    public func mirrorIsBusy(sessionId: ACPSession.ID) -> Bool {
        if let coordinator = remoteCoordinator, coordinator.isForeignMachine(sessionId: sessionId) {
            return coordinator.lease(sessionId: sessionId)?.status == "busy"
        }
        guard let observed = observedLeases[sessionId], let lease = observed else { return false }
        return lease.status == "busy"
    }

    /// One heartbeat tick for an owned session. Returns true if the
    /// caller should stand down (we lost the lease to another instance).
    /// Side effects: refreshes our heartbeat when we still own the row. A
    /// missing or differently owned row fails closed and requests stand-down.
    // exposed for tests
    @discardableResult
    public func heartbeatTick(sessionId: ACPSession.ID) async -> Bool {
        guard _ownedLeases.contains(sessionId), let leaseToken = ownedLeaseTokens[sessionId],
              !Task.isCancelled else { return false }
        let now = Int64(Date().timeIntervalSince1970)
        do {
            let loadedLease = try await persistence.loadLease(sessionId: sessionId)
            guard ownedLeaseTokens[sessionId] == leaseToken, !Task.isCancelled else { return false }
            guard let lease = loadedLease else {
                observedLeases[sessionId] = nil
                return true
            }
            observedLeases[sessionId] = lease
            if lease.ownerInstance != instanceId || lease.token != leaseToken {
                return true   // taken over → stand down
            }
            // Still ours — refresh heartbeat + status.
            let status = runners[sessionId]?.session.transcript.streamingState == .streaming
                ? "busy" : "idle"
            try await persistence.refreshHeartbeat(
                sessionId: sessionId, instanceId: instanceId, now: now, status: status)
            guard ownedLeaseTokens[sessionId] == leaseToken, !Task.isCancelled else { return false }
            if let coordinator = try coordination() {
                return try await !coordinator.heartbeat(sessionId: sessionId, status: remoteWriterStatus(sessionId: sessionId))
            }
            return false
        } catch {
            guard ownedLeaseTokens[sessionId] == leaseToken, !Task.isCancelled else { return false }
            persistenceError = error.localizedDescription
            if error.isRemoteSessionLeaseLoss { return true }
            return false
        }
    }

    private func startHeartbeat(sessionId: ACPSession.ID) {
        guard let leaseToken = ownedLeaseTokens[sessionId] else { return }
        if heartbeatTaskTokens[sessionId] == leaseToken,
           let task = _heartbeatTasks[sessionId], !task.isCancelled { return }
        _heartbeatTasks[sessionId]?.cancel()
        heartbeatTaskTokens[sessionId] = leaseToken
        _heartbeatTasks[sessionId] = Task { @MainActor [weak self] in
            // Refresh immediately so the just-claimed lease doesn't rely on
            // the first 5s tick (a slow initialize/newSession could otherwise
            // let the heartbeat age past leaseStaleAfter mid-attach).
            guard let self, !Task.isCancelled,
                  self.ownedLeaseTokens[sessionId] == leaseToken else { return }
            if await self.heartbeatTick(sessionId: sessionId) {
                await self.standDown(sessionId: sessionId, leaseToken: leaseToken)
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)   // 5s
                guard !Task.isCancelled, self.ownedLeaseTokens[sessionId] == leaseToken else { return }
                let shouldStandDown = await self.heartbeatTick(sessionId: sessionId)
                if shouldStandDown {
                    await self.standDown(sessionId: sessionId, leaseToken: leaseToken)
                }
            }
        }
    }

    private func stopHeartbeat(sessionId: ACPSession.ID) {
        _heartbeatTasks.removeValue(forKey: sessionId)?.cancel()
        heartbeatTaskTokens.removeValue(forKey: sessionId)
    }

    // MARK: - Writer watch (prompt stand-down on takeover ping)

    /// Subscribe to the change notifier while we own a session so a
    /// takeover ping triggers an immediate ownership re-check and stand-down
    /// rather than waiting up to 5 s for the heartbeat.
    private func startWriterWatch(sessionId: ACPSession.ID) {
        guard writerWatchTokens[sessionId] == nil,
              let leaseToken = ownedLeaseTokens[sessionId]
        else { return }
        let token = changeNotifier.subscribe { [weak self] in
            // The Darwin notifier delivers off the main thread; hop back.
            Task { @MainActor [weak self] in
                self?.scheduleWriterOwnershipCheck(sessionId: sessionId, leaseToken: leaseToken)
            }
        }
        writerWatchTokens[sessionId] = token
        let delegatedMessageToken = delegatedMessageNotifier.subscribe { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self._ownedLeases.contains(sessionId) else { return }
                self.onDelegatedMessageAvailable?(sessionId)
            }
        }
        delegatedMessageWatchTokens[sessionId] = delegatedMessageToken
    }

    private func scheduleWriterOwnershipCheck(sessionId: ACPSession.ID, leaseToken: String) {
        writerWatchDebounce[sessionId]?.cancel()
        writerWatchDebounce[sessionId] = Task { @MainActor [weak self] in
            // 100 ms coalesce window: the writer itself posts a ping on every
            // persist, so we debounce to avoid checking on each of those.
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self,
                  self._ownedLeases.contains(sessionId),
                  self.ownedLeaseTokens[sessionId] == leaseToken
            else { return }
            if await self.heartbeatTick(sessionId: sessionId) {
                await self.standDown(sessionId: sessionId, leaseToken: leaseToken)
            }
        }
    }

    private func stopWriterWatch(sessionId: ACPSession.ID) {
        if let t = writerWatchTokens.removeValue(forKey: sessionId) { changeNotifier.unsubscribe(t) }
        if let t = delegatedMessageWatchTokens.removeValue(forKey: sessionId) {
            delegatedMessageNotifier.unsubscribe(t)
        }
        writerWatchDebounce.removeValue(forKey: sessionId)?.cancel()
    }

    /// Wake the active owner of this worktree to drain delegated messages.
    /// This uses a dedicated channel so normal transcript persistence does not
    /// trigger inbox scans.
    public func notifyDelegatedMessagesAvailable() {
        delegatedMessageNotifier.post()
    }

    // MARK: - Test accessors for writer watch

    /// True when a writer-watch change-notifier subscription is active for
    /// `sessionId`. Used by tests to verify start/stop symmetry.
    public func writerWatchActiveForTest(sessionId: ACPSession.ID) -> Bool {
        writerWatchTokens[sessionId] != nil
    }

    // MARK: - Takeover (mirror seizes writer role)

    /// Explicit user takeover from a mirror: seize the lease, nudge the
    /// previous owner to notice (via the change ping), then attach as the
    /// writer (re-attaching to the remote session via session/load inside
    /// `attach`). The previous owner stands down when its heartbeat sees
    /// it no longer owns the lease (within ~5s).
    @discardableResult
    public func takeOver(sessionId: ACPSession.ID) async -> Bool {
        guard !isDisposed, let takeoverSession = sessions[sessionId] else { return false }
        takeoverSession.nextPromptWorkCount += 1
        defer { takeoverSession.nextPromptWorkCount -= 1 }
        let takeoverAttemptID = UUID()
        takeoverAttemptIDs[sessionId] = takeoverAttemptID
        guard await permitsStoredBrokerRestore(sessionId: sessionId), !isDisposed,
              sessions[sessionId] === takeoverSession, takeoverAttemptIDs[sessionId] == takeoverAttemptID else {
            if takeoverAttemptIDs[sessionId] == takeoverAttemptID { takeoverAttemptIDs.removeValue(forKey: sessionId) }
            return false
        }
        // A client with a stale view can ask to take over what this instance
        // already drives. Seizing again would tear down the live agent and
        // re-attach, stranding a prompt sent meanwhile.
        if isWriter(for: sessionId), await confirmedWriterLease(for: sessionId) {
            guard !isDisposed, sessions[sessionId] === takeoverSession,
                  takeoverAttemptIDs[sessionId] == takeoverAttemptID else { return false }
            takeoverAttemptIDs.removeValue(forKey: sessionId)
            return true
        }
        guard !isDisposed, !Task.isCancelled, sessions[sessionId] === takeoverSession,
              takeoverAttemptIDs[sessionId] == takeoverAttemptID else { return false }
        let now = Int64(Date().timeIntervalSince1970)
        let requestedToken = UUID().uuidString
        let lease: ACPSessionLease
        var remoteTakeoverFence: RemoteSessionFence?
        var committedTakeover = false
        defer {
            if !committedTakeover, let fence = remoteTakeoverFence, let coordinator = remoteCoordinator {
                Task { try? await coordinator.release(fence: fence) }
            }
        }
        do {
            if let coordinator = try coordination() {
                coordinator.stopPublishing(sessionId: sessionId)
                guard let row = try await persistence.loadSession(id: sessionId) else { throw ACPSessionReplicaError.missingSession }
                _ = try ACPBrokerRestorePolicy.resolve(row: row, supportedVersions: makeProtocolSelection().supportedVersions)
                guard !isDisposed, !Task.isCancelled, sessions[sessionId] === takeoverSession,
                      takeoverAttemptIDs[sessionId] == takeoverAttemptID else { throw CancellationError() }
                let key = RemoteSessionKey(worktreePath: RemotePath.realPath(worktreePath), agentId: row.agentId, remoteSessionId: row.remoteSessionId)
                let result = try await coordinator.claim(sessionId: sessionId, key: key,
                                                         proposedProcId: row.recoveryProcId ?? Self.helperACPProcId(sessionId: sessionId),
                                                         requestedToken: requestedToken, seize: true)
                guard let fence = result.fence else { throw RemoteSessionUnavailable.ownershipLost }
                remoteTakeoverFence = fence
            }
            lease = try await persistence.seizeLease(
                sessionId: sessionId,
                instanceId: instanceId,
                pid: pid,
                now: now,
                leaseToken: requestedToken
            )
        } catch {
            if let remoteTakeoverFence { await remoteCoordinator?.release(sessionId: sessionId, expectedFence: remoteTakeoverFence) }
            if takeoverAttemptIDs[sessionId] == takeoverAttemptID {
                takeoverAttemptIDs.removeValue(forKey: sessionId)
            }
            persistenceError = error.localizedDescription
            return false
        }
        guard !isDisposed, takeoverAttemptIDs[sessionId] == takeoverAttemptID else {
            try? await persistence.releaseLease(
                sessionId: sessionId,
                instanceId: instanceId,
                leaseToken: lease.token
            )
            return false
        }
        guard let session = sessions[sessionId] else {
            takeoverAttemptIDs.removeValue(forKey: sessionId)
            try? await persistence.releaseLease(
                sessionId: sessionId,
                instanceId: instanceId,
                leaseToken: lease.token
            )
            return false
        }
        _ownedLeases.insert(sessionId)
        ownedLeaseTokens[sessionId] = lease.token
        observedLeases[sessionId] = lease
        startHeartbeat(sessionId: sessionId)
        do {
            if let coordinator = remoteCoordinator, let remoteLease = coordinator.lease(sessionId: sessionId),
               let fence = remoteTakeoverFence {
                cancelAutoReconnect(sessionId: sessionId)
                let previousAttempt = supersedeAttachmentAttempt(for: sessionId)
                let previousRunner = runners.removeValue(forKey: sessionId)
                recordUnreportedUsage(of: previousRunner)
                connectionOwnerIDs[sessionId] = nil
                retireBuiltInMCPAttachment(sessionId: sessionId)
                brokerCallbackOwnerIDs[sessionId] = nil
                previousRunner?.stop()
                previousAttempt?.connectionShutdownRequested = true
                if let previousRunner {
                    await previousRunner.flushPersistence()
                    await previousRunner.connection.shutdown()
                }
                if let connection = previousAttempt?.connection, connection !== previousRunner?.connection {
                    await connection.shutdown()
                }
                try await coordinator.syncMirror(sessionId: sessionId, lease: remoteLease, persistence: persistence,
                                                 localFence: .init(sessionId: sessionId, ownerInstance: instanceId, token: lease.token)) { [weak self] in
                    self?.takeoverAttemptIDs[sessionId] == takeoverAttemptID
                }
                try await coordinator.killProc(sessionId: sessionId, expectedFence: fence)
                await resetHelperProcOffsets(sessionId: sessionId)
            }
        } catch {
            persistenceError = error.localizedDescription
            await releaseWriterLease(sessionId: sessionId, leaseToken: lease.token)
            return false
        }
        changeNotifier.post()
        startWriterWatch(sessionId: sessionId)
        // Refresh the cached remoteSessionId from the store so the re-attach
        // uses session/load (resuming the existing agent conversation) rather
        // than session/new (creating a fresh one). A mirror opened before the
        // writer persisted remote_session_id can have a stale/nil in-memory id.
        let row = try? await persistence.loadSession(id: sessionId)
        guard takeoverAttemptIDs[sessionId] == takeoverAttemptID else { return false }
        guard sessions[sessionId] === session else {
            try? await persistence.releaseLease(
                sessionId: sessionId,
                instanceId: instanceId,
                leaseToken: lease.token
            )
            return false
        }
        if let row, let remote = row.remoteSessionId, !remote.isEmpty {
            persistedRows[sessionId] = row
            session.remoteSessionId = remote
        }
        // Queue writes don't post a change notification, so a mirror's
        // in-memory queue can be stale at takeover time.
        let queue = (try? await persistence.loadQueue(sessionId: sessionId)) ?? []
        guard takeoverAttemptIDs[sessionId] == takeoverAttemptID else { return false }
        guard sessions[sessionId] === session else {
            try? await persistence.releaseLease(
                sessionId: sessionId,
                instanceId: instanceId,
                leaseToken: lease.token
            )
            return false
        }
        session.restoreQueue(queue, markLegacySendingUncertain: true)
        takeoverRestoredQueueIDs[sessionId] = Set(queue.map(\.id))
        // Block immediate sends while the final mirror snapshot catches the
        // cached transcript up to the store before writer attach.
        session.agentState = .spawning
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshMirror(sessionId: sessionId)
            if self.takeoverAttemptIDs[sessionId] == takeoverAttemptID {
                self.takeoverRestoredQueueIDs.removeValue(forKey: sessionId)
            }
#if DEBUG
            await self.beforeTakeoverAttachForTesting?(sessionId)
#endif
            guard self.takeoverAttemptIDs[sessionId] == takeoverAttemptID,
                  self.sessions[sessionId] === session else { return }
            self.endMirroring(sessionId: sessionId)
            session.agentState = .idle
            await self.attach(to: sessionId, freshlyCreated: false)
            if self.takeoverAttemptIDs[sessionId] == takeoverAttemptID {
                self.takeoverAttemptIDs.removeValue(forKey: sessionId)
            }
        }
        committedTakeover = true
        return true
    }

    /// Relinquish the writer role we just lost to a takeover: cancel any
    /// in-flight prompt, tear down the runner/agent, and become a mirror.
    private func standDown(sessionId: ACPSession.ID, leaseToken: String) async {
        guard _ownedLeases.contains(sessionId), ownedLeaseTokens[sessionId] == leaseToken else { return }
        endReviewTurn(sessionId: sessionId)
        v2PreviewOwners[sessionId]?.owner.withdraw()
        invalidateHookReview(sessionId: sessionId, retire: true)
        retireBuiltInMCPAttachment(sessionId: sessionId)
        stopHeartbeat(sessionId: sessionId)
        stopWriterWatch(sessionId: sessionId)
        remoteCoordinator?.markUnavailable(sessionId: sessionId)
        remoteCoordinator?.stopPublishing(sessionId: sessionId)
        _ownedLeases.remove(sessionId)
        ownedLeaseTokens.removeValue(forKey: sessionId)
        pendingModel.removeValue(forKey: sessionId)
        pendingMode.removeValue(forKey: sessionId)
        pendingConfigOptionValues.removeValue(forKey: sessionId)
        discardDeferredConfigOptionUpdates(for: sessionId)
        discardDeferredModelModeUpdates(for: sessionId)
        let runner = runners.removeValue(forKey: sessionId)
        recordUnreportedUsage(of: runner)
        runner?.invalidateActivePrompt()
        runner?.stop()
        cancelAutoReconnect(sessionId: sessionId)
        elicitationCoordinators.removeValue(forKey: sessionId)?.stop()
        if let session = sessions[sessionId] {
            session.agentState = .idle
            session.clearConnectionRecovery()
            session.transcript.streamingState = .idle
        }
        // Every cache mutation above happens before suspension. A later claim
        // gets a new token; this teardown can only touch its captured old one.
        let fence = ACPSessionLeaseFence(sessionId: sessionId, ownerInstance: instanceId, token: leaseToken)
        // Queued writes still carry this local fence even though remote
        // authority is gone. Preserve them before retiring the local lease.
        await runner?.flushPersistence()
        try? await persistence.disableReplicaExport(sessionId: sessionId, localFence: fence)
        try? await persistence.releaseLease(sessionId: sessionId, instanceId: instanceId, leaseToken: leaseToken)
        await runner?.connection.detach()
        if sessions[sessionId] != nil, !_ownedLeases.contains(sessionId),
           runners[sessionId] == nil, attachingSessions[sessionId] == nil {
            beginMirroring(sessionId: sessionId)
        }
    }

    // MARK: - Test accessors

    /// True once `shutdownBackgroundTasks` has been called. In-flight attach
    /// coroutines check this flag at their pre-commit guard to avoid
    /// registering a runner on a disposed manager.
    public func isDisposedForTest() -> Bool { isDisposed }

    public func ownsLeaseForTest(sessionId: ACPSession.ID) async -> Bool {
        (try? await persistence.loadLease(sessionId: sessionId))?.ownerInstance == instanceId
    }

    /// True while an `attach` coroutine holds the lease for `sessionId`
    /// but has not yet registered a runner. Used by tests to verify that
    /// `releaseAllOwnedLeases` skips attaching sessions.
    public func isAttachingForTest(_ sessionId: ACPSession.ID) -> Bool {
        attachingSessions[sessionId] != nil
    }

    public func heartbeatTickForTest(sessionId: ACPSession.ID) async -> Bool {
        await heartbeatTick(sessionId: sessionId)
    }

    /// True when a mirror poll task is active for `sessionId`. Used by
    /// tests to verify that eviction cancels the poll.
    public func mirrorPollActiveForTest(sessionId: ACPSession.ID) -> Bool {
        mirrorPoll[sessionId] != nil
    }

    public func mirrorPollIntervalNanosForTest(sessionId: ACPSession.ID) -> UInt64 {
        mirrorPollIntervalNanos(sessionId: sessionId)
    }
}

// MARK: - Mirror (read-only follower)

extension ACPSessionManager {
    /// Start mirroring a session owned by another instance: subscribe to
    /// the change ping (debounced) and run a slow poll backstop. Never
    /// spawns a runner.
    public func beginMirroring(sessionId: ACPSession.ID) {
        guard sessions[sessionId] != nil else { return }
        guard mirrorTokens[sessionId] == nil else { return }
        let token = changeNotifier.subscribe { [weak self] in
            // The Darwin notifier delivers off the main thread; hop back.
            Task { @MainActor [weak self] in
                self?.scheduleMirrorRefresh(sessionId: sessionId)
            }
        }
        mirrorTokens[sessionId] = token
        startMirrorPoll(sessionId: sessionId)
        mirrorDebounce[sessionId]?.cancel()
        mirrorDebounce[sessionId] = Task { [weak self] in await self?.refreshMirror(sessionId: sessionId) }
    }

    /// Shows a session that another process holds as its agent's
    /// `_session/read` reports it, until the next attach or a detach. It runs
    /// on connections of its own, so the failed attach's teardown stays as
    /// it is. A history that needs a whole replay goes to a new follower,
    /// whose view replaces the shown one once its first read succeeds.
    private func startFollowing(_ session: ACPSession, cwd: String) {
        let sessionId = session.id
        guard followTasks[sessionId] == nil, let remoteId = session.remoteSessionId else { return }
        followTasks[sessionId] = Task { @MainActor [weak self] in
            var shown: ACPSessionFollower?
            while !Task.isCancelled {
                guard let self, !self.isDisposed, self.sessions[sessionId] === session,
                      session.heldElsewhere != nil else { break }
                if let follower = await self.makeFollower(of: session, remoteId: remoteId, cwd: cwd) {
                    await follower.run(remoteSessionId: remoteId, cwd: cwd, pollInterval: self.followerPollInterval) {
                        guard !Task.isCancelled else { return }
                        let previous = shown
                        shown = follower
                        session.followedView = follower.view
                        if let previous { Task { await self.retire(previous, sessionId: sessionId) } }
                    }
                    if shown !== follower { await self.retire(follower, sessionId: sessionId) }
                }
                try? await Task.sleep(for: self.followerPollInterval)
            }
            if let shown {
                if let self { await self.retire(shown, sessionId: sessionId) } else { await shown.stop() }
            }
        }
    }

    private func retire(_ follower: ACPSessionFollower, sessionId: ACPSession.ID) async {
        followConnections[sessionId]?.removeAll { $0 === follower.connection }
        await follower.stop()
    }

    private func makeFollower(of session: ACPSession, remoteId: String, cwd: String) async -> ACPSessionFollower? {
        guard let spec = ACPLaunchCatalog.spec(for: session.agentId) else { return nil }
        let host = effectiveRemoteHost()
        guard let resolved = try? await resolvedLaunchSpec(for: spec, host: host),
              let connection = try? connectionFactory(launchSpecTransformer(resolved, true), host, cwd)
        else { return nil }
        guard !Task.isCancelled else {
            await connection.shutdown()
            return nil
        }
        followConnections[session.id, default: []].append(connection)
        guard let initialized = try? await connection.initialize(), connection.negotiatedSessionRead,
              !Task.isCancelled
        else {
            followConnections[session.id]?.removeAll { $0 === connection }
            await connection.shutdown()
            return nil
        }
        let view = ACPSession(id: session.id, agentId: session.agentId, worktreeId: session.worktreeId, title: session.title)
        view.remoteSessionId = remoteId
        // Nothing is stored to reload a trimmed tool output from.
        view.transcript.keepsHiddenToolOutput = true
        // As an attach does, so a replay shows what this connection negotiated.
        view.sessionCapabilities = initialized.sessionCapabilities
        view.forkPoint = initialized.forkPoint
        view.diffPatch = initialized.diffPatch
        view.planFile = initialized.planFile
        view.sessionFailure = initialized.sessionFailure
        view.agentFileChangeReport = initialized.agentFileChangeReport
        let runner = ACPSessionRunner(
            session: view, connection: connection, sessionId: session.id, worktreePath: cwd,
            persistence: persistence, persistedMessageCount: 0, canWrite: { false })
        return ACPSessionFollower(view: view, connection: connection, runner: runner)
    }

    private func stopFollowing(sessionId: ACPSession.ID) {
        followTasks.removeValue(forKey: sessionId)?.cancel()
        sessions[sessionId]?.followedView = nil
        for connection in followConnections.removeValue(forKey: sessionId) ?? [] {
            Task { await connection.shutdown() }
        }
    }

    public func endMirroring(sessionId: ACPSession.ID) {
        remoteCoordinator?.invalidateMirror(sessionId: sessionId)
        if let t = mirrorTokens.removeValue(forKey: sessionId) { changeNotifier.unsubscribe(t) }
        mirrorDebounce.removeValue(forKey: sessionId)?.cancel()
        mirrorPoll.removeValue(forKey: sessionId)?.cancel()
        inFlightMirrorRefreshes.removeValue(forKey: sessionId)?.cancel()
        dirtyMirrorRefreshes.remove(sessionId)
        mirrorMessageSnapshots.removeValue(forKey: sessionId)
    }

    /// Cancel every background task owned by this manager — mirror
    /// subscriptions/pollers (which have no runner and so are never reached
    /// by `detach`) and heartbeats. Called when the worktree's manager is
    /// disposed so nothing keeps waking after the manager is dropped.
    ///
    /// NOTE: does NOT release leases. Call `releaseAllOwnedLeases()` AFTER
    /// all runner connections have been shut down (`detach` loops in
    /// `disposeACPManager`) so a freed lease is never claimable while the
    /// old agent process is still alive.
    /// Remote publication remains alive until the final lease release has
    /// drained the stopped runners' persistence.
    public func shutdownBackgroundTasks() {
        prepareForDisposal()
        for (_, task) in _heartbeatTasks { task.cancel() }
        _heartbeatTasks.removeAll()
        heartbeatTaskTokens.removeAll()
    }

    /// Stop incoming work before sequential teardown begins.
    /// Remote writer heartbeats end with their lease release, not with preparation.
    public func prepareForDisposal() {
        isDisposed = true   // must be first: in-flight attach resumes after this and checks the flag
        endAllReviewTurns()
        for entry in v2PreviewOwners.values { entry.owner.prepareForEnd() }
        for sid in Array(hookReviewOwners.keys) { invalidateHookReview(sessionId: sid, retire: true) }
        for sid in Array(builtInMCPAttachments.keys) { retireBuiltInMCPAttachment(sessionId: sid) }
        for session in sessions.values {
            session.nextPromptActivity.send()
            session.nextPromptTeardown.send()
        }
        for sid in Array(mirrorTokens.keys) { endMirroring(sessionId: sid) }
        for sid in Array(followTasks.keys) { stopFollowing(sessionId: sid) }
        for sid in Array(writerWatchTokens.keys) { stopWriterWatch(sessionId: sid) }
        if effectiveRemoteHost() == nil {
            for (_, task) in _heartbeatTasks { task.cancel() }
            _heartbeatTasks.removeAll()
            heartbeatTaskTokens.removeAll()
        }
    }

    /// Release every lease this manager still owns. Call AFTER runner
    /// connections are shut down so a freed lease is never claimable while
    /// the old agent is still alive.
    ///
    /// Sessions that are still in the pre-runner attach window (`attachingSessions`)
    /// are intentionally skipped: their `attach` defer releases the lease AFTER
    /// `connection.shutdown`, preserving the correct teardown order. The lease
    /// is never leaked — it is either released by the attach defer on abort, or
    /// goes stale in 15 s if the attach coroutine is permanently wedged.
    public func releaseAllOwnedLeases() async {
        for sid in Array(_ownedLeases) where attachingSessions[sid] == nil {
            await releaseWriterLease(sessionId: sid)
        }
        if isDisposed, _ownedLeases.isEmpty { remoteCoordinator?.shutdown() }
    }

    private func scheduleMirrorRefresh(sessionId: ACPSession.ID) {
        mirrorDebounce[sessionId]?.cancel()
        mirrorDebounce[sessionId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ACPMirrorRefreshPolicy.debounceNanos)
            guard !Task.isCancelled else { return }
            await self?.refreshMirror(sessionId: sessionId)
        }
    }

    private func wakeVisibleMirror(sessionId: ACPSession.ID) {
        guard mirrorTokens[sessionId] != nil else { return }
        startMirrorPoll(sessionId: sessionId)
        mirrorDebounce[sessionId]?.cancel()
        mirrorDebounce[sessionId] = Task { [weak self] in await self?.refreshMirror(sessionId: sessionId) }
    }

    private func startMirrorPoll(sessionId: ACPSession.ID) {
        mirrorPoll[sessionId]?.cancel()
        mirrorPoll[sessionId] = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.mirrorPollIntervalNanos(sessionId: sessionId)
                    ?? ACPMirrorRefreshPolicy.inactivePollNanos
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { return }
                await self?.refreshMirror(sessionId: sessionId)
            }
        }
    }

    private func mirrorPollIntervalNanos(sessionId: ACPSession.ID) -> UInt64 {
        (visibleSessionCounts[sessionId] ?? 0) > 0
            ? ACPMirrorRefreshPolicy.activePollNanos
            : ACPMirrorRefreshPolicy.inactivePollNanos
    }

    /// Re-read mirror state from SQLite and apply it into the cached mirror
    /// session. SQLite reads and JSON decode run through the hydrator actor
    /// when available; the main actor only materialises the visible tail.
    public func refreshMirror(sessionId: ACPSession.ID) async {
        guard legacyRuntimeAllowed(sessionId) else { await hydrateIfNeeded(id: sessionId)
        return }
        if let existing = inFlightMirrorRefreshes[sessionId] {
            dirtyMirrorRefreshes.insert(sessionId)
            await existing.value
            return
        }
        final class TaskHandle { var task: Task<Void, Never>? }
        let handle = TaskHandle()
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, let me = handle.task, self.inFlightMirrorRefreshes[sessionId] == me {
                    self.inFlightMirrorRefreshes[sessionId] = nil
                    self.dirtyMirrorRefreshes.remove(sessionId)
                }
            }
            guard let self else { return }
            repeat {
                self.dirtyMirrorRefreshes.remove(sessionId)
                await self.runMirrorRefresh(sessionId: sessionId)
            } while self.dirtyMirrorRefreshes.remove(sessionId) != nil
                && self.sessions[sessionId] != nil
                && !Task.isCancelled
        }
        handle.task = task
        inFlightMirrorRefreshes[sessionId] = task
        await task.value
    }

    /// `runMirrorRefresh` reads through the hydrator, which opens its own
    /// SQLite connection to the same file this Mac's own writer connection
    /// uses — a transient busy/lock error under concurrent access is
    /// expected occasionally, not a sign the data is actually unreadable,
    /// so it's worth a couple of quick retries before giving up rather than
    /// leaving the mirror silently unrefreshed until the next trigger.
    private func retryingTransientPersistenceFailure<T>(
        attempts: Int = 3, _ operation: () async throws -> T
    ) async throws -> T {
        for attempt in 1..<attempts {
            do {
                return try await operation()
            } catch {
                try? await Task.sleep(nanoseconds: 20_000_000 * UInt64(attempt))
            }
        }
        return try await operation()
    }

    private func runMirrorRefresh(sessionId: ACPSession.ID) async {
        guard let session = sessions[sessionId] else { return }
        let result: HydrationResult
        do {
            if let coordinator = try coordination() {
                let key = try await remoteKey(sessionId: sessionId)
                // Unbound records are addressed by their claimed process/fence,
                // not by the ambiguous (worktree, agent, nil) tuple.
                if key.remoteSessionId != nil,
                   let lease = try await coordinator.observe(sessionId: sessionId, key: key),
                   !coordinator.isPublishing(sessionId: sessionId) {
                    try await coordinator.syncMirror(sessionId: sessionId, lease: lease, persistence: persistence,
                                                     localFence: leaseFence(sessionId: sessionId)) { [weak self, weak session] in
                        self?.sessions[sessionId] === session && self?.isDisposed == false
                    }
                }
            }
            result = try await retryingTransientPersistenceFailure {
                try await self.persistence.mirrorSnapshot(sessionId: sessionId)
            }
            observedLeases[sessionId] = try await retryingTransientPersistenceFailure {
                try await self.persistence.loadLease(sessionId: sessionId)
            }
        } catch {
            return
        }
        let previousSnapshot = mirrorMessageSnapshots[sessionId]
        let comparison = await Task.detached(priority: .userInitiated) {
            let snapshot = result.messages.map(\.mirrorFingerprint)
            return ACPMirrorSnapshotComparison(
                snapshot: snapshot,
                delta: previousSnapshot.map {
                    ACPMirrorMessageDelta.compare(previous: $0, current: snapshot)
                }
            )
        }.value
        guard !Task.isCancelled, sessions[sessionId] === session else { return }
        syncMirrorSessionMetadata(result.row, to: session, recentRows: result.recent)
        // Always sync the queue — it can change (drain/clear) with no new
        // transcript rows, so this must run before any early-return below.
        session.deliveredQueuedPromptIDs = result.deliveredQueuedPromptIDs
        // A prompt submitted during a takeover's final refresh may not have reached the store
        // yet; the store's copy would drop it. Only those: a cached item the store lacks may have
        // been removed by the previous writer.
        let unpersisted = takeoverRestoredQueueIDs[sessionId].map { restored in
            session.queue.filter { item in
                !restored.contains(item.id) && !result.queue.contains { $0.id == item.id }
            }
        } ?? []
        session.restoreQueue(
            result.queue + unpersisted,
            markLegacySendingUncertain: true,
            persistedUsageLimit: result.row.usageLimit
        )
        scheduleScheduledQueueReconnect(sessionId: sessionId)
        // Before the early returns below: a mirror's child transcripts come
        // only from the store, so every refresh has to carry them.
        Self.restoreSubagents(from: result, in: session)
        mirrorMessageSnapshots[sessionId] = comparison.snapshot
        if result.wireMessages.isEmpty {
            if !session.transcript.messages.isEmpty { _ = replaceTranscriptWithTail([], in: session, markCompletedBoundary: false) }
            return
        }
        if applyMirrorSnapshotToHydratedTranscript(result.messages, delta: comparison.delta, in: session) {
            return
        }
        let tailStart = replaceTranscriptWithTail(
            result.messages,
            in: session,
            markCompletedBoundary: false)
        applyRememberedTranscriptScrollWindow(to: session, messageIndexOffset: tailStart)
        scheduleBackfillIfNeeded(
            olderMessages: Array(result.messages.prefix(tailStart)),
            sessionId: sessionId,
            session: session)
    }

    /// Once the initial tail-first load has finished, keep the full transcript
    /// mounted across mirror refreshes. Replacing it with the tail and
    /// backfilling the prefix again makes the task pill disappear whenever the
    /// current plan sits outside the tail window, and briefly collapses the
    /// scroll document on every persisted streaming update.
    private func applyMirrorSnapshotToHydratedTranscript(
        _ messages: [ACPHydratedMessage],
        delta: ACPMirrorMessageDelta?,
        in session: ACPSession
    ) -> Bool {
        let transcript = session.transcript
        guard transcript.messageIndexOffset == 0,
              !transcript.messages.isEmpty,
              !transcript.isBackfillingOlderMessages
        else { return false }

        let existing = transcript.messages
        guard let delta, delta.previousCount == existing.count else { return false }
        guard let changedRange = delta.changedRange else { return true }

        if messages.count == existing.count {
            for index in changedRange where messages.indices.contains(index) {
                let message = messages[index].wire.toMessage(preservingIdentityFrom: transcript.messages[index])
                if !message.matches(transcript.messages[index])
                    || transcript.createdAt(forMessageAt: index) != messages[index].createdAt {
                    session.replaceTranscriptMessage(
                        at: index,
                        with: message,
                        createdAt: messages[index].createdAt
                    )
                }
            }
            return true
        }

        if messages.count > existing.count, changedRange.lowerBound >= existing.count {
            for index in existing.count..<messages.count {
                session.appendMirroredTranscriptMessage(
                    messages[index].wire.toMessage(),
                    createdAt: messages[index].createdAt
                )
            }
            return true
        }

        var refreshed: [ACPMessage] = []
        refreshed.reserveCapacity(messages.count)
        for (index, hydrated) in messages.enumerated() {
            if existing.indices.contains(index) {
                refreshed.append(hydrated.wire.toMessage(preservingIdentityFrom: existing[index]))
            } else {
                refreshed.append(hydrated.wire.toMessage())
            }
        }
        let createdAts = messages.map(\.createdAt)
        let timestampsUnchanged = messages.count == existing.count
            && createdAts.indices.allSatisfy { index in
                transcript.createdAt(forMessageAt: index) == createdAts[index]
            }
        if refreshed.count == existing.count,
           zip(refreshed, existing).allSatisfy({ $0.matches($1) }),
           timestampsUnchanged {
            return true
        }
        session.replaceTranscriptMessages(refreshed, createdAts: createdAts)
        return true
    }

    private func syncMirrorSessionMetadata(
        _ row: ACPSessionRow,
        to session: ACPSession,
        recentRows: [ACPSessionRow]? = nil
    ) {
        persistedRows[row.id] = row
        let titleChanged = session.title != row.title || session.titleSource != row.titleSource
        session.title = row.title
        session.titleSource = row.titleSource
        session.currentModel = row.currentModel
        session.currentMode = row.currentMode
        session.autoRunEnabled = row.autoRun
        session.authStatus = row.authStatus
        session.pendingMCPPreamble = row.mcpPreamblePending
        session.mcpPreambleSent = row.mcpPreambleSent
        session.directTurnInFlight = row.directTurnInFlight
        // `usageLimit` is restored with the queue (see the caller), not here,
        // so it is never published ahead of its resume item.
        // Mirrors never run their own attach, so the persisted suggestions
        // list is the ONLY source for their pills and chips. A fresh list
        // wins over an empty one; the writer's newer list replaces the old.
        if let suggestions = row.promptSuggestions, !suggestions.isEmpty {
            session.promptSuggestions = suggestions
        }
        // Mirrors never run their own attach/runner, so nothing else ever
        // re-applies the `.needsAuth` semantics the writer's attach derives
        // from a signed-out status — do it here too, or a mirror keeps
        // showing whatever banner state it opened with even as the writer
        // persists a real change.
        if row.authStatus?.kind == ACPAuthStatus.Kind.none {
            session.setupState = .needsAuth(methods: session.authMethods, reason: nil)
        } else if case .needsAuth = session.setupState {
            session.setupState = .ready
        }
        if session.remoteSessionId == nil || session.remoteSessionId == row.remoteSessionId {
            session.remoteSessionId = row.remoteSessionId
        }
        if let recentRows {
            recent = recentRows
            for recentRow in recentRows {
                persistedRows[recentRow.id] = recentRow
            }
        }
        if titleChanged {
            onSessionTitleUpdated?(row.id, row.title)
        }
    }
}

// MARK: - Process lifecycle

extension ACPSessionManager {
    public static let worktreeOperationInProgressMessage =
        "Wait for the current worktree operation to finish before starting sessions."

    /// Ensures the session has a live connection. Idempotent — if a runner
    /// already exists for this session, returns immediately. On cold start,
    /// runs the setup check; if ready, spawns the process, initialises ACP,
    /// and calls `session/new` (new sessions) or `session/load` (reopened).
    @discardableResult
    public func attach(to sessionId: ACPSession.ID, freshlyCreated: Bool) async -> UUID? {
        defer { awaitingFirstAttach.remove(sessionId) }
        await previousManagerDisposal?.value
        if let row = try? await storedSessionRow(id: sessionId), row.runtimeKind != .v1 {
            if let session = placeholderSession(id: sessionId), session.hydrationState == .loading { await hydrateV2Preview(session) }
            return nil
        }
        // Every path that starts an agent ends here, so a worktree operation
        // (a delete being confirmed or carried out) is enforced once.
        guard admitsNewWork() else {
            sessions[sessionId]?.lastError = Self.worktreeOperationInProgressMessage
            return nil
        }
        if let attempt = attachmentAttempts[sessionId] {
            let retryAfterDetachedAttachment = await withCheckedContinuation { continuation in
                attempt.waiters.append(.init(
                    continuation: continuation,
                    arrivedAfterTemporaryDetach: cancelledInFlightAttachments.contains(sessionId)
                ))
            }
            guard retryAfterDetachedAttachment else { return attempt.id }
            await waitForTeardown(sessionId: sessionId)
            // A detach can cancel the in-flight attempt while this caller is
            // waiting. Re-enter `attach` so concurrent reconnects coalesce
            // again, rather than all starting a replacement attachment.
            return await attach(to: sessionId, freshlyCreated: freshlyCreated)
        }
        if let session = sessions[sessionId],
           case .ready = session.agentState,
           runners[sessionId] != nil {
            // Another instance sharing the store may have marked the child
            // ready or failed since this one armed the hold.
            if session.holdsPromptsForDelegatedSelection {
                await resolveDelegatedSelectionHold(sessionId)
            }
            return nil
        }
        let attempt = AttachmentAttempt()
        // A prior attempt may have flagged the default namespace as wedged
        // after it was already deregistered (see
        // `pendingFreshBrokerNamespaces`); carry the requirement forward.
        attempt.requiresFreshBrokerNamespace = pendingFreshBrokerNamespaces.contains(sessionId)
        attachmentAttempts[sessionId] = attempt
        connectionOwnerIDs[sessionId] = attempt.id
        brokerCallbackOwnerIDs[sessionId] = nil
        await runAttachmentAttempt(
            attempt,
            to: sessionId,
            freshlyCreated: freshlyCreated
        )
        return attempt.id
    }

    private func runAttachmentAttempt(
        _ attempt: AttachmentAttempt,
        to sessionId: ACPSession.ID,
        freshlyCreated: Bool
    ) async {
        defer {
            if attachmentAttempts[sessionId] === attempt {
                attachmentAttempts[sessionId] = nil
                let wasDetached = cancelledInFlightAttachments.remove(sessionId) != nil
                let waiters = attempt.waiters
                attempt.waiters.removeAll()
                for waiter in waiters {
                    waiter.continuation.resume(returning: wasDetached && waiter.arrivedAfterTemporaryDetach)
                }
            }
        }
        // Registering the attempt precedes this await so detach can fence it.
        // No broker, remote authority or teardown handoff precedes validation.
        do { _ = try await resolveStoredBrokerRestore(sessionId: sessionId) }
        catch {
            if let session = sessions[sessionId], isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) {
                surfaceBrokerRestoreFailure(error, sessionId: sessionId)
            }
            return
        }
        guard let currentSession = sessions[sessionId],
              isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: currentSession) else { return }
        retireBuiltInMCPAttachment(sessionId: sessionId)
        await waitForTeardown(sessionId: sessionId)
        await resolveDelegatedSelectionHold(sessionId)
        guard let session = sessions[sessionId],
              isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
        else {
            await detachRetiringConnectionIfNeeded(for: attempt, sessionId: sessionId)
            return
        }
        await performAttach(to: sessionId, freshlyCreated: freshlyCreated, attempt: attempt)
        if connectionOwnerIDs[sessionId] != attempt.id || runners[sessionId] == nil {
            invalidateHookReview(sessionId: sessionId, ownerID: attempt.id, retire: true)
            retireBuiltInMCPAttachment(sessionId: sessionId, ownerID: attempt.id)
        }
        await detachRetiringConnectionIfNeeded(for: attempt, sessionId: sessionId)
    }

    /// Ends the built-in server prepared for a session's connection; with
    /// `ownerID`, only that attach's, so a stale cleanup never ends a
    /// replacement's. Relayed calls are refused from here on, since the
    /// attachment's authorization checks the connection owner synchronously;
    /// releasing the helper route finishes in the background.
    private func retireBuiltInMCPAttachment(sessionId: ACPSession.ID, ownerID: UUID? = nil) {
        guard let entry = builtInMCPAttachments[sessionId],
              ownerID == nil || entry.ownerID == ownerID
        else { return }
        builtInMCPAttachments.removeValue(forKey: sessionId)
        if let registration = acpMCPRegistrations.removeValue(forKey: sessionId) {
            let router = mcpMessageRouter
            Task { await router.unregister(serverId: registration.serverId, token: registration.token) }
        }
        Task { await entry.attachment.invalidate() }
    }

    private func builtInMCPAttachmentContext(
        sessionId: ACPSession.ID,
        agentID: String,
        attempt: AttachmentAttempt,
        injectionSupport: ACPMCPInjectionSupport,
        location: BuiltInMCPAttachmentContext.Location
    ) -> BuiltInMCPAttachmentContext {
        let ownerID = attempt.id
        let remoteFence: RemoteSessionFence?
        if case .ssh(_, let fence) = location { remoteFence = fence } else { remoteFence = nil }
        return BuiltInMCPAttachmentContext(
            worktreePath: worktreePath,
            sessionId: sessionId,
            agentID: agentID,
            injectionSupport: injectionSupport,
            location: location,
            isCurrent: { [weak self] in
                guard let self, !self.isDisposed,
                      self.connectionOwnerIDs[sessionId] == ownerID,
                      self.isWriter(for: sessionId)
                else { return false }
                guard let remoteFence else { return true }
                return self.remoteCoordinator?.fence(sessionId: sessionId) == remoteFence
            },
            noteRegistered: { [weak self] in
                guard let self, self.connectionOwnerIDs[sessionId] == ownerID,
                      let session = self.sessions[sessionId]
                else { return }
                session.builtInMCPRegistration = .registered
            }
        )
    }

    private func isCurrentAttachment(
        sessionId: ACPSession.ID,
        attempt: AttachmentAttempt,
        session: ACPSession
    ) -> Bool {
        attachmentAttempts[sessionId] === attempt && sessions[sessionId] === session
    }

    private func detachRetiringConnectionIfNeeded(
        for attempt: AttachmentAttempt,
        sessionId: ACPSession.ID
    ) async {
        guard let connection = attempt.retiringConnection else { return }
        // Keep the field set while the bounded operation is suspended: a
        // nested restart or disposal landing in that window is the only
        // other teardown-visible reader (`restartConnection` /
        // `tearDownSession`), and it must be able to claim the connection
        // if the transport wedges.
        let outcome = await runBounded(timeout: restartTeardownTimeout) {
            if attempt.shouldCloseRemoteResultOnCompletion {
                await connection.shutdown()
            } else {
                await connection.detach()
            }
        }
        attempt.retiringConnection = nil
        if connection.client is ACPBrokerClient, case .timedOut = outcome {
            attempt.requiresFreshBrokerNamespace = true
            // This attempt may be deregistered before anything consumes the
            // requirement; keep it alive for the next attach.
            pendingFreshBrokerNamespaces.insert(sessionId)
        }
    }

    private func invalidateHookReview(sessionId: ACPSession.ID, ownerID: UUID? = nil, retire: Bool = false) {
        guard let owner = hookReviewOwners[sessionId] ?? attachmentAttempts[sessionId],
              ownerID == nil || owner.id == ownerID else { return }
        owner.hookReviewGeneration += 1
        owner.connection?.codexHooksReviewToken = nil
        owner.hookReview?.invalidate()
        owner.hookReviewTask?.cancel()
        owner.hookReviewTask = nil
        owner.hookReviewTaskID = nil
        if sessions[sessionId]?.codexHooksReview === owner.hookReview { sessions[sessionId]?.codexHooksReview = nil }
        owner.hookReview = nil
        if retire { hookReviewOwners.removeValue(forKey: sessionId) }
    }

    private func reviewCodexHooks(sessionId: ACPSession.ID, attempt: AttachmentAttempt, connection: ACPConnection, host: String?) async throws {
        while true {
            try Task.checkCancellation()
            guard !isDisposed,
                  hookReviewOwners[sessionId] === attempt, connectionOwnerIDs[sessionId] == attempt.id,
                  let session = sessions[sessionId], attempt.connection === connection else { throw CancellationError() }
            let generation = attempt.hookReviewGeneration
            let task: Task<String?, Never>
            let taskID: UUID
            if let current = attempt.hookReviewTask, let currentID = attempt.hookReviewTaskID {
                task = current
                taskID = currentID
            } else {
                let cwd = worktreePath
                let coordinator = ACPCodexHooksReviewCoordinator(
                    context: .init(host: host ?? "This Mac", cwd: cwd),
                    list: { try await connection.listCodexHooks(cwd: cwd) },
                    trust: { token, pairs in try await connection.trustCodexHooks(cwd: cwd, reviewToken: token, hooks: pairs) }
                )
                attempt.hookReview = coordinator
                session.codexHooksReview = coordinator
                taskID = UUID()
                task = Task { await coordinator.review() }
                attempt.hookReviewTaskID = taskID
                attempt.hookReviewTask = task
            }
            let reviewedCoordinator = attempt.hookReview
            let token = await task.value
            guard hookReviewOwners[sessionId] === attempt, connectionOwnerIDs[sessionId] == attempt.id,
                  sessions[sessionId] === session, attempt.connection === connection else { throw CancellationError() }
            // Provider changes and SSH reattachment keep the operation pending for a fresh review.
            if generation != attempt.hookReviewGeneration { continue }
            // Completing a review retires its surface even when its sole waiter
            // was cancelled. Cancellation still fences token installation/send.
            if let reviewedCoordinator, session.codexHooksReview === reviewedCoordinator { session.codexHooksReview = nil }
            if attempt.hookReviewTaskID == taskID {
                attempt.hookReviewTask = nil
                attempt.hookReviewTaskID = nil
            } else if token == nil || attempt.hookReview?.reviewToken != token {
                throw CancellationError()
            }
            try Task.checkCancellation()
            guard let token else { throw CancellationError() }
            // Install under the same actor/owner fence, so a late callback cannot restore an invalidated token.
            connection.codexHooksReviewToken = token
            return
        }
    }

    private func supersedeAttachmentAttempt(for sessionId: ACPSession.ID) -> AttachmentAttempt? {
        invalidateHookReview(sessionId: sessionId, retire: true)
        guard let attempt = attachmentAttempts.removeValue(forKey: sessionId) else { return nil }
        let waiters = attempt.waiters
        attempt.waiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: false)
        }
        return attempt
    }

    private func restoreConfigOptionValues(
        _ persistedValues: [String: ACPConfigValue],
        pendingUserValues: [String: ACPConfigValue],
        userEditRevisionsAtAttachStart: [String: UInt64],
        userEditRevisionsAtRestoreStart: [String: UInt64],
        excluding excludedId: String?,
        resendPendingValues: Bool = false,
        in session: ACPSession,
        using runner: ACPSessionRunner,
        attempt: AttachmentAttempt
    ) async {
        guard isCurrentAttachment(sessionId: session.id, attempt: attempt, session: session) else { return }
        let loadedOptions = session.availableConfigOptions
        var refreshedByRestoreResponse: [String: ACPConfigOption] = [:]
        for loadedOption in loadedOptions where loadedOption.id != excludedId {
            guard isCurrentAttachment(sessionId: session.id, attempt: attempt, session: session) else { return }
            session.clearPendingConfigOptionRestoration(for: loadedOption.id)
            let pendingValue = pendingUserValues[loadedOption.id]
            let expectedEditRevision = pendingValue == nil
                ? userEditRevisionsAtAttachStart[loadedOption.id, default: 0]
                : userEditRevisionsAtRestoreStart[loadedOption.id, default: 0]
            guard session.userConfigOptionEditRevision(for: loadedOption.id) == expectedEditRevision,
                  let selectedValue = pendingValue ?? persistedValues[loadedOption.id].map(loadedOption.migratingPersistedValue),
                  let index = session.availableConfigOptions.firstIndex(where: { $0.id == loadedOption.id })
            else { continue }

            let currentOption = session.availableConfigOptions[index]
            guard currentOption == loadedOption
                    || pendingValue != nil
                    || refreshedByRestoreResponse[loadedOption.id] == currentOption,
                  currentOption.currentValue != selectedValue || (resendPendingValues && pendingValue != nil),
                  currentOption.acceptsPersistedValue(selectedValue)
            else { continue }
            let updatesModel = currentOption.category == "model" || currentOption.category == "Model"
            let previousModel = session.currentModel

            let optimisticOption = currentOption.withCurrentValue(selectedValue)
            session.availableConfigOptions[index] = optimisticOption
            if updatesModel, case .string(let modelId) = selectedValue {
                session.currentModel = modelId
            }
            let baselineConfigOptions = session.availableConfigOptions
            let baselineConfigOptionsRevision = session.availableConfigOptionsRevision
            let editRevision = session.userConfigOptionEditRevision(for: loadedOption.id)
            do {
                let remoteId = session.remoteSessionId ?? session.id
                let updated = try await runner.connection.setConfigOption(
                    sessionId: remoteId,
                    configId: loadedOption.id,
                    value: selectedValue
                )
                guard isCurrentAttachment(sessionId: session.id, attempt: attempt, session: session) else { return }
                if !updated.isEmpty,
                   let merged = ACPConfigOption.mergingSuccessfulSetResponse(
                       updated,
                       configId: loadedOption.id,
                       selectedValue: selectedValue,
                       currentConfigOptions: session.availableConfigOptions,
                       baselineConfigOptions: baselineConfigOptions,
                       baselineConfigOptionsRevision: baselineConfigOptionsRevision,
                       currentConfigOptionsRevision: session.availableConfigOptionsRevision
                   ) {
                    let refreshedOptionIds = updated.compactMap { responseOption -> String? in
                        guard let baseline = baselineConfigOptions.first(where: { $0.id == responseOption.id }),
                              let current = session.availableConfigOptions.first(where: { $0.id == responseOption.id }),
                              current == baseline,
                              responseOption != baseline
                        else { return nil }
                        return responseOption.id
                    }
                    session.availableConfigOptions = merged
                    if updatesModel {
                        session.currentModel = merged.first { $0.id == loadedOption.id }?.currentStringValue
                    }
                    for id in refreshedOptionIds {
                        if let option = merged.first(where: { $0.id == id }) {
                            refreshedByRestoreResponse[id] = option
                        }
                    }
                }
            } catch {
                guard isCurrentAttachment(sessionId: session.id, attempt: attempt, session: session) else { return }
                if session.userConfigOptionEditRevision(for: loadedOption.id) == editRevision,
                   let currentIndex = session.availableConfigOptions.firstIndex(where: { $0.id == loadedOption.id }),
                   session.availableConfigOptions[currentIndex] == optimisticOption {
                    session.availableConfigOptions[currentIndex] = currentOption
                    if updatesModel,
                       case .string(let selectedModel) = selectedValue,
                       session.currentModel == selectedModel {
                        if let restoredModel = currentOption.currentStringValue {
                            session.currentModel = restoredModel
                        } else {
                            session.currentModel = previousModel
                        }
                    }
                    session.retainConfigOptionRestoration(
                        selectedValue,
                        loadedValue: currentOption.currentValue,
                        for: loadedOption.id
                    )
                }
            }
        }
    }

    private func performAttach(
        to sessionId: ACPSession.ID,
        freshlyCreated: Bool,
        attempt: AttachmentAttempt
    ) async {
        guard let session = sessions[sessionId],
              isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
        else { return }
        // The session's own directory, when it has one, stands in for the
        // worktree everywhere this attach uses it: the agent's cwd, its
        // runner's terminal and file root, MCP and CLI context.
        let worktreePath = session.workingDirectory ?? self.worktreePath
        switch session.agentState {
        case .spawning, .ready: return
        case .idle, .disconnected, .failed: break
        }
        let persistedModel = freshlyCreated ? nil : session.currentModel
        let persistedMode = freshlyCreated ? nil : session.currentMode
        let persistedConfigOptionValues = freshlyCreated
            ? [:]
            : (persistedRows[sessionId]?.configOptionValues ?? [:])
        let userConfigOptionEditRevisionsAtAttachStart = session.userConfigOptionEditRevisionsSnapshot()
        session.isRestoringPersistedConfigOptions = !freshlyCreated
        let firstRunAttach = freshlyCreated
            && !session.restoredFromPersistence
            && session.transcript.messages.isEmpty
        if firstRunAttach {
            session.firstRunConnectingPhase = .checkingSetup
        } else {
            session.firstRunConnectingPhase = nil
        }
        defer {
            if isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) {
                session.isRestoringPersistedConfigOptions = false
                modelModeRestorationGates[sessionId] = nil
                if session.firstRunConnectingPhase != nil {
                    session.firstRunConnectingPhase = nil
                }
            }
        }

        // Claim the spawn slot BEFORE awaiting backfill so a concurrent
        // attach (e.g. retry button while the first attempt is still in the
        // backfill wait) early-returns on the `.spawning` guard above
        // instead of racing into a duplicate runner.
        session.agentState = .spawning
        stopFollowing(sessionId: sessionId)
        // Only the lease holder runs a live agent + writes. If another
        // live instance owns this session, stay a read-only mirror.
        let acquiredLease = await acquireWriterLease(
            sessionId: sessionId,
            attempt: attempt,
            session: session
        )
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
            return
        }
        guard acquiredLease else {
            if attempt.brokerRestoreBlocked { return }
            let discardedModelSelection = pendingModel.removeValue(forKey: sessionId) != nil
            let discardedModeSelection = pendingMode.removeValue(forKey: sessionId) != nil
            // Queued config values belong to the same discarded creation request;
            // a later takeover must not apply them to a running session.
            pendingConfigOptionValues.removeValue(forKey: sessionId)
            if discardedModelSelection {
                session.currentModel = persistedRows[sessionId]?.currentModel
            }
            if discardedModeSelection {
                session.currentMode = persistedRows[sessionId]?.currentMode
            }
            disposingAttachments.remove(sessionId)
            session.agentState = .idle
            session.clearConnectionRecovery()
            beginMirroring(sessionId: sessionId)
            return
        }
        // Teardown can arrive while the lease acquisition was suspended.
        // Do not start any connection work after that cancelled attempt
        // successfully claims the lease.
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
              !disposingAttachments.contains(sessionId),
              !isDisposed
        else {
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            if isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) {
                disposingAttachments.remove(sessionId)
            }
            return
        }
        endMirroring(sessionId: sessionId)
        startHeartbeat(sessionId: sessionId)
        startWriterWatch(sessionId: sessionId)
        // Mark this session as attaching so `releaseAllOwnedLeases` skips it.
        // The remove runs on every exit (success, abort, throw) via the defer below.
        attachingSessions[sessionId] = attempt.id
        // Any failure path below must hand the session back: release the
        // lease and stop the heartbeat so another instance can claim it.
        // Only a fully-registered runner (the success path) keeps them.
        var attachSucceeded = false
        defer {
            if attachingSessions[sessionId] == attempt.id {
                attachingSessions.removeValue(forKey: sessionId)
            }
            if isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) {
                disposingAttachments.remove(sessionId)
                if !cancelledInFlightAttachments.contains(sessionId),
                   !attachSucceeded || session.agentState != .ready
                {
                    discardDeferredModelModeUpdates(for: sessionId)
                }
                if !attachSucceeded {
                    stopHeartbeat(sessionId: sessionId)
                    stopWriterWatch(sessionId: sessionId)
                    // A failed/aborted attach may have already spawned the supervised
                    // `alas mcp --http` helper (the provider runs before session
                    // creation). Tear it down so it doesn't linger bound on
                    // localhost; a later reattach respawns it. No-op for stdio sessions.
                    onSessionEnded?(sessionId)
                    scheduleScheduledQueueReconnect(sessionId: sessionId)
                }
            }
        }
        // The runner persists transcript mutations under `msg-<sid>-<index>`,
        // where `index` is the in-memory transcript position. Tail-first
        // hydration leaves `transcript.messages` shorter than the persisted
        // row count until backfill prepends the older entries, so any apply()
        // that landed before that finished would overwrite the wrong stored
        // row (or skip an append it should have made). Wait here so the
        // in-memory and persisted indices line up before any runner work —
        // including replayed load updates — touches the store. No-op once
        // backfill is done. Start or join hydration first: a direct attach
        // can arrive before hydration has scheduled its backfill.
        await hydrateIfNeeded(id: sessionId)
        await awaitBackfill(id: sessionId)
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
        let previousBackgroundTaskIds = Set(session.activeBackgroundTasks.map(\.id))
        // Re-verify the session still exists; a close during the await above
        // would have cleared it.
        guard sessions[sessionId] === session else {
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            return
        }
        // Drop any stale runner left over from a prior process (e.g. the
        // runner's stream-end branch flipped agentState to .disconnected
        // but did not unregister itself). The .ready/.spawning early-return
        // above already covers the live-runner case — a runner is only
        // registered AFTER state flips to .ready — so anything still here
        // is a zombie whose update task already exited.
        if let stale = runners[sessionId] {
            recordUnreportedUsage(of: stale)
            stale.stop()
            await stale.flushPersistence()
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
        }
        runners[sessionId] = nil
        elicitationCoordinators.removeValue(forKey: sessionId)?.stop()
        // Clear stale failure UI from the prior attempt while we spawn fresh.
        // If this attempt also fails, the catch branches below will repopulate
        // `lastError` with the new reason.
        session.lastError = nil
        session.contextRestoreWarning = nil
        session.contextRecoveryStatus = nil
        session.providerCapabilities = nil
        session.goalCapability = nil
        session.supportsSteering = false
        session.supportsCodexSteeringCompletion = false
        session.supportsContextBreakdown = false
        session.settlesAtResult = false
        session.forkPoint = nil
        session.diffPatch = nil
        session.planFile = nil
        session.sessionFailure = nil
        session.agentFileChangeReport = nil
        session.supportsPredictedPrompt = false
        session.agentPrediction.reset()
        session.clearRetryableFailure()
        session.availableProviders = []
        session.agentState = .spawning

        guard let spec = ACPLaunchCatalog.spec(for: session.agentId) else {
            do {
                try await downgradeNegotiatingForkToTranscript(session: session)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            } catch {
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                surfaceForkFallbackPersistenceFailure(error, on: session)
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            let reason = "No ACP launch spec for \(session.agentId)"
            session.setupState = .needsSetup(reason: reason)
            session.agentState = .failed(reason)
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            return
        }
        let host = effectiveRemoteHost()
        let setupSpec = launchSpecTransformer(spec, !session.readOnlyRestricted)
        let setup = await evaluateSetup(for: setupSpec)
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
        guard !disposingAttachments.contains(sessionId), !isDisposed else {
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            return
        }
        guard case .ready = setup else {
            do {
                try await downgradeNegotiatingForkToTranscript(session: session)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            } catch {
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                surfaceForkFallbackPersistenceFailure(error, on: session)
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            session.setupState = setup.sessionSetupState
            session.agentState = .failed(setup.reasonText)
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            return
        }
        session.setupState = .ready
        if firstRunAttach {
            session.firstRunConnectingPhase = .launchingAdapter
        }

        let connection: ACPConnection
        // Set inside the do-block below when the alas CLI env was merged
        // into the launch spec (local sessions only). Consumed further down
        // to decide whether the first-prompt preamble should mention the
        // CLI alongside any injected MCP servers.
        var cliEnvActive = false
        // Set alongside `cliEnvActive`, from the merged launch spec's
        // `ALAS_PARENT_SESSION_ID` (see `AlasCLIEnvInjection.environment`).
        // Consumed by the CLI-mode preamble below to decide whether this is
        // a delegated session (`launchSpec` itself is scoped to this
        // `do` block, so its `extraEnv` is captured here for later use).
        var cliParentSessionId: String?
        let agentEnvironment: [String: String]
        let agentLaunchSpec: ACPLaunchSpec
        let nativeSubagentsDisabled = await capturedNativeSubagentsPolicy(sessionId: sessionId)
        let sessionInstructions = await capturedSessionInstructions(sessionId: sessionId)
        let sessionHooks = await capturedSessionHooks(sessionId: sessionId)
        let isDelegatedChild = await delegatedChildProvider?(sessionId) ?? false
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
        do {
            let resolvedSpec = try await resolvedLaunchSpec(for: spec, host: host)
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            var launchSpec = launchSpecTransformer(resolvedSpec, !session.readOnlyRestricted)
            // An unattended reviewer gets no Alas tools: nobody answers its
            // permission requests, and Alas tools could push past review.
            if host == nil, !session.unattendedReview {
                let cliEnv = await alasCLIEnvProvider?(worktreePath, sessionId)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                if let cliEnv {
                    launchSpec = launchSpec.mergingExtraEnv(cliEnv)
                    cliEnvActive = true
                    cliParentSessionId = launchSpec.extraEnv["ALAS_PARENT_SESSION_ID"]
                }
            } else if let host, !session.unattendedReview {
                // No CLI env reaches a Machine agent, but its artifacts
                // folder does, at the real path there.
                let root = URL(fileURLWithPath: RemotePath.realPath(worktreePath))
                launchSpec = launchSpec.mergingExtraEnv([
                    "ALAS_ARTIFACTS_DIR": ArtifactPathPolicy.folder(ownerRoot: root).path,
                ])
                if case .worktree = owner, let remoteArtifactsExclusion {
                    let path = worktreePath
                    Task.detached { await remoteArtifactsExclusion(host, path) }
                }
            }
            // Process-level native-delegation controls (Codex env, OMP
            // config overlay, Pi command wrapper) must be in the spawn environment/arguments; a
            // policy that cannot be applied fails the launch here rather
            // than running unenforced.
            launchSpec = try ACPNativeDelegationControls.applyingLaunchControls(
                to: launchSpec,
                nativeSubagentsDisabled: nativeSubagentsDisabled,
                inheritedEnvironment: ProcessInfo.processInfo.environment,
                isRemote: host != nil
            )
            // Claude Code's Artifact tool, on unless the user set it; a
            // remote host's environment is unknown, so only extraEnv counts.
            launchSpec = ACPClaudeLaunchPolicy.applyingDefaults(
                to: launchSpec,
                inheritedEnvironment: host == nil ? ProcessInfo.processInfo.environment : [:]
            )
            // OpenCode agent-specific and managed configuration can re-enable
            // `task` after that deny; confirm every agent drops it, on every
            // attach, before the adapter starts.
            launchSpec = try await ACPOpenCodeTaskPolicy.verifyingLaunch(
                launchSpec,
                nativeSubagentsDisabled: nativeSubagentsDisabled,
                cwd: worktreePath
            )
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            // Everything above can suspend, so the worktree operation gate is
            // read again right before the agent process exists.
            guard admitsNewWork() else {
                session.lastError = Self.worktreeOperationInProgressMessage
                session.agentState = .failed(Self.worktreeOperationInProgressMessage)
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            agentEnvironment = ACPProcessEnvironment.sanitizedForACP(extra: launchSpec.extraEnv)
            agentLaunchSpec = launchSpec
            if let injectedConnectionFactory {
                connection = try injectedConnectionFactory(launchSpec, host, worktreePath)
            } else if host == nil, brokerServiceFactory != nil {
                connection = try await makeBrokerConnectionWithRecovery(
                    launchSpec: launchSpec,
                    sessionId: sessionId,
                    session: session,
                    environment: agentEnvironment,
                    attempt: attempt
                )
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                    await connection.shutdown()
                    return
                }
            } else {
                let useHelperProc = host != nil
                if useHelperProc {
                    guard let coordinator = try coordination(), coordinator.hasAuthority(sessionId: sessionId),
                          coordinator.fence(sessionId: sessionId) != nil else { throw RemoteSessionUnavailable.ownershipLost }
                }
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                connection = try Self.makeDefaultConnection(
                    spec: launchSpec,
                    host: host,
                    worktreePath: worktreePath,
                    sessionId: sessionId,
                    useHelperProc: useHelperProc,
                    remoteProcId: remoteCoordinator?.lease(sessionId: sessionId)?.procId,
                    remoteLeaseFence: remoteCoordinator?.fence(sessionId: sessionId),
                    onRemoteLeaseLost: { [weak self] in
                        guard let token = attempt.leaseToken else { return }
                        await self?.standDown(sessionId: sessionId, leaseToken: token)
                    },
                    initialHelperProcOffsets: Self.helperProcOffsets(from: persistedRows[sessionId]),
                    onFreshHelperProcSpawn: { [weak self] in
                        await self?.resetHelperProcOffsets(sessionId: sessionId)
                    },
                    onHelperProcOffsetsChanged: { [weak self] offsets in
                        self?.persistHelperProcOffsets(sessionId: sessionId, offsets: offsets)
                    },
                    onHelperProcReattached: { [weak self] in
                        self?.invalidateHookReview(sessionId: sessionId, ownerID: attempt.id)
                    },
                    protocolSelection: makeProtocolSelection()
                )
            }
            connection.codexHooksReviewEnabled = launchSpec.agentID == "codex"
                && launchSpec.setupCheck == .npxPackage(name: "@alas-ide/codex-acp")
        } catch {
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            if error is ACPBrokerRestoreError {
                surfaceBrokerRestoreFailure(error, sessionId: sessionId)
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            let durableForkRetry = (error as? ACPBrokerDurableCompletionReplayError).flatMap {
                $0.outcome.error == nil ? $0 : nil
            }
            if durableForkRetry == nil {
                do {
                    try await downgradeNegotiatingForkToTranscript(session: session)
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                } catch {
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                    surfaceForkFallbackPersistenceFailure(error, on: session)
                    await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                    return
                }
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            let surfacedError = durableForkRetry?.underlying ?? error
            let msg = "Failed to launch agent: \(surfacedError.localizedDescription)"
            session.lastError = msg
            session.agentState = .failed(msg)
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            return
        }
        // Session-level native-delegation controls (Claude) ride on every
        // session/new, session/load, session/resume, and session/fork.
        connection.sessionMeta = ACPNativeDelegationControls.sessionMeta(
            agentID: session.agentId,
            nativeSubagentsDisabled: nativeSubagentsDisabled,
            isDelegatedChild: isDelegatedChild
        )
        // `cliEnvActive` / `cliParentSessionId` are consumed below, once we
        // know whether this attach created a fresh remote session (the
        // preamble is only sent once, on first prompt).
        attempt.connection = connection
        attempt.connectionIsInitializedForRemoteClose = false
        attachingConnections[sessionId] = .init(connection: connection)
        defer {
            if isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
               attachingConnections[sessionId]?.connection === connection {
                attachingConnections[sessionId] = nil
            }
        }
        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
              !disposingAttachments.contains(sessionId), !isDisposed
        else {
            await connection.shutdown()
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            return
        }
        // Collect a short tail of stderr so we can surface it when the
        // agent rejects initialize / new for protocol or auth reasons.
        let stderrBuffer = StderrBuffer()
        let stderrTask = Task { [weak client = connection.client] in
            guard let stream = (client as? ACPStdioClient)?.incomingStderr else { return }
            for await data in stream {
                stderrBuffer.append(data)
            }
        }
        var startedRunner: ACPSessionRunner?
        // Set right after `startAuthStatusListening()` below, independently of
        // `startedRunner` (only set once `.start()` actually runs): every
        // early-return between listener start and the runner's registration
        // must cancel-and-flush this specific runner's listener, and the
        // outer `catch` — the one place none of `runner`'s own lexical scope
        // is visible — needs an owner-scoped handle to do it too.
        var earlyListenerRunner: ACPSessionRunner?
        // Cancels (awaiting completion) and flushes `earlyListenerRunner`'s
        // persistence queue. A no-op once the runner is registered — its own
        // `stop()` owns teardown from there. Awaiting the cancelled task
        // matters: `.cancel()` alone doesn't wait for an iteration already
        // past its suspension point to finish running `applyAuthStatus` (and
        // its synchronous `enqueuePersistence` call), so flushing right
        // after `.cancel()` without waiting could observe no pending write
        // yet — see `ACPSessionRunner.cancelAuthStatusListening()`.
        func abandonEarlyListenerRunnerIfNeeded() async {
            guard let earlyListenerRunner, runners[sessionId] !== earlyListenerRunner else { return }
            await earlyListenerRunner.cancelAuthStatusListening()
            earlyListenerRunner.cancelMCPMessageListening()
            await earlyListenerRunner.flushPersistence()
        }
        let elicitationCoordinator = ACPElicitationCoordinator(
            session: session,
            client: connection.client,
            onInputAwaiting: { [weak self] session, request in
                // Hidden side sessions never notify or block orchestration.
                guard !session.readOnlyRestricted else { return }
                self?.onInputAwaiting?(session, request)
                let trimmedTitle = request.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let trimmedMessage = request.message.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = !trimmedTitle.isEmpty ? trimmedTitle : (!trimmedMessage.isEmpty ? trimmedMessage : "a question")
                self?.onChildBlocked?(ACPChildBlocker(
                    sessionId: session.id,
                    requestKey: ACPChildBlocker.requestKey(request.id),
                    kind: .question,
                    summary: summary
                ))
            },
            onInputResolved: { [weak self] in
                self?.runners[sessionId]?.flushQueueIfIdle()
            },
            onRecordAnswer: { [weak self, weak session] answer in
                guard let self, let session else { return }
                if let runner = self.runners[sessionId] {
                    runner.recordQuestionAnswer(answer)
                } else {
                    // Questions can also unblock initialize, before a runner exists.
                    let before = session.transcript.messages.count
                    session.appendQuestionAnswer(answer)
                    self.persistTrailingMessages(session, fromIndex: before)
                }
            },
            onPlanAwaiting: { [weak self] session, request in
                guard !session.readOnlyRestricted else { return }
                self?.onPlanAwaiting?(session, request)
                let trimmedName = request.params.name.trimmingCharacters(in: .whitespacesAndNewlines)
                self?.onChildBlocked?(ACPChildBlocker(
                    sessionId: session.id,
                    requestKey: ACPChildBlocker.requestKey(request.id),
                    kind: .plan,
                    summary: !trimmedName.isEmpty ? trimmedName : "a plan"
                ))
            },
            onPlanRejected: { [weak self, weak session] reason in
                guard let self, let session else { return }
                self.persistComposerDraft(
                    session.composerDraft.appending(.init(segments: [.text(reason)])),
                    for: session
                )
            },
            onOptionalAnswerSubmitted: { [weak self] in
                self?.runners[sessionId]?.recordOptionalAnswer($0)
            }
        )
        elicitationCoordinators[sessionId] = elicitationCoordinator
        elicitationCoordinator.start()
        var keepElicitationCoordinator = false
        defer {
            if !keepElicitationCoordinator {
                elicitationCoordinator.stop()
                if elicitationCoordinators[sessionId] === elicitationCoordinator {
                    elicitationCoordinators[sessionId] = nil
                }
            }
        }
        do {
            if firstRunAttach {
                session.firstRunConnectingPhase = .initializing
            }
            let initialized = try await connection.initialize(
                brokerOperationKey: Self.brokerStartupOperationKey(
                    sessionId: sessionId,
                    method: "initialize"
                )
            )
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                if !attempt.connectionShutdownRequested {
                    await connection.shutdown()
                }
                return
            }
            guard !disposingAttachments.contains(sessionId), !isDisposed else {
                if !attempt.connectionShutdownRequested {
                    await connection.shutdown()
                }
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            if connection.negotiatedCodexHooks {
                hookReviewOwners[sessionId] = attempt
                connection.reviewCodexHooks = { [weak self, weak attempt, weak connection] in
                    guard let self, let attempt, let connection else { throw CancellationError() }
                    try await self.reviewCodexHooks(sessionId: sessionId, attempt: attempt, connection: connection, host: host)
                }
                connection.onCodexHooksInvalidated = { [weak self, weak attempt] in
                    guard let attempt else { return }
                    await self?.invalidateHookReview(sessionId: sessionId, ownerID: attempt.id)
                }
            }
            attempt.connectionIsInitializedForRemoteClose = true
            attempt.sessionCapabilities = initialized.sessionCapabilities
            if var attaching = attachingConnections[sessionId], attaching.connection === connection {
                attaching.sessionCapabilities = initialized.sessionCapabilities
                attachingConnections[sessionId] = attaching
            }
            session.promptCapabilities = initialized.promptCapabilities
            session.agentInfo = initialized.agentInfo
            session.supportsSteering = initialized.supportsSteering
            session.supportsContextBreakdown = initialized.supportsContextBreakdown
            session.settlesAtResult = initialized.settlesAtResult
            if initialized.settlesAtResult, let broker = connection.client as? ACPBrokerClient {
                // Applied at connect before the adapter's capabilities were
                // known; an older broker's stale awaiting input must not hold.
                session.applyBrokerTurnState(broker.currentTurnState, promptInFlight: broker.hasPromptInFlight)
            }
            session.supportsCodexSteeringCompletion = (ACPManagedAdapterDescriptor.codex.verifiedPackageNames + ["codex-acp"]).contains(initialized.agentInfo?.name ?? "")
            connection.mcpStartupAwaitTimeoutMs = ACPMCPStartupWaitPolicy.timeoutMilliseconds(for: initialized.agentInfo)
            connection.sessionInstructions = ACPSessionInstructionsPolicy.append(
                agentID: session.agentId,
                captured: sessionInstructions,
                advertisesAppend: initialized.supportsSystemPromptAppend,
                maxBytes: initialized.systemPromptAppendMaxBytes
            )
            session.backgroundTaskStopSupported = initialized.supportsAsyncTasks
            session.sessionCapabilities = initialized.sessionCapabilities
            session.forkPoint = initialized.forkPoint
            session.diffPatch = initialized.diffPatch
            session.planFile = initialized.planFile
            session.sessionFailure = initialized.sessionFailure
            session.agentFileChangeReport = initialized.agentFileChangeReport
            session.supportsPredictedPrompt = initialized.supportsPredictedPrompt
            session.authMethods = initialized.authMethods
            if let retiringConnection = attempt.retiringConnection {
                // Keep the field set while the bounded detach is suspended:
                // a nested restart or disposal landing during that window is
                // the only other teardown-visible reader
                // (`restartConnection` / `tearDownSession`), and it must be
                // able to claim the connection if the detach wedges.
                let detachOutcome = await runBounded(timeout: restartTeardownTimeout) {
                    await retiringConnection.detach()
                }
                attempt.retiringConnection = nil
                if retiringConnection.client is ACPBrokerClient,
                   case .timedOut = detachOutcome {
                    attempt.requiresFreshBrokerNamespace = true
                    pendingFreshBrokerNamespaces.insert(sessionId)
                }
#if DEBUG
                await afterRestartRetiringConnectionDetachForTesting?(sessionId)
#endif
                guard sessions[sessionId] === session,
                      isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
                      !disposingAttachments.contains(sessionId), !isDisposed
                else { return }
                if attempt.requiresFreshBrokerNamespace {
                    // The timeout landed after this connection was created
                    // and initialized, so `makeBrokerConnectionWithRecovery`
                    // never consulted the flag. `requiresFreshBrokerNamespace`
                    // would otherwise stay unconsumed for this attach: the
                    // default namespace is the one the timeout identified as
                    // wedged, and reusing it risks replaying a stuck broker.
                    // Tear this connection down (isolated namespaces were
                    // never wedged by construction — the wedged one was
                    // their retirement source) and re-enter the restart flow,
                    // which builds its replacement attempt with the flag set
                    // and routes the next attach through the isolated
                    // namespace. Nested restarts serialize on
                    // `restartingConnections`, and the deferred teardown below
                    // sees the superseded attempt only after its cleanup.
                    let currentStartupID = attempt.brokerClientStartupID
                    let connectionIsolated = currentStartupID.map {
                        attempt.isolatedBrokerStartupIDs.contains($0)
                    } ?? false
                    if !connectionIsolated {
                        await connection.shutdown()
                        stderrTask.cancel()
                        await restartConnection(to: sessionId)
                        return
                    }
                }
            }
            // Enforcement is verified per adapter version: an older or
            // unidentified adapter fails before any session request.
            try ACPNativeDelegationControls.verifyAdapter(
                agentID: session.agentId,
                nativeSubagentsDisabled: nativeSubagentsDisabled,
                agentInfo: initialized.agentInfo
            )
            // Hooks the session was created with but the adapter cannot be
            // trusted to apply fail the attach, before any session request,
            // instead of running the session without them.
            connection.sessionHooks = try ACPClaudeSessionHooksPolicy.sessionHooks(
                agentID: session.agentId,
                captured: sessionHooks,
                agentInfo: initialized.agentInfo
            )
            // Deliberately not reset here (unlike promptCapabilities/authMethods,
            // which are re-derived from every `initialize` response): a broker-
            // adopted reattach to an already-running agent serves `initialize`
            // from a cached snapshot without re-running it against the live
            // process, so the agent never re-emits `_auth/status_update` for
            // this attach. Clearing unconditionally would blank out an
            // otherwise still-accurate status until the agent's auth state
            // actually changes again. A genuinely fresh process (local stdio,
            // or a brand-new broker session) sends its own first notification
            // moments later and overwrites this immediately.
            //
            // The one case that preservation alone gets wrong: this attach's
            // agent doesn't advertise the extension at all, so nothing will
            // ever replace a status left over from a previous agent/version
            // that did. Clear it then — that adapter behaves exactly like
            // any other agent that never supported this extension.
            if !initialized.advertisesAuthStatus, session.authStatus != nil,
               let fence = leaseFence(sessionId: sessionId) {
                // Fenced like the runner's own auth-status writes: a
                // cross-window takeover landing while this attach is still
                // in flight must not let this queued clear overwrite a
                // newer status the replacement owner already persisted.
                //
                // `leaseFence` returning nil here is not "no fencing
                // needed" — the persistence overload would treat that as
                // permission to write unconditionally. It means a takeover
                // was detected while this attach awaited `initialize` and
                // `standDown` already dropped this instance's ownership, so
                // skip the clear entirely rather than let a losing attach
                // still blank out whatever the new owner just persisted.
                session.authStatus = nil
                enqueuePersistence { persistence in
                    _ = try await persistence.setAuthStatus(sessionId: sessionId, status: nil, fence: fence)
                }
            } else if session.authStatus?.kind == ACPAuthStatus.Kind.none {
                // `.none` through optional chaining is ambiguous between
                // "the kind is .none" and "the optional itself is nil" —
                // the explicit type above forces the former (the classic
                // Optional<Enum>.none gotcha; see ACPSessionRunnerTests).
                //
                // The generic setupState reset above (`.ready`, before this
                // block) would otherwise hide a signed-out status that was
                // only just restored — from persistence after an app
                // restart, or preserved in memory across a broker-adopted
                // reattach — without a matching live `_auth/status_update`
                // to re-trigger the banner via `applyAuthStatus`.
                session.setupState = .needsAuth(methods: session.authMethods, reason: nil)
            }
            session.adapterSupportsHTTPMCP = initialized.mcpCapabilities.http
            let projectContext = mcpProjectContextProvider?()
                ?? MCPProjectContext(projectDirectory: worktreePath, configuredServers: [])
            let frozenAttachments = frozenMCPAttachmentProvider?()
            let mcpPlan = MCPAttachmentPlanner.plan(.init(
                configuredServers: projectContext.configuredServers,
                projectDirectory: projectContext.projectDirectory,
                worktreeDirectory: worktreePath,
                environment: agentEnvironment,
                capabilities: initialized.mcpCapabilities,
                frozenServerDescriptors: frozenAttachments?.descriptors,
                unavailableFrozenDescriptorIDs: frozenAttachments?.unavailableDescriptorIDs ?? [],
                repoServers: projectContext.repoServers,
                disabledRepoServerNames: projectContext.disabledRepoServerNames,
                repoTrust: projectContext.repoTrust
            ))
            // The built-in alas server composes after planning (it is not
            // user configuration). A local session gets the full local
            // server. An SSH session gets only `visual_show`, through a stdio
            // proxy the remote helper relays back to this Mac under the
            // session's current remote fence; local commands and sockets never
            // reach the remote agent.
            let remoteHost = self.effectiveRemoteHost()
            let builtInLocation: BuiltInMCPAttachmentContext.Location?
            if let remoteHost {
                builtInLocation = remoteCoordinator?.hasAuthority(sessionId: sessionId) == true
                    ? remoteCoordinator?.fence(sessionId: sessionId).map { .ssh(host: remoteHost, fence: $0) }
                    : nil
            } else {
                builtInLocation = .local(
                    adapterSupportsHTTP: initialized.mcpCapabilities.http,
                    adapterSupportsACP: initialized.mcpCapabilities.acp
                )
            }
            let builtInAttachment: BuiltInMCPAttachment
            if let builtInMCPProvider, let builtInLocation, !session.unattendedReview {
                builtInAttachment = await builtInMCPProvider(builtInMCPAttachmentContext(
                    sessionId: sessionId,
                    agentID: session.agentId,
                    attempt: attempt,
                    injectionSupport: spec.mcpInjection,
                    location: builtInLocation
                ))
            } else {
                builtInAttachment = .omitted
            }
            // A replacement attach may have installed its own relay while this
            // one awaited the provider; a superseded attach must not touch it.
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                if case .prepared(let prepared) = builtInAttachment { await prepared.invalidate() }
                await connection.shutdown()
                return
            }
            let builtInMCP: BuiltInAlasMCP.Injection?
            let builtInSkippedStatus: MCPAttachmentServerStatus?
            switch builtInAttachment {
            case .prepared(let prepared):
                builtInMCP = prepared.injection
                builtInSkippedStatus = nil
                retireBuiltInMCPAttachment(sessionId: sessionId)
                builtInMCPAttachments[sessionId] = (attempt.id, prepared)
                // Registered before the session is set up: an agent may
                // discover the server's tools before its setup call returns.
                if case .acp(_, let serverId) = prepared.injection.server, let backend = prepared.acpBackend {
                    acpMCPRegistrations[sessionId] = (
                        serverId, await mcpMessageRouter.register(serverId: serverId, backend: backend)
                    )
                }
            case .skipped(let status):
                builtInMCP = nil
                builtInSkippedStatus = status
            case .omitted:
                builtInMCP = nil
                builtInSkippedStatus = nil
            }
            // `.external` adapters (e.g. Pi) ignore the ACP `mcpServers` wire
            // config entirely and reach Alas tools through the injected CLI
            // environment instead, so the built-in server never spawns/connects
            // and no `mcp_hello` ever arrives. Running the detection there would
            // always resolve `.notRegistered` and wrongly offer an HTTP switch
            // the adapter would also ignore — so skip registration tracking for
            // external adapters.
            let usesWireMCP: Bool = {
                if case .external = spec.mcpInjection { return false }
                return true
            }()
            let shouldTrackBuiltInRegistration = builtInMCP != nil && usesWireMCP
            // An agent adopted from its broker never receives this attach's
            // MCP configuration: the broker answers the startup RPC from its
            // snapshot. It keeps the built-in server it was started with — the
            // stdio `alas mcp` it spawned, or the app's HTTP process at the
            // address it was given, which the supervisor brings back after an
            // app restart. That server said its one hello back then and won't
            // again, so this attach must not demand a fresh one. An agent
            // started with another server is outdated and gets restarted once
            // idle (see `MCPRegistrationDecision`).
            let helloBeforeAttach = builtInMCPHello?(sessionId)
            let builtInToolScope = builtInMCP?.toolScope ?? .full
            let brokerClient = connection.client as? ACPBrokerClient
            let builtInAgentFingerprint = usesWireMCP
                ? builtInMCP.map { BuiltInAlasMCP.agentFingerprint(of: $0.server) }
                : nil
            let adoptedAgentServer = MCPRegistrationDecision.adoptedAgentServer(
                servedFromSnapshot: brokerClient?.servesRemoteSessionFromSnapshot == true,
                brokerGeneration: brokerClient?.currentBrokerGeneration,
                fingerprint: builtInAgentFingerprint,
                record: builtInMCPSessionState.agentRecord(sessionId: sessionId)
            )
            var reattachedToRunningServer = shouldTrackBuiltInRegistration
                && MCPRegistrationDecision.reattachesRunningServer(
                    builtInTransport: builtInMCP?.status.transport,
                    adoptedAgentServer: adoptedAgentServer,
                    previousAttachFoundNoServer: session.builtInMCPRegistration == .notRegistered
                )
            session.builtInMCPReattachedToRunningServer = reattachedToRunningServer
            session.builtInMCPRequiresFreshHello = false
            // Bump the attach epoch so a grace timer left over from a previous
            // attach of this session can never write the current row.
            let mcpRegistrationEpoch = (mcpRegistrationAttachEpoch[sessionId] ?? 0) + 1
            mcpRegistrationAttachEpoch[sessionId] = mcpRegistrationEpoch
            let mcpAttachStartedAt = ContinuousClock.now
            if shouldTrackBuiltInRegistration {
                mcpRegistrationLogger.notice(
                    "attach session=\(sessionId, privacy: .public) epoch=\(mcpRegistrationEpoch) transport=\(builtInMCP?.status.transport.rawValue ?? "none", privacy: .public) agentServer=\("\(adoptedAgentServer)", privacy: .public) reattached=\(reattachedToRunningServer) helloBeforeAttach=\(helloBeforeAttach?.transport.rawValue ?? "none", privacy: .public)"
                )
            }
            // A hello recorded earlier in this app run by the same surviving
            // server is still valid evidence, so only a fresh process re-proves.
            if shouldTrackBuiltInRegistration && !reattachedToRunningServer {
                clearMCPRegistration?(sessionId)
            }
            // Reset to `.unknown` on every attach: either we are about to track
            // (the grace timer starts after session creation succeeds, below),
            // or the built-in server isn't requested this attach (disabled,
            // user-overridden, or an external adapter), in which case any stale
            // `.notRegistered` from a prior attach must be cleared so the status
            // control stops warning about a server that is no longer requested.
            session.builtInMCPRegistration = .unknown
            session.builtInMCPPolicyBlock = nil
            session.onBuiltInMCPPolicyBlock = { [weak self, weak session] in
                guard let self, let session,
                      self.mcpRegistrationAttachEpoch[sessionId] == mcpRegistrationEpoch else { return }
                mcpRegistrationLogger.notice(
                    "blocked by agent policy session=\(sessionId, privacy: .public) epoch=\(mcpRegistrationEpoch) source=notice"
                )
                self.useCLIPreambleForBlockedBuiltIn(sessionId: sessionId, session: session)
            }
            // Codex drops a server its managed requirements do not allow
            // without connecting to it or reporting it over ACP, so ask its
            // CLI instead of waiting for a hello that cannot come. A block
            // an earlier session of this agent found applies at once, so the
            // preamble built below already points at the `alas` CLI.
            if shouldTrackBuiltInRegistration, remoteHost == nil,
               let server = builtInMCP?.server, let builtInMCPPolicyProbe {
                let cwd = worktreePath
                let policyKey = session.agentId + "\u{0}" + BuiltInAlasMCP.policyIdentity(of: server)
                session.builtInMCPPolicyBlock = builtInMCPPolicyBlocks[policyKey].map { .allowlist(source: $0) }
                Task { @MainActor [weak self, weak session] in
                    let source = await builtInMCPPolicyProbe(agentLaunchSpec, server, cwd)
                    guard let self else { return }
                    self.builtInMCPPolicyBlocks[policyKey] = source
                    guard let session, self.mcpRegistrationAttachEpoch[sessionId] == mcpRegistrationEpoch else { return }
                    // A remembered block the probe no longer confirms is gone. A
                    // block a Claude notice reported is not the probe's to clear,
                    // and the CLI twin stays for one that may still come.
                    guard let source else {
                        if case .allowlist = session.builtInMCPPolicyBlock {
                            session.builtInMCPPolicyBlock = nil
                        }
                        return
                    }
                    guard session.builtInMCPRegistration != .registered else { return }
                    session.builtInMCPPolicyBlock = .allowlist(source: source)
                    session.builtInMCPRegistration = .notRegistered
                    mcpRegistrationLogger.notice(
                        "blocked by agent policy session=\(sessionId, privacy: .public) epoch=\(mcpRegistrationEpoch) name=\(server.name, privacy: .public) source=\(source, privacy: .public)"
                    )
                    self.useCLIPreambleForBlockedBuiltIn(sessionId: sessionId, session: session)
                }
            }
            var plannedWireServers = mcpPlan.wireServers
            var plannedStatuses = mcpPlan.statuses
            if let builtInMCP {
                plannedWireServers.append(builtInMCP.server)
                plannedStatuses.append(builtInMCP.status)
            } else if let builtInSkippedStatus {
                plannedStatuses.append(builtInSkippedStatus)
            }
            // gg-mcp composes after planning like the alas built-in and is
            // suppressed by a user-configured server of the same name
            // (checked inside the injection), but it stays local-only.
            let ggMCP = remoteHost == nil && !session.unattendedReview ? ggMCPProvider?(worktreePath) : nil
            if let ggMCP {
                plannedWireServers.append(ggMCP.server)
                plannedStatuses.append(ggMCP.status)
            }
            session.mcpAttachmentSummary = .init(
                statuses: plannedStatuses,
                configurationFingerprint: mcpPlan.configurationFingerprint
            )
            // `.external` adapters ignore the ACP MCP config above and need
            // agent-side setup instead (config files, plugins). Recomputed on
            // every attach so a freshly installed adapter or an edited
            // server list is picked up on the next reconnect.
            if case let .external(hint) = spec.mcpInjection {
                if remoteHost == nil {
                    let external = await externalMCPStatusProvider?(worktreePath)
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                        await connection.shutdown()
                        return
                    }
                    session.mcpExternalStatus = ACPMCPExternalStatus(
                        cliActive: cliEnvActive,
                        adapterState: external?.adapterState ?? .unknown,
                        configOutcome: external?.configOutcome,
                        hint: hint,
                        userServerNames: external?.userServerNames ?? [],
                        skippedServerStatuses: external?.skippedServerStatuses ?? [],
                        requestedServerStatuses: external?.requestedServerStatuses ?? []
                    )
                } else {
                    // Remote pi session: the worktree lives on the remote host, so
                    // there is no local `.pi/agent` to inspect and no local
                    // `.pi/mcp.json` to write. Report an honest "unavailable"
                    // status instead of calling the (local-only) status provider.
                    session.mcpExternalStatus = ACPMCPExternalStatus(
                        cliActive: false,
                        adapterState: .unknown,
                        configOutcome: nil,
                        hint: hint,
                        userServerNames: mcpPlan.statuses.map(\.name),
                        skippedServerStatuses: mcpPlan.statuses.filter {
                            if case .skipped = $0.disposition { return true }
                            return false
                        },
                        requestedServerStatuses: mcpPlan.statuses.filter {
                            if case .requested = $0.disposition { return true }
                            return false
                        },
                        canInstallAdapterLocally: false
                    )
                }
            } else {
                session.mcpExternalStatus = nil
            }
            // User and project servers are filtered strictly; the trusted
            // helper relay is appended afterwards, so a configured stdio
            // server never passes because it resembles the relay.
            let mcpSplit = remoteHost.map { _ in
                ACPRemoteMCPFilter.split(plannedWireServers.filter { $0 != builtInMCP?.server })
            }
            let wireMCPServers = mcpSplit.map { $0.kept + (builtInMCP.map { [$0.server] } ?? []) }
                ?? plannedWireServers
            let remoteMCPNotice: String?
            if let mcpSplit, !mcpSplit.droppedStdio.isEmpty {
                remoteMCPNotice = "MCP servers unavailable on remote host: \(mcpSplit.droppedStdio.joined(separator: ", "))"
            } else {
                remoteMCPNotice = nil
            }
            if let pendingAuthMethodId = session.pendingAuthMethodId {
                do {
                    try await connection.authenticate(methodId: pendingAuthMethodId)
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                        await connection.shutdown()
                        return
                    }
                    session.pendingAuthMethodId = nil
                } catch {
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                        await connection.shutdown()
                        return
                    }
                    do {
                        try await downgradeNegotiatingForkToTranscript(session: session)
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                    } catch {
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                        surfaceForkFallbackPersistenceFailure(error, on: session)
                        if connection.client is ACPBrokerClient {
                            await connection.detach()
                        } else {
                            await connection.shutdown()
                        }
                        return
                    }
                    let reason = ACPAuthFailure.message(from: error) ?? error.localizedDescription
                    session.setupState = .needsAuth(methods: initialized.authMethods, reason: reason)
                    session.agentState = .failed(reason)
                    // Same reasoning as the session-creation auth-failure
                    // branch below: this early return happens before the
                    // runner ever starts, so a fresh process's buffered
                    // initial notification is never consumed and can't
                    // correct a preserved-but-now-stale signed-in status.
                    if session.authStatus != nil, let fence = leaseFence(sessionId: sessionId) {
                        session.authStatus = nil
                        enqueuePersistence { persistence in
                            _ = try await persistence.setAuthStatus(sessionId: sessionId, status: nil, fence: fence)
                        }
                    }
                    await connection.shutdown()
                    return
                }
            }
            let isRemoteTakeover = host != nil && takeoverAttemptIDs[sessionId] != nil
            let restoreOperation: ACPSessionRestoreOperation = isRemoteTakeover
                ? (initialized.loadSession ? .loadStrict : .unavailable)
                : ACPSessionRestorePolicy.operation(
                    origin: session.origin,
                    canLoad: initialized.loadSession,
                    canResume: initialized.sessionCapabilities.supportsResume,
                    hasLocalTranscript: session.hasConversationTranscript
                )
            let shouldSuppressLoadReplay = (restoreOperation == .loadWithRecovery
                || restoreOperation == .loadStrict
                || restoreOperation == .resume)
                && !freshlyCreated
                && session.hydrationState == .ready
                && !session.transcript.messages.isEmpty
                && !(session.remoteSessionId ?? "").isEmpty
            let runnerConnectionOwnerID = attempt.id
            let runnerLeaseFence = leaseFence(sessionId: sessionId)
            let runner = ACPSessionRunner(session: session, connection: connection,
                                          sessionId: sessionId,
                                          worktreePath: worktreePath,
                                          agentEnv: agentEnvironment,
                                          remoteHost: remoteHost,
                                          usesRemoteHostRegistry: usesRemoteHostRegistry,
                                          suppressingLoadReplay: shouldSuppressLoadReplay,
                                          onDirtyCheck: onDirtyCheck,
                                          onLiveBufferRead: onLiveBufferRead,
                                          onUserCancel: { [weak elicitationCoordinator] in
                                              elicitationCoordinator?.cancelPendingInputs()
                                          },
                                          onCancelRequest: { [weak elicitationCoordinator] id in
                                              elicitationCoordinator?.cancelRequest(id: id) ?? false
                                          },
                                          onUnclaimedCancelRequest: { [weak elicitationCoordinator] id in
                                              elicitationCoordinator?.rememberWithdrawn(id: id)
                                          },
                                          mcpMessageRouter: mcpMessageRouter,
                                          onForegroundPromptEnded: { [weak elicitationCoordinator] promptID in
                                              elicitationCoordinator?.foregroundPromptEnded(promptID)
                                          },
                                          onAuthRequired: { [weak self] runner, _ in
                                              await self?.handleAuthRequiredRunner(
                                                runner,
                                                sessionId: sessionId
                                              )
                                          },
                                          onPersist: { [weak self] in self?.changeNotifier.post() },
                                          onMessageActivity: { [weak self] in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              self.noteMessageActivity(sessionId: sessionId)
                                          },
                                          onPromptWorkChanged: { [weak self] in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              self.sessions[sessionId]?.nextPromptActivity.send()
                                              self.onQueueChanged?(sessionId, self.retainedCleanupHasActivePromptWork(for: sessionId))
                                              self.remoteCoordinator?.wake(sessionId: sessionId)
                                          },
                                          onSuccessfulTurn: { [weak self] turn in
                                              guard let self, self.sessions[sessionId]?.readOnlyRestricted != true else { return }
                                              self.onSuccessfulTurn(turn)
                                          },
                                          requestsPredictedPrompt: { [weak self] in
                                              self?.requestsPredictedPrompts ?? false
                                          },
                                          onTurnCompleted: { [weak self] completion in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              // A review turn waits on its own completion, which read-only
                                              // sessions never report below.
                                              self.reviewTurnCompleted(completion, sessionId: sessionId)
                                              guard self.sessions[sessionId]?.readOnlyRestricted != true else { return }
                                              self.onTurnCompleted?(completion)
                                          },
                                          // A side question's spend is usage too, unlike its completion.
                                          onTurnUsage: { [weak self] completion in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              self.onTurnUsage?(completion)
                                          },
                                          onPermissionBlocked: { [weak self] blocker in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID,
                                                    self.sessions[sessionId]?.readOnlyRestricted != true
                                              else { return }
                                              self.onChildBlocked?(blocker)
                                          },
                                          onQueuedPromptDispatchRegistration: { [weak self] itemId in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID,
                                                    self.queuedPromptDispatchWaiters[sessionId]?[itemId] != nil
                                              else { return nil }
                                              return {
                                                  Task { @MainActor [weak self] in
                                                      guard let self,
                                                            self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                                      else { return }
                                                      self.resolveQueuedPromptDispatchWaiter(
                                                        sessionId: sessionId,
                                                        itemId: itemId
                                                      )
                                                  }
                                              }
                                          },
                                          onSessionTitleUpdated: { [weak self] title in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              self.refreshRecent()
                                              self.onSessionTitleUpdated?(sessionId, title)
                                              self.changeNotifier.post()
                                          },
                                          onUserPromptRecorded: { [weak self] text in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              self.onUserPromptRecorded?(sessionId, text)
                                          },
                                          localTitlesEnabled: localTitlesEnabled,
                                          autoResumeAfterUsageLimit: autoResumeAfterUsageLimit,
                                          localTitleGenerator: { [qwenTitleFallback] in
                                              await ACPLocalTitleGenerator.generate(from: $0, fallback: qwenTitleFallback)
                                          },
                                          onChipsObserved: { [weak self] agentId, chips in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              self.onChipsObserved?(agentId, self.effectiveRemoteHost(), chips)
                                          },
                                          onPersistedConfigOptionValues: { [weak self] values in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID,
                                                    let session = self.sessions[sessionId]
                                              else {
                                                  return
                                              }
                                              guard ACPConfigOption.currentValues(in: session.availableConfigOptions) == values else {
                                                  self.persist(session)
                                                  return
                                              }
                                              guard var row = self.persistedRows[sessionId] else { return }
                                              row.configOptionValues = values
                                              self.persistedRows[sessionId] = row
                                              self.replaceRecentRow(row)
                                          },
                                          onResumeTranscriptTail: { [weak self] in
                                              guard let self,
                                                    self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                              else { return }
                                              self.rememberTranscriptScrollAnchor(
                                                sessionId: sessionId,
                                                anchorMessageId: nil,
                                                anchorMessageIndex: nil,
                                                followsTail: true
                                              )
                                          },
                                          onCheckpointCapture: onCheckpointCapture,
                                          pluginContext: pluginContext,
                                          sessionReferenceContext: sessionReferenceContext,
                                          isConnectionCurrent: { [weak self] in
                                              self?.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                                          },
                                          ownerInstanceId: instanceId,
                                          persistence: persistence,
                                          persistedMessageCount: session.transcript.messages.count,
                                          canWrite: { [weak self] in
                                              self?.isWriter(for: sessionId) == true
                                          },
                                          validateLease: { [weak self] in
                                              await self?.confirmedWriterLease(for: sessionId) == true
                                          },
                                          leaseFenceProvider: { runnerLeaseFence })
            // Read live, so a provider installed after the runner still applies.
            runner.policy.autoRunAllowed = { [weak self] in
                await self?.autoRunAllowedProvider?(sessionId) ?? true
            }
            runner.onUnexpectedDisconnect = { [weak self] in
                self?.invalidateHookReview(sessionId: sessionId, ownerID: runnerConnectionOwnerID)
                Task { @MainActor in
                    guard let self,
                          self.connectionOwnerIDs[sessionId] == runnerConnectionOwnerID
                    else { return }
                    self.scheduleAutoReconnect(sessionId: sessionId)
                    self.onQueueChanged?(sessionId, self.retainedCleanupHasAutoReconnectWork(for: sessionId))
                }
            }
            var runnerStarted = false
            func startRunnerIfNeeded() {
                guard !runnerStarted else { return }
                runner.start()
                runnerStarted = true
                startedRunner = runner
            }
            // Consume `_auth/status_update` from here rather than from
            // `startRunnerIfNeeded()`: the session-creation call below can
            // fail for reasons that say nothing about auth (network drop,
            // timeout, any error `ACPAuthFailure.message(from:)` doesn't
            // recognize), and those paths return without ever starting the
            // runner. The agent's fresh status would stay buffered in the
            // client, leaving the restored `.needsAuth` banner applied after
            // `initialize` up even though the live adapter already reported
            // being signed in. Listening from here makes the status track the
            // live agent no matter how that call ends.
            runner.startAuthStatusListening()
            runner.startMCPMessageListening()
            // Swift does not allow `await` inside a `defer` body, so every
            // early-return between here and the runner's registration
            // (`runners[sessionId] = runner`, below) explicitly cancels and
            // flushes this listener instead of relying on scope-exit cleanup
            // — see each `earlyListenerRunner` call site, including the
            // catch block, where this is the only reference to this runner
            // still in scope.
            earlyListenerRunner = runner
            if shouldSuppressLoadReplay {
                startRunnerIfNeeded()
            }
            let hasPendingForkContext = session.forkRecord?.phase == .ready
                && session.forkRecord?.mechanism == .transcriptTransfer
                && session.forkRecord?.contextDeliveryPending == true
            let pendingRecovery = !hasPendingForkContext
                && persistedRows[sessionId]?.contextRecoveryPending == true
            var createdFreshRemoteSession = false
            let result: ACPSessionNewResult
            var restoreWarning: ACPSession.ContextRestoreWarning?
            let hasRestorableContext = !hasPendingForkContext && session.hasConversationTranscript
            var shouldHoldQueueForRecovery = pendingRecovery
                && !hasPendingForkContext
                && session.hasConversationTranscript
            if firstRunAttach {
                session.firstRunConnectingPhase = .creatingSession
            }
            if let fork = session.forkRecord, fork.phase == .negotiatingNative {
                let started = try await startForkTarget(
                    session: session,
                    fork: fork,
                    initialized: initialized,
                    attempt: attempt,
                    connection: connection,
                    wireMCPServers: wireMCPServers
                )
                result = started.result
                createdFreshRemoteSession = started.createdFreshRemoteSession
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                    // Teardown fenced this attempt out while the remote
                    // session was created (dispose closes the session and
                    // drops the attempt). When the close path is not already
                    // tracking this creation (`shouldCloseRemoteResultOnCompletion`),
                    // the agent still created the remote session, so this
                    // late result is the only handle on it — close it here;
                    // no later guard will run.
                    if !attempt.shouldCloseRemoteResultOnCompletion {
                        if disposingAttachments.contains(sessionId) || isDisposed {
                            try? await closeRemoteSession(
                                id: result.sessionId,
                                using: connection,
                                sessionCapabilities: initialized.sessionCapabilities
                            )
                        }
                        await connection.shutdown()
                    }
                    return
                }
            } else if freshlyCreated {
                let startupConfigOptions = await startupConfigOptions(
                    for: sessionId,
                    cwd: worktreePath,
                    using: connection,
                    sessionCapabilities: initialized.sessionCapabilities,
                    decide: true)
                result = try await performRemoteSessionCreation(
                    for: attempt,
                    using: connection,
                    sessionCapabilities: initialized.sessionCapabilities
                ) {
                    try await connection.newSession(
                        cwd: worktreePath,
                        mcpServers: wireMCPServers,
                        configOptions: startupConfigOptions,
                        brokerOperationKey: Self.brokerStartupOperationKey(
                            sessionId: sessionId,
                            method: "session/new"
                        )
                    )
                }
                dropAppliedInitialConfigOptions(startupConfigOptions, shownBy: result.configOptions, for: sessionId)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                    // Same late-result ownership as the fork guard above:
                    // the tracked remote-close path closes (and only then
                    // shuts down) through the disposal machinery.
                    if !attempt.shouldCloseRemoteResultOnCompletion {
                        if disposingAttachments.contains(sessionId) || isDisposed {
                            try? await closeRemoteSession(
                                id: result.sessionId,
                                using: connection,
                                sessionCapabilities: initialized.sessionCapabilities
                            )
                        }
                        await connection.shutdown()
                    }
                    return
                }
                createdFreshRemoteSession = true
            } else if let remoteId = session.remoteSessionId, !remoteId.isEmpty {
                if !hasPendingForkContext, session.hasConversationTranscript {
                    session.contextRecoveryStatus = .restoring
                }
                // With no hydrated transcript, a load's replay is held until
                // the adapter says it is whole, then shown at once, while the
                // runtime keeps starting. The end event changes nothing else:
                // the session is ready only after the response.
                let loadReplayEndID: String? = initialized.supportsLoadReplayEnd
                    && !shouldSuppressLoadReplay
                    && (restoreOperation == .loadStrict || restoreOperation == .loadWithRecovery)
                    ? UUID().uuidString : nil
                let loadSentAt = ContinuousClock.now
                if let loadReplayEndID {
                    runner.onLoadReplayEnd = {
                        acpLoadReplayLogger.notice(
                            "load history whole session=\(sessionId, privacy: .public) load=\(loadReplayEndID, privacy: .public) afterMs=\(ACPLoadReplayEnd.milliseconds(since: loadSentAt))")
                    }
                    runner.holdLoadReplay(untilEndOf: loadReplayEndID)
                    startRunnerIfNeeded()
                }
                func logLoadResponse(failed: Bool) {
                    guard let loadReplayEndID else { return }
                    acpLoadReplayLogger.notice(
                        "load response session=\(sessionId, privacy: .public) load=\(loadReplayEndID, privacy: .public) failed=\(failed) historyEarly=\(runner.loadReplayEndReceived) afterMs=\(ACPLoadReplayEnd.milliseconds(since: loadSentAt))")
                }
                switch restoreOperation {
                case .resume:
                    do {
                        result = try await connection.resumeSession(
                            cwd: worktreePath,
                            sessionId: remoteId,
                            mcpServers: wireMCPServers,
                            brokerOperationKey: Self.brokerStartupOperationKey(
                                sessionId: sessionId,
                                method: "session/resume",
                                remoteSessionId: remoteId
                            )
                        )
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            await connection.shutdown()
                            return
                        }
                        runner.finishSuppressingLoadReplay(
                            throughYieldedUpdateCount: connection.restoreReplayCutoff
                        )
                        if !pendingRecovery {
                            session.contextRecoveryStatus = nil
                        }
                        if session.origin != .alasCreated, !session.hasConversationTranscript {
                            restoreWarning = .init(
                                message: "Earlier messages remain in the agent and are not available in Alas.",
                                canSendTranscript: false
                            )
                        }
                    } catch {
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            await connection.shutdown()
                            return
                        }
                        runner.finishSuppressingLoadReplay(
                            throughYieldedUpdateCount: connection.client.yieldedUpdateCount
                        )
                        guard session.origin == .alasCreated,
                              ACPAuthFailure.message(from: error) == nil,
                              ACPAgentSettingsFailure(error: error) == nil,
                              ACPSessionHeld(error: error) == nil
                        else { throw error }
                        if host != nil {
                            await abandonEarlyListenerRunnerIfNeeded()
                            try await recoverRemoteConversation(session: session, attempt: attempt)
                            return
                        }
                        let startupConfigOptions = await startupConfigOptions(
                            for: sessionId, cwd: worktreePath, using: connection,
                            sessionCapabilities: initialized.sessionCapabilities)
                        result = try await performRemoteSessionCreation(
                            for: attempt,
                            using: connection,
                            sessionCapabilities: initialized.sessionCapabilities
                        ) {
                            try await connection.newSession(
                                cwd: worktreePath,
                                mcpServers: wireMCPServers,
                                configOptions: startupConfigOptions,
                                brokerOperationKey: Self.brokerStartupOperationKey(
                                    sessionId: sessionId,
                                    method: "session/new"
                                )
                            )
                        }
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            if !attempt.shouldCloseRemoteResultOnCompletion {
                                await connection.shutdown()
                            }
                            return
                        }
                        createdFreshRemoteSession = true
                        if !hasPendingForkContext, session.hasConversationTranscript {
                            shouldHoldQueueForRecovery = true
                            if isWriter(for: sessionId) {
                                persistContextRecoveryPending(sessionId: sessionId, pending: true)
                            }
                        }
                        if hasRestorableContext {
                            restoreWarning = .init(
                                message: ACPRestoreFailureMessage.message(from: error)
                                    ?? "Agent context could not be restored.",
                                canSendTranscript: session.hasConversationTranscript
                            )
                        }
                        if !hasPendingForkContext, session.hasConversationTranscript {
                            session.contextRecoveryStatus = .sendingTranscript
                        }
                    }
                case .loadStrict:
                    let loadOperationKey = Self.brokerStartupOperationKey(
                        sessionId: sessionId,
                        method: "session/load",
                        remoteSessionId: remoteId
                    )
                    func resumeAfterLoadFailure(_ error: any Error) async throws
                        -> ACPSessionNewResult {
                        guard !isRemoteTakeover, initialized.sessionCapabilities.supportsResume,
                              ACPAuthFailure.message(from: error) == nil,
                              ACPAgentSettingsFailure(error: error) == nil,
                              ACPSessionHeld(error: error) == nil
                        else { throw error }
                        let resumed = try await connection.resumeSession(
                            cwd: worktreePath,
                            sessionId: remoteId,
                            mcpServers: wireMCPServers,
                            brokerOperationKey: Self.brokerStartupOperationKey(
                                sessionId: sessionId,
                                method: "session/resume",
                                remoteSessionId: remoteId
                            )
                        )
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            throw CancellationError()
                        }
                        return resumed
                    }
                    func suppressFailedLoadReplayIfNeeded() async throws {
                        guard !shouldSuppressLoadReplay else { return }
                        await runner.awaitHeldLoadReplayDelivery()
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            throw CancellationError()
                        }
                        // A replay the adapter said is whole stays: it is
                        // the session's history even when the load fails.
                        guard !runner.loadReplayEndReceived else { return }
                        runner.discardHeldLoadReplay()
                        let target = connection.client.yieldedUpdateCount
                        guard target > 0 else { return }
                        runner.suppressLoadReplay(throughYieldedUpdateCount: target)
                        startRunnerIfNeeded()
                    }
                    func restoreStrictly() async throws -> (ACPSessionNewResult, resumed: Bool) {
                        do {
                            let loaded = try await connection.loadSession(
                                cwd: worktreePath,
                                sessionId: remoteId,
                                mcpServers: wireMCPServers,
                                brokerOperationKey: loadOperationKey,
                                loadReplayEndID: loadReplayEndID
                            )
                            logLoadResponse(failed: false)
                            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                                throw CancellationError()
                            }
                            return (loaded, false)
                        } catch {
                            logLoadResponse(failed: true)
                            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                                throw CancellationError()
                            }
                            try await suppressFailedLoadReplayIfNeeded()
                            guard error is ACPBrokerDurableCompletionReplayError else {
                                return (try await resumeAfterLoadFailure(error), true)
                            }
                        }
                        do {
                            // Reusing the stable key recovers successful results and lets
                            // ACPBrokerClient consume terminal completion cursors.
                            let loaded = try await connection.loadSession(
                                cwd: worktreePath,
                                sessionId: remoteId,
                                mcpServers: wireMCPServers,
                                brokerOperationKey: loadOperationKey
                            )
                            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                                throw CancellationError()
                            }
                            return (loaded, false)
                        } catch {
                            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                                throw CancellationError()
                            }
                            guard !(error is ACPBrokerDurableCompletionReplayError) else {
                                throw error
                            }
                            try await suppressFailedLoadReplayIfNeeded()
                            return (try await resumeAfterLoadFailure(error), true)
                        }
                    }
                    let restored = try await restoreStrictly()
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                        await connection.shutdown()
                        return
                    }
                    result = restored.0
                    // A replay the adapter said is whole is in Alas already.
                    if restored.resumed, !runner.loadReplayEndReceived {
                        restoreWarning = .init(
                            message: "Earlier messages remain in the agent and are not available in Alas.",
                            canSendTranscript: false
                        )
                    }
                    if shouldSuppressLoadReplay {
                        runner.finishSuppressingLoadReplay(
                            throughYieldedUpdateCount: connection.restoreReplayCutoff
                        )
                    } else if !restored.resumed {
                        // Nothing was hydrated to suppress the replay against,
                        // so it is applied live once the runner starts — but
                        // it is still history.
                        runner.treatLoadReplayAsHistory(
                            throughYieldedUpdateCount: connection.restoreReplayCutoff
                        )
                    }
                    if !pendingRecovery {
                        session.contextRecoveryStatus = nil
                    }
                case .loadWithRecovery:
                    do {
                        result = try await connection.loadSession(
                            cwd: worktreePath,
                            sessionId: remoteId,
                            mcpServers: wireMCPServers,
                            brokerOperationKey: Self.brokerStartupOperationKey(
                                sessionId: sessionId,
                                method: "session/load",
                                remoteSessionId: remoteId
                            ),
                            loadReplayEndID: loadReplayEndID
                        )
                        logLoadResponse(failed: false)
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            await connection.shutdown()
                            return
                        }
                        runner.finishSuppressingLoadReplay(
                            throughYieldedUpdateCount: connection.restoreReplayCutoff
                        )
                        if !shouldSuppressLoadReplay {
                            // See `.loadStrict`: an unsuppressed replay is
                            // still history.
                            runner.treatLoadReplayAsHistory(
                                throughYieldedUpdateCount: connection.restoreReplayCutoff
                            )
                        }
                        if !pendingRecovery {
                            session.contextRecoveryStatus = nil
                        }
                    } catch {
                        logLoadResponse(failed: true)
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            await connection.shutdown()
                            return
                        }
                        runner.finishSuppressingLoadReplay(
                            throughYieldedUpdateCount: connection.client.yieldedUpdateCount
                        )
                        await runner.awaitHeldLoadReplayDelivery()
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            await connection.shutdown()
                            return
                        }
                        // A partial replay is not shown; a whole one stays as
                        // the history the recovery below sends on.
                        if !runner.loadReplayEndReceived {
                            runner.discardHeldLoadReplay()
                        }
                        if ACPAuthFailure.message(from: error) != nil || ACPAgentSettingsFailure(error: error) != nil
                            || ACPSessionHeld(error: error) != nil {
                            throw error
                        }
                        if host != nil {
                            await abandonEarlyListenerRunnerIfNeeded()
                            try await recoverRemoteConversation(session: session, attempt: attempt)
                            return
                        }
                        let startupConfigOptions = await startupConfigOptions(
                            for: sessionId, cwd: worktreePath, using: connection,
                            sessionCapabilities: initialized.sessionCapabilities)
                        result = try await performRemoteSessionCreation(
                            for: attempt,
                            using: connection,
                            sessionCapabilities: initialized.sessionCapabilities
                        ) {
                            try await connection.newSession(
                                cwd: worktreePath,
                                mcpServers: wireMCPServers,
                                configOptions: startupConfigOptions,
                                brokerOperationKey: Self.brokerStartupOperationKey(
                                    sessionId: sessionId,
                                    method: "session/new"
                                )
                            )
                        }
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            if !attempt.shouldCloseRemoteResultOnCompletion {
                                await connection.shutdown()
                            }
                            return
                        }
                        createdFreshRemoteSession = true
                        if !hasPendingForkContext, session.hasConversationTranscript {
                            shouldHoldQueueForRecovery = true
                            // Guard the store write: if another instance took over
                            // while we were awaiting loadSession/newSession, do not
                            // persist recovery state to a session we no longer own.
                            if isWriter(for: sessionId) {
                                persistContextRecoveryPending(sessionId: sessionId, pending: true)
                            }
                        }
                        if hasRestorableContext {
                            restoreWarning = .init(
                                message: ACPRestoreFailureMessage.message(from: error)
                                    ?? "Agent context could not be restored.",
                                canSendTranscript: session.hasConversationTranscript
                            )
                        }
                        if !hasPendingForkContext, session.hasConversationTranscript {
                            session.contextRecoveryStatus = .sendingTranscript
                        }
                    }
                case .unavailable:
                    throw ACPSessionAttachError.remoteSessionUnsupported
                }
            } else {
                // Same startup key as a fresh session: one stopped before the
                // agent's id was saved resends exactly what it sent then.
                let startupConfigOptions = await startupConfigOptions(
                    for: sessionId,
                    cwd: worktreePath,
                    using: connection,
                    sessionCapabilities: initialized.sessionCapabilities)
                result = try await performRemoteSessionCreation(
                    for: attempt,
                    using: connection,
                    sessionCapabilities: initialized.sessionCapabilities
                ) {
                    try await connection.newSession(
                        cwd: worktreePath,
                        mcpServers: wireMCPServers,
                        configOptions: startupConfigOptions,
                        brokerOperationKey: Self.brokerStartupOperationKey(
                            sessionId: sessionId,
                            method: "session/new"
                        )
                    )
                }
                dropAppliedInitialConfigOptions(startupConfigOptions, shownBy: result.configOptions, for: sessionId)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                    if !attempt.shouldCloseRemoteResultOnCompletion {
                        await connection.shutdown()
                    }
                    return
                }
                createdFreshRemoteSession = true
                if !hasPendingForkContext, session.hasConversationTranscript {
                    shouldHoldQueueForRecovery = true
                    // Guard the store write: if another instance took over
                    // while we were awaiting newSession, do not persist
                    // recovery state to a session we no longer own.
                    if isWriter(for: sessionId) {
                        persistContextRecoveryPending(sessionId: sessionId, pending: true)
                    }
                }
                if hasRestorableContext {
                    restoreWarning = .init(
                        message: "Agent context could not be restored.",
                        canSendTranscript: session.hasConversationTranscript
                    )
                }
                if !hasPendingForkContext, session.hasConversationTranscript {
                    session.contextRecoveryStatus = .sendingTranscript
                }
            }
            if restoreWarning == nil, pendingRecovery, hasRestorableContext {
                restoreWarning = .init(
                    message: "Agent context could not be restored.",
                    canSendTranscript: session.hasConversationTranscript
                )
                if !hasPendingForkContext, session.hasConversationTranscript {
                    session.contextRecoveryStatus = .sendingTranscript
                }
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                if !attempt.shouldCloseRemoteResultOnCompletion {
                    await connection.shutdown()
                }
                return
            }
            if disposingAttachments.contains(sessionId) || isDisposed {
                if !attempt.shouldCloseRemoteResultOnCompletion {
                    await connection.shutdown()
                }
                await abandonEarlyListenerRunnerIfNeeded()
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            if var attaching = attachingConnections[sessionId], attaching.connection === connection {
                attaching.remoteSessionId = result.sessionId
                attachingConnections[sessionId] = attaching
                claimRemoteSessionCreationResult(result, for: attempt)
            }
            if let coordinator = try coordination() {
                try await coordinator.bind(sessionId: sessionId, remoteSessionId: result.sessionId)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                guard let boundLease = coordinator.lease(sessionId: sessionId), let localFence = leaseFence(sessionId: sessionId) else {
                    throw RemoteSessionUnavailable.ownershipLost
                }
                try await persistRemoteRecoveryBinding(sessionId: sessionId, lease: boundLease, localFence: localFence)
            }
            let providers: [ACPProviderInfo] = if initialized.providerCapabilities != nil {
                (try? await connection.listProviders()) ?? []
            } else {
                []
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                await connection.shutdown()
                return
            }
            // The adapter received this attach's MCP configuration: remember
            // which built-in server this broker generation's agent runs, so a
            // later attach that adopts it (after an app restart) can check it.
            if adoptedAgentServer == .configuredNow,
               let generation = brokerClient?.currentBrokerGeneration {
                builtInMCPSessionState.setAgentRecord(
                    builtInAgentFingerprint.map { .init(brokerGeneration: generation, fingerprint: $0) },
                    sessionId: sessionId
                )
                builtInMCPOutdatedAgentRestarts.remove(sessionId)
            }
            // Start the built-in MCP registration grace ONLY now — session
            // creation/restoration above has succeeded, which is when the
            // adapter actually received `wireMCPServers` and could spawn or
            // connect the built-in server. Arming it at composition time risks a
            // slow auth or a long restore marking a healthy session
            // `.notRegistered` before the harness ever saw the config. Guarded
            // by the attach epoch so a stale timer cannot clobber a newer row; a
            // late hello (or, for a reattached server, its first request) still
            // heals the row via AppState.
            // A remote session created on the adopted agent (a failed load
            // falls back to `session/new`) gets the MCP config again and
            // starts its own server, which must say hello. A hello the kept
            // server sent before this attach no longer proves anything.
            let staleHelloSequence: Int?
            if reattachedToRunningServer && createdFreshRemoteSession {
                reattachedToRunningServer = false
                session.builtInMCPReattachedToRunningServer = false
                session.builtInMCPRequiresFreshHello = true
                staleHelloSequence = helloBeforeAttach?.sequence
                // A request or the old hello may have marked the row while the
                // load was still in flight; only the new server's hello counts.
                if !MCPRegistrationDecision.isCurrentHello(
                    builtInMCPHello?(sessionId)?.sequence,
                    staleSequence: staleHelloSequence
                ) {
                    session.builtInMCPRegistration = .unknown
                }
            } else {
                staleHelloSequence = nil
            }
            if shouldTrackBuiltInRegistration {
                let reattachedToRunningServer = reattachedToRunningServer
                mcpRegistrationLogger.notice(
                    "grace armed session=\(sessionId, privacy: .public) epoch=\(mcpRegistrationEpoch) afterAttach=\(ContinuousClock.now - mcpAttachStartedAt, privacy: .public) state=\("\(session.builtInMCPRegistration)", privacy: .public) freshRemoteSession=\(createdFreshRemoteSession)"
                )
                Task { @MainActor [weak self, weak session] in
                    try? await Task.sleep(for: MCPRegistrationDecision.helloGrace)
                    guard let self, let session,
                          self.mcpRegistrationAttachEpoch[sessionId] == mcpRegistrationEpoch
                    else { return }
                    // Don't downgrade a row that already registered.
                    if session.builtInMCPRegistration == .registered { return }
                    let record = self.builtInMCPHello?(sessionId)
                    let helloSeen = MCPRegistrationDecision.isCurrentHello(
                        record?.sequence,
                        staleSequence: staleHelloSequence)
                    session.builtInMCPRegistration = MCPRegistrationDecision.resolve(
                        evidence: helloSeen ? .hello : .none,
                        graceElapsed: MCPRegistrationDecision.graceCanWarn(toolScope: builtInToolScope),
                        reattachedToRunningServer: reattachedToRunningServer)
                    mcpRegistrationLogger.notice(
                        "grace elapsed session=\(sessionId, privacy: .public) epoch=\(mcpRegistrationEpoch) afterAttach=\(ContinuousClock.now - mcpAttachStartedAt, privacy: .public) resolved=\("\(session.builtInMCPRegistration)", privacy: .public) recordedHello=\(record.map { "\($0.transport.rawValue)#\($0.sequence)" } ?? "none", privacy: .public) staleSequence=\(staleHelloSequence.map(String.init) ?? "none", privacy: .public)"
                    )
                }
            }
            // Sessions that start from loaded context (native fork, imported
            // agent session) skip the fresh-session preamble. When native
            // subagents are off, they still need the one-time delegation
            // guidance, so queue it once if nothing was ever queued or sent.
            let needsDelegationGuidance = nativeSubagentsDisabled
                && !session.mcpPreambleSent
                && session.pendingMCPPreamble == nil
            if createdFreshRemoteSession || needsDelegationGuidance {
                let preambleMode: ACPMCPPreambleMode
                let userServerNames: [String]
                if case .external = spec.mcpInjection {
                    // The `.external` (pi) status provider resolves an
                    // all-transports plan (http/sse force-enabled) because
                    // pi-mcp-adapter — unlike pi-acp's own ACP MCP support —
                    // can reach those transports. `wireMCPServers` here was
                    // planned against pi's real (http/sse-less)
                    // capabilities and would drop them, so the preamble must
                    // use the external status's resolved names instead.
                    userServerNames = session.mcpExternalStatus?.userServerNames ?? []
                    let serverAvailability = session.mcpExternalStatus?.adapterServerAvailability ?? .notInstalled
                    preambleMode = .cli(serverAvailability: serverAvailability)
                } else {
                    userServerNames = wireMCPServers.map(\.name)
                        .filter { $0 != builtInMCP?.server.name }
                        .filter { !(ggMCP != nil && $0 == GGMCPInjection.serverName) }
                    // The agent's policy blocks the built-in server: its tools
                    // come through the CLI, the other servers still attach.
                    preambleMode = session.builtInMCPPolicyBlock != nil && cliEnvActive ? .builtInViaCLI : .mcp
                }
                let ggSignal = ggPreambleProvider?(worktreePath) ?? GGPreambleSignal.none
                let ggStackContext: GGPreambleStackContext? = {
                    switch ggSignal {
                    case .none: return nil
                    case .generic:
                        return .init(stackName: nil, entryCount: nil, ggMCPAttached: ggMCP != nil)
                    case let .stack(name, entryCount):
                        return .init(stackName: name, entryCount: entryCount, ggMCPAttached: ggMCP != nil)
                    }
                }()
                let issue = issuePreambleProvider?(worktreeId)
                let delegationMechanism = ACPNativeDelegationSupport.resolve(agentID: session.agentId).mechanism
                let devicesAvailable = deviceToolsAvailable()
                let peerNames = delegationPeerNamesProvider()
                func preambleText(_ mode: ACPMCPPreambleMode) -> String? {
                    ACPMCPPromptPreamble.text(
                        builtInTools: mode == .mcp
                            ? builtInMCP?.toolScope
                            : (cliEnvActive ? .full : nil),
                        isDelegated: mode == .mcp
                            ? (builtInMCP?.isDelegated == true)
                            : (cliParentSessionId != nil),
                        userServerNames: userServerNames,
                        builtInServerName: builtInMCP?.server.name ?? BuiltInAlasMCP.serverName,
                        mode: mode,
                        ggStack: ggStackContext,
                        issue: issue,
                        nativeSubagentsDisabled: nativeSubagentsDisabled,
                        nativeDelegationMechanism: delegationMechanism,
                        computerUseAvailable: computerUseAvailable,
                        deviceToolsAvailable: devicesAvailable,
                        isPeerChild: mode == .mcp
                            ? (builtInMCP?.isPeerChild == true)
                            : (cliParentSessionId.flatMap(ACPPeerParent.serverId(from:)) != nil),
                        delegationPeerNames: peerNames,
                        hiddenToolGroups: mode == .mcp ? (builtInMCP?.hiddenToolGroups ?? []) : [],
                        claudeArtifactTool: session.agentId == ACPManagedAdapterDescriptor.claude.agentID
                    )
                }
                let preamble = preambleText(preambleMode)
                if isWriter(for: sessionId) {
                    session.pendingMCPPreamble = preamble
                    session.mcpPreambleSent = false
                    persistMCPPreamble(sessionId: sessionId, pendingText: preamble, sent: false)
                }
                // The policy probe may still find a block; keep the CLI twin
                // until it answers (`useCLIPreambleForBlockedBuiltIn`).
                blockedBuiltInPreambles[sessionId] = nil
                if preambleMode == .mcp, shouldTrackBuiltInRegistration, remoteHost == nil, cliEnvActive,
                   let preamble, let cli = preambleText(.builtInViaCLI) {
                    blockedBuiltInPreambles[sessionId] = (mcp: preamble, cli: cli)
                }
            }
            // Abort the commit if we were taken over OR the manager was disposed
            // while we awaited spawn/initialize — never register a runner or
            // persist for a session we no longer (or never will) own.
            // `attachSucceeded` stays false so the defer releases the lease
            // and stops the heartbeat/writerWatch.
            let shouldAbortAttach: Bool
            if isDisposed {
                shouldAbortAttach = true
            } else {
                shouldAbortAttach = !(await confirmedWriterLease(for: sessionId))
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                await connection.shutdown()
                return
            }
            if shouldAbortAttach {
                if attachingConnections[sessionId]?.connection === connection,
                   (isDisposed || disposingAttachments.contains(sessionId)) {
                    try? await closeRemoteSession(
                        id: result.sessionId,
                        using: connection,
                        sessionCapabilities: initialized.sessionCapabilities
                    )
                    await connection.shutdown()
                } else if attachingConnections[sessionId]?.connection === connection {
                    await connection.detach()
                }
                startedRunner?.stop()
                await startedRunner?.flushPersistence()
                await abandonEarlyListenerRunnerIfNeeded()
                session.agentState = .idle
                if !isDisposed { beginMirroring(sessionId: sessionId) }   // don't start a mirror on a disposed manager
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            session.remoteSessionId = result.sessionId
            session.availableModels = result.availableModels
            session.availableModes = result.availableModes
            session.currentModel = result.currentModel
            session.currentMode = result.currentMode
            // An attach result without suggestions keeps whatever hydration
            // restored, so a restart never blanks the pills/chips in the
            // attach window; the persisted row is refreshed only from a
            // genuinely non-empty result.
            if !result.promptSuggestions.isEmpty || session.promptSuggestions.isEmpty {
                session.promptSuggestions = result.promptSuggestions
            }
            persistPromptSuggestions(session.promptSuggestions, for: sessionId)
            session.availableConfigOptions = result.configOptions
            session.providerCapabilities = initialized.providerCapabilities
            session.goalCapability = initialized.goalCapability
            session.availableProviders = providers
            session.contextRestoreWarning = restoreWarning
            // An empty model list tells the catalog this agent advertised no
            // models on a live connection; it never erases a remembered list.
            onChipsObserved?(session.agentId, effectiveRemoteHost(), session.chipState)
            guard await persistSessionRemoteId(session, attempt: attempt) else {
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                    await connection.shutdown()
                    return
                }
                session.remoteSessionId = persistedRows[sessionId]?.remoteSessionId
                if isDisposed {
                    await connection.shutdown()
                } else {
                    await connection.detach()
                }
                startedRunner?.stop()
                await startedRunner?.flushPersistence()
                await abandonEarlyListenerRunnerIfNeeded()
                session.agentState = .idle
                if !isDisposed { beginMirroring(sessionId: sessionId) }
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            if pendingRecovery, session.hydrationState == .ready, !hasRestorableContext {
                // Only a hydrated transcript can establish that no context needs transfer.
                persistContextRecoveryPending(sessionId: sessionId, pending: false)
            }
            let localModelAfterRemoteIdPersist = session.currentModel
            connection.acknowledgeDurableSessionResponses()
            startRunnerIfNeeded()
            // No end event: the held load replay is history, applied now as
            // before the end event existed.
            runner.releaseHeldLoadReplay()
            if attachingConnections[sessionId]?.connection === connection {
                attachingConnections[sessionId] = nil
            }
            modelModeRestorationGates[sessionId] = ModelModeRestorationGate(token: UUID())
            runner.admitsNewTurns = { [weak self] in self?.admitsNewWork() ?? false }
            runners[sessionId] = runner
            keepElicitationCoordinator = true
            attachSucceeded = true
            // The attach survived on whatever namespace it used; the pending
            // fresh-namespace requirement is satisfied.
            pendingFreshBrokerNamespaces.remove(sessionId)
#if DEBUG
            await afterRunnerRegistrationForTesting?(sessionId)
#endif
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            // Drain a pending model/mode picked during the post-takeover window.
            // The load result just above overwrote `currentModel`/`currentMode`
            // with the agent's restored values. Reapply + persist the user's
            // choice before dispatching queued or transcript-recovery prompts.
            let loadedMode = session.currentMode
            // A new session nobody picked a model for starts on the curated
            // one, if the agent still lists it. A picked model, even one
            // `session/new` already applied, removed the session from the set.
            let curatedModel = startsOnCuratedModel.remove(sessionId).flatMap { _ in
                ModelCuration.preferredModelID(
                    ids: session.chipState.models?.options.map(\.id) ?? [],
                    agentID: session.agentId,
                    curation: modelCurationProvider?(session.agentId))
            }
            let modelToRestore = pendingModel.removeValue(forKey: sessionId)
                ?? (localModelAfterRemoteIdPersist != result.currentModel ? localModelAfterRemoteIdPersist : persistedModel)
                ?? curatedModel
            if case .configOption(let id) = session.chipState.models?.source,
               let loadedValue = result.configOptions.first(where: { $0.id == id })?.currentStringValue {
                let shouldPersistLoadedModel = modelToRestore == nil && session.currentModel != loadedValue
                session.currentModel = loadedValue
                if shouldPersistLoadedModel {
                    persist(session)
                }
            }
            let optionsRevisionBeforeModelRestore = session.availableConfigOptionsRevision
            if let m = modelToRestore {
                let remoteId = session.remoteSessionId ?? sessionId
                switch session.chipState.models?.source {
                case .configOption(let id):
                    guard let index = session.availableConfigOptions.firstIndex(where: { $0.id == id }),
                          let loadedOption = result.configOptions.first(where: { $0.id == id }) else { break }
                    let loadedValue = loadedOption.currentStringValue
                    guard m != loadedValue else { break }
                    let loadedModel = session.currentModel
                    session.availableConfigOptions[index] = loadedOption.withCurrentValue(.string(m))
                    do {
                        let baselineConfigOptions = session.availableConfigOptions
                        let baselineConfigOptionsRevision = session.availableConfigOptionsRevision
                        let updated = try await runner.connection.setConfigOption(
                            sessionId: remoteId, configId: id, value: .string(m))
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                        let stillRestoringModel = session.availableConfigOptions
                            .first { $0.id == id }?.currentValue == .string(m)
                        if session.currentModel == loadedModel, stillRestoringModel {
                            session.currentModel = m
                            if !updated.isEmpty,
                               let merged = ACPConfigOption.mergingSuccessfulSetResponse(
                                   updated, configId: id, selectedValue: .string(m),
                                   currentConfigOptions: session.availableConfigOptions,
                                   baselineConfigOptions: baselineConfigOptions,
                                   baselineConfigOptionsRevision: baselineConfigOptionsRevision,
                                   currentConfigOptionsRevision: session.availableConfigOptionsRevision) {
                                session.availableConfigOptions = merged
                            }
                            persist(session)
                        }
                    } catch {
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                        if session.currentModel == loadedModel {
                            if let currentIndex = session.availableConfigOptions.firstIndex(where: { $0.id == id }),
                               session.availableConfigOptions[currentIndex].currentValue == .string(m) {
                                session.availableConfigOptions[currentIndex] = loadedOption
                            }
                            session.currentModel = loadedValue
                            persist(session)
                        }
                    }
                case .model, nil:
                    let loadedModel = session.currentModel
                    guard m != result.currentModel else { break }
                    do {
                        try await runner.connection.setModel(sessionId: remoteId, modelId: m)
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                        if session.currentModel == loadedModel {
                            session.currentModel = m
                            persist(session)
                        }
                    } catch {
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                        if session.currentModel == loadedModel {
                            persist(session)
                        }
                    }
                case .mode:
                    break
                }
            }
            let pendingModeToRestore = pendingMode.removeValue(forKey: sessionId)
            // A config-option mode chip (Claude, Codex) with a saved value is
            // restored with the other config options. `currentMode` only
            // tracks the legacy `current_mode_update` and can be stale, so
            // replaying it here would clobber the loaded mode before that
            // restore runs. Without a saved value it is the only record left.
            let modeRestoredByConfigOption: Bool = {
                guard case .configOption(let id) = session.chipState.mode?.source else { return false }
                return persistedConfigOptionValues[id] != nil
            }()
            let modeToRestore = pendingModeToRestore
                ?? (modeRestoredByConfigOption ? nil : persistedMode).flatMap { persisted in
                    persisted != loadedMode
                        && result.availableModes.contains(where: { $0.id == persisted })
                        ? persisted
                        : nil
                }
            if let modeToRestore,
               session.currentMode == loadedMode {
                let remoteId = session.remoteSessionId ?? sessionId
                session.currentMode = modeToRestore
                do {
                    try await runner.connection.setMode(sessionId: remoteId, modeId: modeToRestore)
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                    if session.currentMode == modeToRestore {
                        persist(session)
                    }
                } catch {
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                    if session.currentMode == modeToRestore {
                        session.currentMode = loadedMode
                        persist(session)
                    }
                }
            }
            let configBackedModelId: String? = {
                guard case .configOption(let id) = session.chipState.models?.source else { return nil }
                return id
            }()
            // A model switch can publish the new model's config options after
            // the `session/set_model` reply, resetting levels such as thinking
            // to the new model's default. Give that update a bounded wait
            // before restoring pending values, then send them even when they
            // match the pre-switch state, so the user's choice wins. Only a
            // switch that took effect counts, and the values stay queued
            // during the wait so a superseded attempt leaves them for the next.
            let modelSwitched = modelToRestore != nil
                && modelToRestore != result.currentModel
                && session.currentModel == modelToRestore
            // With a plain `session/set_model` nothing writes the options
            // locally, so a changed revision means the refresh already landed.
            var optionsAlreadyRefreshed = false
            if case .model? = session.chipState.models?.source {
                optionsAlreadyRefreshed = session.availableConfigOptionsRevision != optionsRevisionBeforeModelRestore
            }
            // An adapter may also advertise an option (thinking) only after
            // `session/new`, with or without a model switch, and may publish
            // several updates on the way. A pending value no current option
            // accepts keeps waiting until some update accepts it or the
            // deadline passes. A value the old options already accept has no
            // protocol signal for "the relevant refresh", so after a model
            // switch it gets one bounded wait for the next update.
            let hasUnacceptedPendingValue: () -> Bool = { [unowned self] in
                self.pendingConfigOptionValues[sessionId]?.contains { id, value in
                    !(session.availableConfigOptions.first { $0.id == id }?.acceptsPersistedValue(value) ?? false)
                } ?? false
            }
            let refreshDeadline = ContinuousClock.now.advanced(by: delegatedReasoningRefreshTimeout)
            var waitOnceAfterSwitch = modelSwitched && !optionsAlreadyRefreshed
            while pendingConfigOptionValues[sessionId]?.isEmpty == false,
                  hasUnacceptedPendingValue() || waitOnceAfterSwitch {
                let remaining = ContinuousClock.now.duration(to: refreshDeadline)
                guard remaining > .zero else { break }
                let changed = await configOptionsChange(of: session, within: remaining)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
                waitOnceAfterSwitch = false
                if !changed { break }
            }
            let pendingUserConfigOptionValues = pendingConfigOptionValues.removeValue(forKey: sessionId) ?? [:]
            let userConfigOptionEditRevisionsAtRestoreStart = session.userConfigOptionEditRevisionsSnapshot()
            await restoreConfigOptionValues(
                persistedConfigOptionValues,
                pendingUserValues: pendingUserConfigOptionValues,
                userEditRevisionsAtAttachStart: userConfigOptionEditRevisionsAtAttachStart,
                userEditRevisionsAtRestoreStart: userConfigOptionEditRevisionsAtRestoreStart,
                excluding: configBackedModelId,
                resendPendingValues: modelSwitched,
                in: session,
                using: runner,
                attempt: attempt
            )
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                // Superseded mid-restore: the next attach re-sends what may not
                // have landed (a repeat is harmless), unless the session is gone.
                if sessions[sessionId] === session {
                    for (configId, value) in pendingUserConfigOptionValues
                    where pendingConfigOptionValues[sessionId]?[configId] == nil {
                        pendingConfigOptionValues[sessionId, default: [:]][configId] = value
                    }
                }
                return
            }
            await flushDeferredConfigOptionUpdates(for: session, using: runner, attempt: attempt)
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            session.isRestoringPersistedConfigOptions = false
            persist(session)
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
                  session.agentState == .spawning else { return }
            while true {
                await waitForModelModeRestorationEdits(for: sessionId, attempt: attempt, session: session)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
                      session.agentState == .spawning else { return }
                await flushDeferredModelModeUpdates(for: session, using: runner, attempt: attempt)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
                      session.agentState == .spawning else { return }
                let attachmentStillCurrent: Bool
                if isDisposed || sessions[sessionId] !== session || runners[sessionId] !== runner {
                    attachmentStillCurrent = false
                } else {
                    attachmentStillCurrent = await confirmedWriterLease(for: sessionId)
                        && isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session)
                        && sessions[sessionId] === session
                        && runners[sessionId] === runner
                        && !isDisposed
                }
                guard attachmentStillCurrent else {
                    attachSucceeded = false
                    if runners[sessionId] === runner {
                        runners[sessionId] = nil
                        recordUnreportedUsage(of: runner)
                        runner.stop()
                        await runner.flushPersistence()
                        guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                            return
                        }
                        if isDisposed {
                            await runner.connection.shutdown()
                        } else {
                            await runner.connection.detach()
                            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                                return
                            }
                            session.agentState = .idle
                            session.clearConnectionRecovery()
                            beginMirroring(sessionId: sessionId)
                        }
                        await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                    }
                    return
                }
                guard modelModeRestorationGates[sessionId]?.inFlightEdits == 0,
                      deferredModelModeUpdates[sessionId]?.isEmpty ?? true
                else { continue }
                break
            }
            modelModeRestorationGates[sessionId] = nil
            // Every connection starts in the agent's default mode. A side
            // session re-enters a read-only one before its queue can drain,
            // and stays unready if it relies on one and can't.
            if session.readOnlyRestricted {
                // An unattended reviewer has no fallback: nobody reads a
                // warning that read-only isn't guaranteed. One in a checkout
                // of its own can't edit the worktree, so it runs without.
                let modeAccepted = session.unattendedReview
                    ? await enterReadOnlyMode(session) || session.workingDirectory != nil
                    : await enterSideSessionMode(session)
                guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
                      session.agentState == .spawning else { return }
                guard modeAccepted else {
                    session.agentState = .failed(ACPSideQuestionError.unsafeMode.localizedDescription)
                    stderrTask.cancel()
                    return
                }
            }
            await runner.reconcileBackgroundTasks(
                adapterSurvived: (connection.client as? ACPBrokerClient)?.adoptedRunningAgent == true
                    && !createdFreshRemoteSession,
                previousTaskIds: previousBackgroundTaskIds)
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session),
                  session.agentState == .spawning else { return }
            session.agentState = .ready
            session.settingsFailure = nil
            session.heldElsewhere = nil
            let completedRecovery = session.completeConnectionRecovery()
            scheduledReconnectTasks.removeValue(forKey: sessionId)?.task.cancel()
            if session.queue.contains(where: { $0.status == .sending }) {
                if session.restoreQueue(session.queue, markLegacySendingUncertain: true, useLiveTranscript: true) {
                    persistQueue(for: session)
                }
            }
            let consumedDirectTurn = session.directTurnInFlight
            if session.consumeInterruptedTurns(resume: continueInterruptedSessions()) {
                persistQueue(for: session)
            }
            if consumedDirectTurn { persistDirectTurnInFlight(for: session) }
            if let remoteMCPNotice {
                runner.appendAndPersistSystemNotice(remoteMCPNotice)
            }
            if completedRecovery {
                runner.appendAndPersistSystemNotice("Agent reconnected.")
            }
            if adoptedAgentServer == .outdated {
                if builtInMCPOutdatedAgentRestarts.insert(sessionId).inserted {
                    mcpRegistrationLogger.notice(
                        "outdated agent server session=\(sessionId, privacy: .public): restarting the agent once idle"
                    )
                    // Checked before the queue drains, so neither a queued
                    // prompt nor a running turn ever reaches the outdated agent
                    // only to be cut off by the restart.
                    runner.restartAgentWhenIdle = { [weak self] in
                        Task { @MainActor [weak self] in
                            await self?.restartAgentWithOutdatedBuiltInMCP(sessionId: sessionId)
                        }
                    }
                } else {
                    mcpRegistrationLogger.notice(
                        "outdated agent server session=\(sessionId, privacy: .public): still adopted after a restart; leaving it"
                    )
                }
            }
            if runner.restartAgentWhenIdle != nil {
                // Transcript recovery and force-sent prompts are left to the
                // replacement attach: sent here, they would reach the agent
                // about to be replaced and clear recovery state it never kept.
                // The flush restarts now if idle, else at the next idle point.
                runner.flushQueueIfIdle()
            } else if !shouldHoldQueueForRecovery || !sendTranscriptAsContext(sessionId: sessionId, agentName: nil) {
                // A recovery refused outright holds the queue like one that
                // failed in flight: these prompts need the context it carries.
                if case .failed = session.contextRecoveryStatus, shouldHoldQueueForRecovery {
                } else if !sendPendingQueueForceSend(sessionId: sessionId) {
                    runner.flushQueueIfIdle()
                }
            }
            stderrTask.cancel()
        } catch {
            // Awaits (not just cancels) the listener before anything below
            // inspects `session.authStatus` — a live update the listener was
            // mid-way through applying when this failure fired must be
            // allowed to land first, so the auth-failure branch further down
            // decides whether to clear it using the true final value rather
            // than a stale one caught mid-flight.
            await abandonEarlyListenerRunnerIfNeeded()
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                await connection.shutdown()
                return
            }
            if error is CancellationError {
                invalidateHookReview(sessionId: sessionId, retire: true)
                startedRunner?.stop()
                await startedRunner?.flushPersistence()
                if connection.client is ACPBrokerClient { await connection.detach() } else { await connection.shutdown() }
                session.agentState = .disconnected
                session.lastError = nil
                stderrTask.cancel()
                await releaseWriterLease(sessionId: sessionId, attempt: attempt)
                return
            }
            let durableReplay = error as? ACPBrokerDurableCompletionReplayError
            let durableRetry = durableReplay.flatMap {
                $0.outcome.error == nil ? $0 : nil
            }
            let terminalReplayError: (any Error)? = durableReplay?.outcome.error.map {
                ACPClientError.jsonrpc($0)
            }
            let wasNegotiatingFork = session.forkRecord?.phase == .negotiatingNative
            var downgradePersistenceError: (any Error)?
            if durableRetry == nil, !(error is ACPCodexHooksBrokerMismatchError) {
                do {
                    try await downgradeNegotiatingForkToTranscript(session: session)
                    guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                        await connection.shutdown()
                        return
                    }
                    if wasNegotiatingFork, session.forkRecord?.phase == .ready {
                        connection.acknowledgeDurableSessionResponses()
                    }
                } catch {
                    downgradePersistenceError = error
                }
            }
            // Direct stdio still delivers stderr separately. Broker failures carry
            // their drained diagnostic in the terminal error itself.
            if connection.client is ACPStdioClient {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else {
                await connection.shutdown()
                return
            }
            stderrTask.cancel()
            let surfacedError = downgradePersistenceError
                ?? terminalReplayError
                ?? durableRetry?.underlying
                ?? error
            let rpc: JSONRPCError?
            if let direct = surfacedError as? JSONRPCError { rpc = direct }
            else if case ACPClientError.jsonrpc(let wrapped) = surfacedError { rpc = wrapped }
            else if let raw = surfacedError as? ACPBrokerRawRPCError { rpc = raw.rpcError }
            else if let replay = surfacedError as? ACPBrokerDurableCompletionReplayError { rpc = replay.outcome.error }
            else { rpc = nil }
            let brokerStderr = rpc?.code == -32074
                ? AnyCodable.object(rpc?.data)?["stderr"] as? String
                : nil
            let tail = brokerStderr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? stderrBuffer.tail()
            let authReason = ACPAuthFailure.message(from: surfacedError)
            let settingsFailure = ACPAgentSettingsFailure(error: surfacedError)
            session.settingsFailure = settingsFailure
            let held = ACPSessionHeld(error: surfacedError)
            session.heldElsewhere = held
            let baseMessage = authReason
                ?? settingsFailure?.message
                ?? held?.message
                ?? rpc.map { "ACP error \($0.code): \($0.message)" }
                ?? surfacedError.localizedDescription
            let base = downgradePersistenceError == nil
                ? "ACP session attach failed: \(baseMessage)"
                : baseMessage
            let full = tail.isEmpty ? base : base + "\nstderr: " + tail
            session.lastError = downgradePersistenceError != nil || authReason == nil ? full : nil
            session.contextRecoveryStatus = nil
            if downgradePersistenceError != nil {
                session.agentState = .failed(full)
            } else if let authReason {
                session.setupState = .needsAuth(methods: session.authMethods, reason: authReason)
                session.agentState = .failed(authReason)
                // Drop a status the failure contradicts: leaving a signed-in
                // pill right next to this very banner is the exact confusion
                // the preserved-status path above risks whenever the agent's
                // own first notification never lands (an `initialize` that
                // throws fails before the auth-status listener is even
                // started, and a broker-adopted reattach never re-emits at
                // all).
                //
                // A signed-out status is the one kind an auth failure agrees
                // with rather than refutes, so it stays — whether it was
                // restored or just confirmed live by the listener started
                // before session creation.
                if session.authStatus != nil,
                   session.authStatus?.kind != ACPAuthStatus.Kind.none,
                   let fence = leaseFence(sessionId: sessionId) {
                    session.authStatus = nil
                    enqueuePersistence { persistence in
                        _ = try await persistence.setAuthStatus(sessionId: sessionId, status: nil, fence: fence)
                    }
                }
            } else {
                session.agentState = .failed(full)
            }
            startedRunner?.stop()
            await startedRunner?.flushPersistence()
            let shouldPreserveBroker = connection.client is ACPBrokerClient
                && session.forkRecord?.phase == .negotiatingNative
            if durableRetry != nil || shouldPreserveBroker {
                await connection.detach()
            } else {
                await connection.shutdown()
            }
            await releaseWriterLease(sessionId: sessionId, attempt: attempt)
            guard isCurrentAttachment(sessionId: sessionId, attempt: attempt, session: session) else { return }
            if held != nil, connection.negotiatedSessionRead {
                startFollowing(session, cwd: worktreePath)
            }
            scheduleScheduledQueueReconnect(sessionId: sessionId)
        }
    }

    /// Idempotent recovery entry point. Called by the composer and explicit
    /// recovery actions when the pane's agent isn't `.ready`. A no-op for
    /// states that already represent in-flight or live agents.
    public func reattach(to sessionId: ACPSession.ID) async {
        guard let session = sessions[sessionId] else { return }
        switch session.agentState {
        case .spawning, .ready: return
        case .idle, .disconnected, .failed:
            let isRecovering = session.connectionRecoveryState != nil
            if isRecovering {
                session.beginConnectionRecoveryAttempt()
            }
            let attachmentOwnerID = await attach(to: sessionId, freshlyCreated: false)
            if isRecovering,
               attachmentOwnerID != nil,
               connectionOwnerIDs[sessionId] == attachmentOwnerID,
               session.agentState != .ready {
                session.exhaustConnectionRecovery()
            }
        }
    }

    /// A retired runner's own usage reports are dropped once it no longer owns the connection, so whatever it has not
    /// reported yet, a turn in flight or one held behind it, is recorded here.
    private func recordUnreportedUsage(of runner: ACPSessionRunner?) {
        for usage in runner?.takeUnreportedUsage() ?? [] {
            onTurnUsage?(usage)
        }
    }

    /// Replaces an attach that has stopped making progress, keeping the
    /// persisted session and pending queue available to the next connection.
    public func restartConnection(to sessionId: ACPSession.ID) async {
        guard !isDisposed, let session = sessions[sessionId],
              restartValidationIDs[sessionId] == nil, !restartingConnections.contains(sessionId) else { return }
        let validationID = UUID()
        restartValidationIDs[sessionId] = validationID
        defer {
            if restartValidationIDs[sessionId] == validationID { restartValidationIDs.removeValue(forKey: sessionId) }
        }
        guard await permitsStoredBrokerRestore(sessionId: sessionId), !isDisposed,
              sessions[sessionId] === session, restartValidationIDs[sessionId] == validationID,
              restartingConnections.insert(sessionId).inserted
        else { return }
        restartValidationIDs.removeValue(forKey: sessionId)
        var ownsRestartLatch = true
        takeoverAttemptIDs.removeValue(forKey: sessionId)
        session.connectionRestartInProgress = true
        retainSession(id: sessionId)
        defer {
            if ownsRestartLatch {
                session.connectionRestartInProgress = false
                restartingConnections.remove(sessionId)
            }
            releaseSession(id: sessionId)
        }

        let freshlyCreated = ACPSessionAttachFreshness.isFresh(
            restoredFromPersistence: session.restoredFromPersistence,
            remoteSessionId: session.remoteSessionId
        )
        let wasRecovering = session.connectionRecoveryState != nil
        if wasRecovering {
            session.beginConnectionRecoveryAttempt()
        }
        cancelAutoReconnect(sessionId: sessionId)
        let oldAttempt = supersedeAttachmentAttempt(for: sessionId)
        cancelledInFlightAttachments.remove(sessionId)
        let replacementAttempt = AttachmentAttempt()
        attachmentAttempts[sessionId] = replacementAttempt
        defer {
            if attachmentAttempts[sessionId] === replacementAttempt {
                _ = supersedeAttachmentAttempt(for: sessionId)
            }
            if sessions[sessionId] !== session {
                disposingAttachments.remove(sessionId)
            }
        }
        connectionOwnerIDs[sessionId] = replacementAttempt.id
        retireBuiltInMCPAttachment(sessionId: sessionId)
        brokerCallbackOwnerIDs[sessionId] = nil

        let oldLeaseToken = oldAttempt?.leaseToken ?? ownedLeaseTokens[sessionId]
        let oldAttachingConnection = attachingConnections.removeValue(forKey: sessionId)?.connection
        let oldRunner = runners.removeValue(forKey: sessionId)
        replacementAttempt.retiringRunner = oldRunner
        let unhandedQueueDispatches = oldRunner?.takeUnhandedQueueDispatchesForTeardown() ?? []
        recordUnreportedUsage(of: oldRunner)
        let oldAttemptConnection = oldAttempt?.connection
        let oldConnection = oldAttemptConnection ?? oldAttachingConnection ?? oldRunner?.connection
        let oldBrokerClient = oldAttempt?.brokerClient ?? (oldConnection?.client as? ACPBrokerClient)
        let inheritedRetiringConnection = oldAttempt?.retiringConnection
        oldAttempt?.retiringConnection = nil
        let retiringConnection = inheritedRetiringConnection
            // Runner registration precedes completion of model/mode/config
            // restoration, so the active attach attempt may still reference
            // this same connection. Once a runner owns it, keep it alive
            // until the replacement initializes regardless of that attempt.
            ?? oldRunner?.connection
        replacementAttempt.retiringConnection = retiringConnection
        replacementAttempt.connection = oldConnection === retiringConnection ? nil : oldConnection
        // A previous attempt may have discovered a wedged broker after its
        // own replacement connection was already attached; that attach then
        // delegated here. Honor the flag it could not consume itself, and a
        // pending requirement left behind by an already-deregistered attempt.
        replacementAttempt.requiresFreshBrokerNamespace =
            (oldAttempt?.requiresFreshBrokerNamespace ?? false)
            || pendingFreshBrokerNamespaces.contains(sessionId)
#if DEBUG
        await beforeRestartRunnerStopForTesting?(sessionId)
#endif
        guard sessions[sessionId] === session,
              isCurrentAttachment(sessionId: sessionId, attempt: replacementAttempt, session: session)
        else { return }
        oldRunner?.invalidateActivePrompt()
        oldRunner?.stop()
        replacementAttempt.retiringRunner = nil
        elicitationCoordinators.removeValue(forKey: sessionId)?.stop()
        stopHeartbeat(sessionId: sessionId)
        stopWriterWatch(sessionId: sessionId)
        endMirroring(sessionId: sessionId)
        session.agentState = .idle
        session.transcript.streamingState = .idle
        let queueChangedAtRestore = session.restoreQueue(
            session.queue,
            markLegacySendingUncertain: true,
            knownUnsentDispatches: unhandedQueueDispatches,
            useLiveTranscript: true
        )
        session.lastError = nil
        session.setupState = .checking
        if let oldRunner {
            _ = await runBounded(timeout: restartTeardownTimeout) {
                await oldRunner.flushPersistence()
            }
            guard sessions[sessionId] === session,
                  isCurrentAttachment(sessionId: sessionId, attempt: replacementAttempt, session: session)
            else { return }
        }
        if queueChangedAtRestore || !unhandedQueueDispatches.isEmpty {
            // The old runner may have persisted its provisional generation
            // marker before the restart invalidated its transport handoff.
            // Persist normalized provenance and answered-prompt removal under
            // the still-owned lease before a later restore can reload them.
            persistQueue(for: session)
            _ = await runBounded(timeout: restartTeardownTimeout) {
                await self.flushPersistence()
            }
            guard sessions[sessionId] === session,
                  isCurrentAttachment(sessionId: sessionId, attempt: replacementAttempt, session: session)
            else { return }
        }
        if let oldConnection {
            if oldConnection !== replacementAttempt.retiringConnection {
                let shutdownOutcome = await runBounded(timeout: restartTeardownTimeout) {
                    if oldAttemptConnection != nil {
                        // A startup RPC may still be pending in the broker. Detach
                        // leaves that process alive, so close this attempt's
                        // generation before retrying with its stable operation key.
                        await oldConnection.shutdown()
                    } else {
                        await oldConnection.detach()
                    }
                }
                if oldBrokerClient != nil, case .timedOut = shutdownOutcome {
                    replacementAttempt.requiresFreshBrokerNamespace = true
                    pendingFreshBrokerNamespaces.insert(sessionId)
                }
            }
        } else if let oldBrokerClient {
            let shutdownOutcome = await runBounded(timeout: restartTeardownTimeout) {
                await oldBrokerClient.shutdown()
            }
            if case .timedOut = shutdownOutcome {
                replacementAttempt.requiresFreshBrokerNamespace = true
                pendingFreshBrokerNamespaces.insert(sessionId)
            }
        }
        guard sessions[sessionId] === session,
              isCurrentAttachment(sessionId: sessionId, attempt: replacementAttempt, session: session)
        else { return }
        await releaseWriterLease(sessionId: sessionId, leaseToken: oldLeaseToken)
        guard sessions[sessionId] === session,
              isCurrentAttachment(sessionId: sessionId, attempt: replacementAttempt, session: session)
        else { return }
        // The replacement attempt now owns connection state. Let a later
        // restart supersede it if an ACP RPC stalls instead of keeping the
        // restart latch held until the entire attach returns.
        ownsRestartLatch = false
        session.connectionRestartInProgress = false
        restartingConnections.remove(sessionId)
        await runAttachmentAttempt(
            replacementAttempt,
            to: sessionId,
            freshlyCreated: freshlyCreated
        )
        if wasRecovering,
           connectionOwnerIDs[sessionId] == replacementAttempt.id,
           session.agentState != .ready {
            session.exhaustConnectionRecovery()
        }
    }

    /// Bypasses the automatic retry delay without racing its sleeping task.
    /// Remote failures resume the bounded retry policy after the immediate
    /// attempt; local adapter exits remain manual.
    public func reconnectNow(to sessionId: ACPSession.ID) async {
        guard let session = sessions[sessionId],
              !session.connectionRestartInProgress,
              !restartingConnections.contains(sessionId)
        else { return }
        cancelAutoReconnect(sessionId: sessionId)
        onQueueChanged?(sessionId, false)
        await restartConnection(to: sessionId)
        guard sessions[sessionId]?.agentState != .ready,
              effectiveRemoteHost() != nil
        else { return }
        scheduleAutoReconnect(sessionId: sessionId)
        onQueueChanged?(sessionId, retainedCleanupHasAutoReconnectWork(for: sessionId))
    }

    public func bootstrapScheduledQueueSessions(
        onBootstrapped: (@MainActor (ACPSession.ID) -> Void)? = nil
    ) async -> [ACPSession.ID] {
        await previousManagerDisposal?.value
        let ids: [ACPSession.ID]
        do {
            ids = try await persistence.scheduledQueueSessionIds()
        } catch {
            persistenceError = error.localizedDescription
            return []
        }
        let tasks: [Task<ACPSession.ID?, Never>] = ids.map { id in
            Task<ACPSession.ID?, Never> { @MainActor in
                guard await persistedSessionRow(id: id) != nil,
                      placeholderSession(id: id) != nil
                else { return nil }
                await hydrateIfNeeded(id: id)
                guard let session = sessions[id],
                      session.queue.contains(where: {
                          $0.status == .pending && $0.lastError == nil && $0.scheduledAt != nil
                      })
                else { return nil }
                if hasDueReconnectSchedule(in: session) {
                    await reattach(to: id)
                }
                scheduleScheduledQueueReconnect(sessionId: id)
                onBootstrapped?(id)
                return id
            }
        }
        var bootstrapped: [ACPSession.ID] = []
        for task in tasks {
            if let id = await task.value { bootstrapped.append(id) }
        }
        return bootstrapped
    }

    /// Attaches sessions whose turn was in flight when the app last exited,
    /// so attach completion can continue them without the user opening the
    /// tab. Only runs with "Continue interrupted sessions after restart".
    public func bootstrapInterruptedQueueSessions(
        onBootstrapped: (@MainActor (ACPSession.ID) -> Void)? = nil
    ) async -> [ACPSession.ID] {
        guard continueInterruptedSessions() else { return [] }
        await previousManagerDisposal?.value
        let ids: [ACPSession.ID]
        do {
            ids = try await persistence.interruptedQueueSessionIds()
        } catch {
            persistenceError = error.localizedDescription
            return []
        }
        let tasks: [Task<ACPSession.ID?, Never>] = ids.map { id in
            Task<ACPSession.ID?, Never> { @MainActor in
                guard await persistedSessionRow(id: id) != nil,
                      placeholderSession(id: id) != nil
                else { return nil }
                await hydrateIfNeeded(id: id)
                guard let session = sessions[id], session.agentState != .ready else { return nil }
                if case .needsAuth = session.setupState { return nil }
                await reattach(to: id)
                onBootstrapped?(id)
                return id
            }
        }
        var bootstrapped: [ACPSession.ID] = []
        for task in tasks {
            if let id = await task.value { bootstrapped.append(id) }
        }
        return bootstrapped
    }

    /// Remote SSH channel drops are commonly transient. Reuse the regular
    /// reattach path so restoration and queued-prompt handling stay identical.
    public func scheduleAutoReconnect(sessionId: ACPSession.ID) {
        scheduleScheduledQueueReconnect(sessionId: sessionId)
        guard let session = sessions[sessionId],
              effectiveRemoteHost() != nil
        else { return }

        cancelAutoReconnect(sessionId: sessionId)
        let generation = UUID()
        autoReconnectTaskGenerations[sessionId] = generation
        autoReconnectTasks[sessionId] = Task { @MainActor [weak self, weak session] in
            defer {
                if let self, self.autoReconnectTaskGenerations[sessionId] == generation {
                    self.autoReconnectTaskGenerations.removeValue(forKey: sessionId)
                    self.autoReconnectTasks.removeValue(forKey: sessionId)
                    self.scheduleScheduledQueueReconnect(sessionId: sessionId)
                    self.onQueueChanged?(sessionId, false)
                }
            }

            let maxAttempts = ACPReconnectPolicy.delays.count
            var attemptIndex = 0
            while let delay = ACPReconnectPolicy.delay(forAttempt: attemptIndex),
                  !Task.isCancelled {
                attemptIndex += 1
                session?.scheduleConnectionRecoveryAttempt(
                    attemptIndex,
                    maxAttempts: maxAttempts,
                    retryAt: Date().addingTimeInterval(delay)
                )
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !Task.isCancelled,
                      let session = self.sessions[sessionId]
                else { return }
                if let host = self.effectiveRemoteHost(),
                   RemoteHostStatusStore.shared.isOffline(host) {
                    continue
                }
                await self.reattach(to: sessionId)
                if session.agentState == .ready { return }
            }

            guard !Task.isCancelled,
                  let session = self?.sessions[sessionId],
                  session.agentState != .ready
            else { return }
            session.exhaustConnectionRecovery(attempts: maxAttempts)
        }
    }

    private func scheduleScheduledQueueReconnect(sessionId: ACPSession.ID) {
        guard let session = sessions[sessionId],
              session.agentState != .ready,
              let scheduledAt = earliestReconnectSchedule(in: session)
        else {
            scheduledReconnectTasks.removeValue(forKey: sessionId)?.task.cancel()
            return
        }
        if case .needsAuth = session.setupState {
            scheduledReconnectTasks.removeValue(forKey: sessionId)?.task.cancel()
            return
        }
        if let existing = scheduledReconnectTasks[sessionId] {
            guard existing.deadline != scheduledAt else { return }
            existing.task.cancel()
        }
        retainSession(id: sessionId)
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.scheduledReconnectTasks[sessionId]?.deadline == scheduledAt {
                    self?.scheduledReconnectTasks.removeValue(forKey: sessionId)
                }
                self?.releaseSession(id: sessionId)
            }
            try? await Task.sleep(for: .seconds(max(0, scheduledAt.timeIntervalSinceNow)))
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshScheduledReconnectQueue(sessionId: sessionId)
                guard !Task.isCancelled else { return }
                guard let session = self.sessions[sessionId],
                      self.hasDueReconnectSchedule(in: session)
                else { return }
                if case .needsAuth = session.setupState { return }
                await self.reattach(to: sessionId)
                if self.sessions[sessionId]?.agentState == .ready {
                    self.runners[sessionId]?.flushQueueIfIdle()
                    return
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        scheduledReconnectTasks[sessionId] = (scheduledAt, task)
    }

    private func refreshScheduledReconnectQueue(sessionId: ACPSession.ID) async {
        guard let session = sessions[sessionId] else { return }
        do {
            session.restoreQueue(
                try await persistence.loadQueue(sessionId: sessionId),
                markLegacySendingUncertain: true
            )
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    private func earliestReconnectSchedule(in session: ACPSession) -> Date? {
        session.queue.compactMap { item -> Date? in
            guard item.lastError == nil,
                  item.status == .pending || item.status == .sending
            else { return nil }
            return item.scheduledAt
        }.min()
    }

    private func hasDueReconnectSchedule(in session: ACPSession) -> Bool {
        session.queue.contains { item in
            item.lastError == nil
                && (item.status == .pending || item.status == .sending)
                && (item.scheduledAt?.timeIntervalSinceNow ?? .greatestFiniteMagnitude) <= 0
        }
    }

    public func transcriptContextPrompt(for session: ACPSession, agentName: String?) -> String? {
        guard session.hasConversationTranscript else { return nil }
        let markdown = ACPTranscriptMarkdown.document(
            title: session.title,
            agentName: agentName,
            messages: session.transcript.messages
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !markdown.isEmpty else { return nil }
        return """
        The previous agent context for this pane could not be restored. Use the transcript below as background context for future turns. Do not summarize or repeat it back unless I ask.

        \(markdown)
        """
    }

    @discardableResult
    public func sendTranscriptAsContext(sessionId: ACPSession.ID, agentName: String?) -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard !mergingForks.contains(sessionId), let session = sessions[sessionId],
              let runner = runners[sessionId],
              session.contextRestoreWarning?.canSendTranscript == true,
              session.agentState == .ready,
              session.transcript.streamingState == .idle,
              let prompt = transcriptContextPrompt(for: session, agentName: agentName)
        else { return false }

        guard runner.sendRecoveryContext(prompt, flushQueueOnCompletion: false, onCompleted: { delivered in
            if delivered {
                self.persistContextRecoveryPending(sessionId: sessionId, pending: false)
                session.contextRestoreWarning = nil
                session.markContextRecoveryRestored()
                if !self.sendPendingQueueForceSend(sessionId: sessionId) {
                    self.runners[sessionId]?.flushQueueIfIdle()
                }
            } else {
                session.contextRecoveryStatus = .failed("Transcript recovery failed.")
            }
        }) else { return false }
        session.contextRecoveryStatus = .sendingTranscript
        return true
    }

    @discardableResult
    private func sendPendingQueueForceSend(sessionId: ACPSession.ID) -> Bool {
        guard let session = sessions[sessionId],
              let runner = runners[sessionId]
        else { return false }
        guard let itemIds = pendingQueueForceSends.removeValue(forKey: sessionId) else { return false }
        var sent = false
        for itemId in itemIds.reversed() where session.queue.contains(where: { $0.id == itemId && $0.status == .pending }) {
            _ = session.retryQueueItem(id: itemId)
            sent = session.forceQueueItem(id: itemId) || sent
        }
        if sent {
            runner.persistQueue()
            runner.flushQueueIfIdle()
        }
        if sent {
            onQueueChanged?(sessionId, true)
        }
        return sent
    }

    /// Enqueue a prompt into a session whose agent isn't `.ready` yet.
    /// Mirrors `ACPSessionRunner`'s `.enqueue` intent so the persisted
    /// queue looks identical regardless of which side wrote it. The
    /// existing `flushQueueIfIdle()` call inside `attach()` will drain
    /// these items once the agent becomes `.ready`.
    public func enqueueWhileRecovering(
        text: String,
        attachments: [ACPMessage.Attachment],
        draft: ACPComposerDraft? = nil,
        scheduledAt: Date? = nil,
        delegatedSource: ACPDelegatedPromptSource? = nil,
        normalUserTurn: Bool = false,
        into sessionId: ACPSession.ID,
        onQueuedPromptEnqueued: (@MainActor (UUID) -> Void)? = nil,
        onPersisted: (@MainActor (_ persisted: Bool) -> Void)? = nil
    ) {
        guard legacyRuntimeAllowed(sessionId) else { onPersisted?(false)
        return }
        guard !mergingForks.contains(sessionId), let session = sessions[sessionId] else {
            Task { @MainActor in onPersisted?(false) }
            return
        }
        let blocks = ACPSessionRunner.blocks(text: text, attachments: attachments)
        let scheduledId: UUID?
        if let scheduledAt {
            scheduledId = session.enqueueScheduled(blocks: blocks, scheduledAt: scheduledAt, draft: draft, delegatedSource: delegatedSource)
            if normalUserTurn, let scheduledId { session.normalQueuedTurnIDs.insert(scheduledId) }
        } else {
            let queuedPromptId = UUID()
            session.enqueue(id: queuedPromptId, blocks: blocks, draft: draft, delegatedSource: delegatedSource)
            if normalUserTurn { session.normalQueuedTurnIDs.insert(queuedPromptId) }
            onQueuedPromptEnqueued?(queuedPromptId)
            scheduledId = nil
        }
        let queueSnapshot = queueSnapshotForPersistence(for: session)
        let fence = leaseFence(sessionId: sessionId)
        guard onPersisted != nil else {
            enqueuePersistence { persistence in
                let items = await queueSnapshot()
                _ = try await persistence.upsertQueue(
                    sessionId: sessionId,
                    items: items,
                    fence: fence
                )
            }
            return
        }
        let task = enqueuePersistenceResult { persistence in
            let items = await queueSnapshot()
            return try await persistence.upsertQueue(sessionId: sessionId, items: items, fence: fence)
        }
        beginManagerQueuePersistence(sessionId: sessionId)
        session.pendingQueuePersistenceCount += 1
        Task { @MainActor in
            let persisted = await task.value == true
            session.pendingQueuePersistenceCount -= 1
            if !persisted, let scheduledId {
                if session.removeFromQueue(id: scheduledId) {
                    let queueSnapshot = queueSnapshotForPersistence(for: session)
                    let fence = leaseFence(sessionId: sessionId)
                    let rollback = enqueuePersistence { persistence in
                        let items = await queueSnapshot()
                        _ = try await persistence.upsertQueue(
                            sessionId: sessionId,
                            items: items,
                            fence: fence
                        )
                    }
                    await rollback.value
                }
            }
            endManagerQueuePersistence(sessionId: sessionId)
            if persisted,
               !sendPendingQueueForceSend(sessionId: sessionId) {
                if pendingQueueForceSends[sessionId]?.isEmpty == false {
                    Task { @MainActor in await reattach(to: sessionId) }
                } else if session.contextRecoveryStatus == nil {
                    runners[sessionId]?.flushQueueIfIdle()
                }
            }
            onPersisted?(persisted)
        }
    }

    /// `ahead` queues the prompt before anything that has not gone out yet:
    /// a delegated child's initial prompt stays first even when a human
    /// queued something in its tab while the model selection was pending.
    @discardableResult
    public func enqueueDelegatedPrompt(
        text: String,
        source: ACPDelegatedPromptSource,
        into sessionId: ACPSession.ID,
        ahead: Bool = false,
        requiringWriter: Bool = false
    ) async -> Bool {
        await enqueueDelegatedPrompts([(text, source)], into: sessionId, ahead: ahead, requiringWriter: requiringWriter)
    }

    /// Accepts a snapshot of inbox deliveries before dispatching any of them.
    /// Child results can extend an unsent batch while the parent is busy.
    @discardableResult
    public func enqueueDelegatedPrompts(
        _ prompts: [(text: String, source: ACPDelegatedPromptSource)],
        into sessionId: ACPSession.ID,
        ahead: Bool = false,
        requiringWriter: Bool = false
    ) async -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard !mergingForks.contains(sessionId), let suggestionSession = sessions[sessionId] else { return false }
        suggestionSession.nextPromptWorkCount += 1
        defer { suggestionSession.nextPromptWorkCount -= 1 }
        let deliveryFence = leaseFence(sessionId: sessionId)
        guard !requiringWriter || deliveryFence != nil else { return false }
        await awaitBackfill(id: sessionId)
        guard !requiringWriter || leaseFence(sessionId: sessionId) == deliveryFence else { return false }
        guard !mergingForks.contains(sessionId), let session = sessions[sessionId] else { return false }
        var seen = session.queue.compactMap(\.delegatedSource)
        seen += session.transcript.messages.compactMap { message in
            guard case .user(_, _, _, _, let source, _) = message else { return nil }
            return source
        }
        let pending = prompts.filter { prompt in
            guard !seen.contains(where: { $0.isSameDelivery(as: prompt.source) }) else { return false }
            seen.append(prompt.source)
            return true
        }
        guard !pending.isEmpty else { return true }
        let source = ACPDelegatedPromptSource.batch(pending.map(\.source))
        let text = pending.map(\.text).joined(separator: "\n\n")
        let blocks = ACPSessionRunner.blocks(text: text, attachments: [])
        let batchIndex = source.isFromChild && !ahead ? session.queue.firstIndex {
            $0.delegatedSource?.isFromChild == true && $0.status == .pending
                && !$0.transcriptRecorded && !$0.deliveryUncertain
                && $0.lastError == nil && $0.scheduledAt == nil
        } : nil
        let previousItem = batchIndex.map { session.queue[$0] }
        let itemID: UUID
        if let batchIndex, let previousItem, let previousSource = previousItem.delegatedSource {
            var item = previousItem
            item.blocks = [.text(previousItem.blocks.compactMap { block -> String? in
                guard case .text(let text) = block else { return nil }
                return text
            }.joined() + "\n\n" + text)]
            item.delegatedSource = .batch([previousSource, source])
            session.queue[batchIndex] = item
            itemID = item.id
        } else {
            itemID = UUID()
            session.enqueue(id: itemID, blocks: blocks, delegatedSource: source, ahead: ahead)
        }
        let fence = deliveryFence ?? leaseFence(sessionId: sessionId)
        let queueSnapshot = queueSnapshotForPersistence(for: session)
        beginManagerQueuePersistence(sessionId: sessionId)
        session.pendingQueuePersistenceCount += 1
        let task = enqueuePersistenceResult { persistence in
            let items = await queueSnapshot()
            return try await persistence.upsertQueue(sessionId: sessionId, items: items, fence: fence)
        }
        let persisted = await task.value == true
        session.pendingQueuePersistenceCount -= 1
        endManagerQueuePersistence(sessionId: sessionId)
        guard persisted else {
            if let index = session.queue.firstIndex(where: { $0.id == itemID }) {
                if let previousItem { session.queue[index] = previousItem }
                else { session.queue.remove(at: index) }
            }
            runners[sessionId]?.flushQueueIfIdle()
            return false
        }
        runners[sessionId]?.flushQueueIfIdle()
        return true
    }

    /// Applies a delegated child's requested model, then reasoning, on its
    /// live connection, returning only after the agent acknowledges each
    /// change. Unlike the composer pickers (`setModel(for:)`,
    /// `setConfigOption(for:)`), nothing is optimistic or rolled back
    /// silently: an id the agent did not advertise, or a refused change,
    /// throws so the caller can fail the child before its first prompt.
    /// Reasoning is resolved after the model because the agent may offer
    /// different levels per model; an agent that publishes those levels only
    /// after `session/set_model` gets a bounded wait for them before the
    /// reasoning is rejected.
    public func applyDelegatedModelSelection(
        _ selection: ACPDelegatedModelSelection,
        to id: ACPSession.ID
    ) async throws {
        guard legacyRuntimeAllowed(id) else { throw ACPV2PreviewManagerError.viewOnly }
        guard !isDisposed, let session = sessions[id], runners[id] != nil, session.agentState == .ready else {
            throw ACPDelegatedModelSelectionError.sessionUnavailable
        }
        session.nextPromptWorkCount += 1
        defer { session.nextPromptWorkCount -= 1 }
        var modelChanged = false
        if let model = selection.model,
           let step = try ACPSessionOrchestrationPolicy.liveModelStep(
               model: model, agentId: session.agentId, chip: session.chipState.models
           ) {
            try await applyDelegatedSelectionStep(step, setting: "model", to: session)
            modelChanged = true
        }
        if let reasoning = selection.reasoning,
           let step = try await delegatedReasoningStep(
               reasoning, in: session, afterModelChange: modelChanged
           ) {
            try await applyDelegatedSelectionStep(step, setting: "reasoning", to: session)
        }
        // The tab's model picker is not held; a change made while reasoning
        // was being applied must not let the prompt run on another model.
        if let model = selection.model, session.chipState.models?.currentId != model {
            throw ACPDelegatedModelSelectionError.rejected(
                agentId: session.agentId, setting: "model", value: model,
                reason: "the model changed while the selection was being applied"
            )
        }
        persist(session)
    }

    /// Validates a requested reasoning level against the session's thinking
    /// control. After a model switch the agent may not have published the
    /// new model's levels yet (its `session/set_model` reply can precede the
    /// config options update), so a failed check waits for the next update,
    /// up to `delegatedReasoningRefreshTimeout`, and checks again. Without a
    /// switch, or once the wait runs out, the last error stands. After a
    /// switch the level is always sent, even when the chip already shows it:
    /// that value may be the old model's, and the new one may reset it.
    private func delegatedReasoningStep(
        _ reasoning: String,
        in session: ACPSession,
        afterModelChange: Bool
    ) async throws -> ACPDelegatedSelectionStep? {
        let runner = runners[session.id]
        let deadline = ContinuousClock.now.advanced(by: delegatedReasoningRefreshTimeout)
        var waitExpired = !afterModelChange
        while true {
            do {
                let step = try ACPSessionOrchestrationPolicy.liveReasoningStep(
                    reasoning: reasoning, agentId: session.agentId, chip: session.chipState.thinking
                )
                if step == nil, afterModelChange,
                   case .configOption(let id)? = session.chipState.thinking?.source {
                    return .setConfigOption(id: id, value: reasoning)
                }
                return step
            } catch {
                guard !waitExpired else { throw error }
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero {
                waitExpired = true
            } else {
                waitExpired = !(await configOptionsChange(of: session, within: remaining))
            }
            // A reconnect during the wait means the replacement connection
            // may not carry the model this selection set.
            guard sessions[session.id] === session, runner != nil, runners[session.id] === runner else {
                throw ACPDelegatedModelSelectionError.sessionUnavailable
            }
        }
    }

    /// Whether the session's config options change within `timeout`.
    private func configOptionsChange(of session: ACPSession, within timeout: Duration) async -> Bool {
        // Snapshot and subscribe in one main-actor turn, so an update landing
        // before the wait starts is buffered rather than missed. The tracked
        // property's signal fires in `willSet`; the waiter resumes after the
        // assignment.
        let revision = session.availableConfigOptionsRevision
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let subscription = session.$availableConfigOptions.signal.observe { _ in continuation.yield() }
        defer {
            subscription.cancel()
            continuation.finish()
        }
        let outcome = await runBounded(timeout: timeout) {
            for await _ in changes { return }
        }
        if case .succeeded = outcome { return true }
        return session.availableConfigOptionsRevision != revision
    }

    /// Arms the hold for a delegated child still applying its selection, or
    /// lifts a pending one whose delegation has since become ready or failed
    /// (possibly in another instance sharing the store). For a failed child
    /// the parent's initial prompt is dropped from the queue first, whether
    /// or not a hold was armed here. A released hold is never re-armed, and
    /// an unknown answer changes nothing.
    private func resolveDelegatedSelectionHold(_ id: ACPSession.ID) async {
        guard let resolver = delegatedSelectionHoldResolver,
              sessions[id]?.delegatedSelectionHold != .released,
              let decision = await resolver(id),
              let session = sessions[id]
        else { return }
        switch decision {
        case .hold:
            session.holdPromptsForDelegatedSelection()
        case .release:
            if session.holdsPromptsForDelegatedSelection { releaseDelegatedSelectionHold(id) }
        case .discard(let messageId):
            let discarded = await discardDelegatedPrompt(messageId: messageId, in: id)
            if discarded, sessions[id] === session, session.holdsPromptsForDelegatedSelection {
                releaseDelegatedSelectionHold(id)
            }
        }
    }

    /// Holds every prompt in a delegated child's queue, including composer
    /// submits, until `releaseDelegatedSelectionHold`. The coordinator calls
    /// this for a child it is starting; restored sessions get it from
    /// `delegatedSelectionHoldResolver` at attach.
    /// `selection` also goes with the session's first `session/new` where
    /// the agent can take it there; `applyDelegatedModelSelection` still
    /// checks it afterwards and sets whatever did not apply.
    public func holdPromptsForDelegatedSelection(_ id: ACPSession.ID, selection: ACPDelegatedModelSelection? = nil) {
        sessions[id]?.holdPromptsForDelegatedSelection()
        if let selection { delegatedStartupSelections[id] = selection }
    }

    /// Lifts the hold once the child is ready on its selection, or durably
    /// failed. Prompts a human queued in the tab stay and go out.
    public func releaseDelegatedSelectionHold(_ id: ACPSession.ID) {
        guard let session = sessions[id], session.releaseDelegatedSelectionHold() else { return }
        runners[id]?.flushQueueIfIdle()
    }

    /// Drops a failing child's delegated prompt from its queue, and waits for
    /// the queue to be written without it, so the prompt cannot come back on
    /// a later hydration once the failed phase has lifted the hold. Also
    /// writes the queue when the prompt was already withheld in memory.
    /// Returns whether it is durably gone; true when this instance has no
    /// hydrated copy of the session, which leaves nothing here to dispatch.
    public func discardDelegatedPrompt(messageId: String, in id: ACPSession.ID) async -> Bool {
        guard let session = sessions[id], session.hydrationState == .ready else { return true }
        if let item = session.queue.first(where: { $0.delegatedSource?.messageId == messageId }),
           !session.removeFromQueue(id: item.id) {
            return false
        }
        let queueSnapshot = queueSnapshotForPersistence(for: session)
        let fence = leaseFence(sessionId: id)
        beginManagerQueuePersistence(sessionId: id)
        session.pendingQueuePersistenceCount += 1
        let task = enqueuePersistenceResult { persistence in
            let items = await queueSnapshot()
            return try await persistence.upsertQueue(sessionId: id, items: items, fence: fence)
        }
        let persisted = await task.value == true
        session.pendingQueuePersistenceCount -= 1
        endManagerQueuePersistence(sessionId: id)
        return persisted
    }

    /// Takes a delegated prompt out of a hydrated session's queue before it
    /// can be dispatched, returning its text. Startup recovery uses this for
    /// a child that crashed after queueing its initial prompt but before it
    /// was marked ready: the prompt must wait until the model selection is
    /// re-verified. Safe with a runner attached only while the selection
    /// hold keeps the queue from draining (a restored tab can attach first).
    /// The caller re-queues it, or persists the queue without it on failure.
    public func withholdQueuedDelegatedPrompt(messageId: String, in id: ACPSession.ID) -> String? {
        guard let session = sessions[id],
              runners[id] == nil || session.holdsPromptsForDelegatedSelection,
              let item = session.queue.first(where: { $0.delegatedSource?.messageId == messageId }),
              session.removeFromQueue(id: item.id)
        else { return nil }
        return item.blocks.compactMap { block -> String? in
            guard case .text(let text) = block else { return nil }
            return text
        }.joined()
    }

    private func applyDelegatedSelectionStep(
        _ step: ACPDelegatedSelectionStep,
        setting: String,
        to session: ACPSession
    ) async throws {
        guard sessions[session.id] === session, let runner = runners[session.id] else {
            throw ACPDelegatedModelSelectionError.sessionUnavailable
        }
        let remoteId = session.remoteSessionId ?? session.id
        switch step {
        case .setModel(let model):
            do {
                try await runner.connection.setModel(sessionId: remoteId, modelId: model)
            } catch {
                throw ACPDelegatedModelSelectionError.rejected(
                    agentId: session.agentId, setting: setting, value: model,
                    reason: error.localizedDescription
                )
            }
            // A reconnect or lease turnover while awaiting means the
            // replacement connection never received this selection.
            guard sessions[session.id] === session, runners[session.id] === runner else {
                throw ACPDelegatedModelSelectionError.sessionUnavailable
            }
            session.currentModel = model
        case .setConfigOption(let configId, let value):
            let updated: [ACPConfigOption]
            do {
                updated = try await runner.connection.setConfigOption(
                    sessionId: remoteId, configId: configId, value: .string(value)
                )
            } catch {
                throw ACPDelegatedModelSelectionError.rejected(
                    agentId: session.agentId, setting: setting, value: value,
                    reason: error.localizedDescription
                )
            }
            guard sessions[session.id] === session, runners[session.id] === runner else {
                throw ACPDelegatedModelSelectionError.sessionUnavailable
            }
            if updated.isEmpty {
                // Older agents acknowledge without echoing; the ack stands.
                session.availableConfigOptions = session.availableConfigOptions.map { option in
                    guard option.id == configId else { return option }
                    return option.withCurrentValue(.string(value))
                }
            } else {
                guard let echoed = updated.first(where: { $0.id == configId }),
                      echoed.currentStringValue == value
                else {
                    throw ACPDelegatedModelSelectionError.rejected(
                        agentId: session.agentId, setting: setting, value: value,
                        reason: "the agent reported a different value"
                    )
                }
                // Taken as-is rather than through `mergingSuccessfulSetResponse`:
                // a delegated child has no concurrent composer edits to merge,
                // and the echo was just checked to carry the requested value.
                session.availableConfigOptions = updated
            }
            if case .configOption(let modelConfigId) = session.chipState.models?.source,
               modelConfigId == configId {
                session.currentModel = value
            }
        }
    }

    /// Append a delegated system notice to a session's transcript without
    /// running a turn. Requires a live runner so the row is persisted under
    /// the lease; callers treat `false` like a rejected delegated prompt and
    /// release their inbox claim.
    public func appendDelegatedNotice(text: String, into sessionId: ACPSession.ID) async -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard sessions[sessionId] != nil else { return false }
        await awaitBackfill(id: sessionId)
        guard let runner = runners[sessionId], isWriter(for: sessionId) else { return false }
        // Report whether the notice actually reached the store, not merely
        // that the write was attempted: the caller deletes the durable inbox
        // row on `true`, so a fence-rejected or failed write must come back
        // `false` and leave that row in place for the next delivery.
        //
        // On `false` the in-memory transcript keeps the appended notice even
        // though nothing persisted, so a retry inside the same session can
        // briefly show the line twice. It self-heals on reload — the failed
        // write means only the retried copy is in the store. Suppressing
        // even that needs `.systemNotice` to carry a delegated source to
        // dedupe against, which is tracked separately.
        return await runner.appendAndPersistSystemNoticeAwaitingResult(text)
    }

    /// Append an outcome card to a session this instance writes, without
    /// running a turn. False when the session has no live runner or another
    /// instance owns it; the card is not kept for later.
    public func appendOutcomeCard(_ card: ACPOutcomeCard, into sessionId: ACPSession.ID) async -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard !mergingForks.contains(sessionId), sessions[sessionId] != nil else { return false }
        await awaitBackfill(id: sessionId)
        guard !mergingForks.contains(sessionId), let runner = runners[sessionId], isWriter(for: sessionId)
        else { return false }
        return runner.appendAndPersistOutcomeCard(card)
    }

    /// Append a visual aid an agent showed. True only once its row is written,
    /// so `visual_show` never reports a visual that a reload would lose.
    public func showVisualAid(_ visual: ACPVisualAid, in sessionId: ACPSession.ID) async -> Bool {
        guard let runner = await confirmedWriterRunner(for: sessionId) else { return false }
        return await runner.appendAndPersistVisualAidAwaitingResult(visual)
    }

    /// Record a published artifact Version's card. True only once its row is
    /// written, so `artifact_publish` never reports a card a reload would lose.
    public func recordArtifact(_ reference: ACPArtifactReference, in sessionId: ACPSession.ID) async -> Bool {
        guard let runner = await confirmedWriterRunner(for: sessionId) else { return false }
        return await runner.recordArtifactAwaitingResult(reference)
    }

    /// The runner of a session this instance writes, once the writer lease is
    /// confirmed. The call may be relayed from an SSH host, so the cached
    /// writer observation is not enough: confirm authority, then make sure
    /// neither the session nor its runner was replaced meanwhile. A takeover
    /// landing during the confirmation yields nil.
    private func confirmedWriterRunner(for sessionId: ACPSession.ID) async -> ACPSessionRunner? {
        guard legacyRuntimeAllowed(sessionId) else { return nil }
        guard !mergingForks.contains(sessionId), sessions[sessionId] != nil else { return nil }
        await awaitBackfill(id: sessionId)
        guard !mergingForks.contains(sessionId), let session = sessions[sessionId],
              let runner = runners[sessionId], isWriter(for: sessionId)
        else { return nil }
        guard await confirmedWriterLease(for: sessionId),
              !mergingForks.contains(sessionId), sessions[sessionId] === session,
              runners[sessionId] === runner, isWriter(for: sessionId)
        else { return nil }
        return runner
    }

    /// Store the user's answer on the visual and start sending it to the agent
    /// as a normal prompt, without awaiting the turn. Returns true once the
    /// answer's row is confirmed written and the prompt is registered (sent or
    /// queued; a dismissal sends nothing), false when it could not be stored. An answer first waits for
    /// the card's own first write to be confirmed, and is refused if that
    /// write failed. The in-memory answer is set first so a second submit
    /// finds it answered; when the write fails the
    /// answer is reverted, the card shows the send error, and nothing is sent.
    /// A send that reports failure clears the answer too. A send whose callback
    /// never fires (superseded prompt) keeps the answer.
    public func answerVisualAid(id visualId: UUID, answer: ACPVisualAid.Answer, in sessionId: ACPSession.ID) async -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard !isDisposed, let answeringSession = sessions[sessionId] else { return false }
        answeringSession.nextPromptWorkCount += 1
        defer { answeringSession.nextPromptWorkCount -= 1 }
        // The wait comes before every guard and before the synchronous mutation below, so two answers
        // that wait together compete for the synchronous mutation; the loser finds the winner's answer.
        guard let firstWriteRunner = runners[sessionId],
              await firstWriteRunner.awaitVisualAidFirstWrite(id: visualId)
        else { return false }
        // The first-write wait is not cancellation-aware. A Stop that cancelled this task meanwhile must
        // not see an answer installed or persisted after it was acknowledged; nothing has been touched yet,
        // and this wait is the function's only suspension before the mutation.
        guard !Task.isCancelled else { return false }
        guard !mergingForks.contains(sessionId), let session = sessions[sessionId],
              let runner = runners[sessionId], isWriter(for: sessionId),
              var visual = session.transcript.visualAid(id: visualId), visual.answer == nil
        else { return false }
        visual.answer = answer
        guard await runner.replaceAndPersistVisualAidAwaitingResult(visual) else {
            // The row never held the answer, so there is nothing to confirm; one write keeps it that way.
            await rollBackVisualAidAnswer(id: visualId, answer: answer, in: sessionId, answerWasStored: false)
            return false
        }
        session.visualAidSendStatus(for: visualId).error = nil
        guard let prompt = ACPVisualAidQuestionForm.answerPrompt(for: visual, answer: answer) else { return true }
        // `sendPrompt` returns once the prompt is registered (sent now or queued), not when the turn
        // ends, so a Stop ordered after this answer finds the turn it started. The wait is bounded: a
        // stalled lease confirmation must not hold the card on "Sending" or the phone's ordered chain.
        //
        // The lease check cannot be cancelled, so the send is gated instead: it commits right after the
        // check, and a Stop or the timeout cancels it first when it has not. A cancelled send submits
        // nothing and `onResult(false)` rolls the answer back. On timeout the answer is reverted at once
        // and `false` is returned, so no turn can start after this call returned unless it had committed.
        let cancellation = VisualAidAnswerCancellation()
        guard !Task.isCancelled else {
            await rollBackVisualAidAnswer(id: visualId, answer: answer, in: sessionId)
            return false
        }
        let registered = await withTaskCancellationHandler {
            await Self.raceWithTimeout({ [weak self] in
                await self?.sendPrompt(
                    for: sessionId, text: prompt, attachments: [],
                    isStillWanted: { cancellation.commit() }
                ) { ok in
                    if !ok {
                        answeringSession.nextPromptWorkCount += 1
                        Task { @MainActor in
                            defer { answeringSession.nextPromptWorkCount -= 1 }
                            await self?.rollBackVisualAidAnswer(id: visualId, answer: answer, in: sessionId)
                        }
                    }
                }
            }, timeout: visualAidPromptRegistrationWait)
        } onCancel: {
            _ = cancellation.cancelIfNotCommitted()
        }
        if !registered, cancellation.cancelIfNotCommitted() {
            // The late `onResult(false)` rollback finds the answer already reverted and does nothing.
            await rollBackVisualAidAnswer(id: visualId, answer: answer, in: sessionId)
            return false
        }
        return true
    }

    /// How long `answerVisualAid` waits for its prompt to be registered before returning anyway.
    public static let visualAidPromptRegistrationTimeout: Duration = .seconds(10)

    /// Runs `work` in its own task and returns true when it finishes, or false once `timeout` passes
    /// first. The caller resumes exactly once; `work` is never cancelled, so it keeps running after a timeout.
    public static func raceWithTimeout(_ work: @escaping @MainActor () async -> Void, timeout: Duration) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            final class Race {
                var resolved = false
                var timer: Task<Void, Never>?
            }
            let race = Race()
            let finish: @MainActor (Bool) -> Void = { finished in
                guard !race.resolved else { return }
                race.resolved = true
                race.timer?.cancel()
                continuation.resume(returning: finished)
            }
            Task { @MainActor in
                await work()
                finish(true)
            }
            race.timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { finish(false) }
            }
        }
    }

    /// Clear an answer whose send failed, if it is still the one we set. The
    /// card reverts at once, then the unanswered row is written and confirmed,
    /// retried once if the first attempt is not. The two stores involved (the
    /// answer row and the prompt queue) cannot be made atomic, and a process
    /// without the lease cannot write, so when the row cannot be stored the
    /// card says that a reload may show the question as answered. With
    /// `answerWasStored` false (the answer's own write failed) the store never
    /// held the answer, so one write is all it takes and nothing is reported.
    public func rollBackVisualAidAnswer(
        id visualId: UUID, answer: ACPVisualAid.Answer, in sessionId: ACPSession.ID, answerWasStored: Bool = true
    ) async {
        guard let session = sessions[sessionId],
              let index = session.transcript.messages.firstIndex(where: {
                  if case .visualAid(let existing) = $0 { return existing.id == visualId }
                  return false
              }),
              case .visualAid(var current) = session.transcript.messages[index], current.answer == answer
        else { return }
        session.nextPromptWorkCount += 1
        defer { session.nextPromptWorkCount -= 1 }
        current.answer = nil
        session.transcript.replaceMessage(at: index, with: .visualAid(current))
        let status = session.visualAidSendStatus(for: visualId)
        status.error = ACPVisualAidSendStatus.failureMessage
        guard let runner = runners[sessionId] else {
            if answerWasStored { status.error = ACPVisualAidSendStatus.unsavedMessage }
            return
        }
        guard answerWasStored else {
            _ = await runner.persistVisualAidRowAwaitingResult(id: visualId)
            return
        }
        var stored = await runner.persistVisualAidRowAwaitingResult(id: visualId)
        if !stored { stored = await runner.persistVisualAidRowAwaitingResult(id: visualId) }
        if !stored { status.error = ACPVisualAidSendStatus.unsavedMessage }
    }

    @discardableResult
    public func enqueuePrompt(
        id: UUID,
        text: String,
        card: ACPPromptCard? = nil,
        into sessionId: ACPSession.ID
    ) async -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard !mergingForks.contains(sessionId), var session = sessions[sessionId] else { return false }
        let suggestionSession = session
        suggestionSession.nextPromptWorkCount += 1
        defer { suggestionSession.nextPromptWorkCount -= 1 }
        var source = ACPDelegatedPromptSource(
            sessionId: "mission:\(sessionId)",
            messageId: id.uuidString
        )
        source.card = card
        guard !session.queue.contains(where: {
            $0.id == id || $0.delegatedSource?.messageId == source.messageId
        }) else { return true }
        await awaitBackfill(id: sessionId)
        guard !mergingForks.contains(sessionId), let currentSession = sessions[sessionId] else { return false }
        session = currentSession
        guard !session.queue.contains(where: {
            $0.id == id || $0.delegatedSource?.messageId == source.messageId
        }) else { return true }
        guard !session.transcript.messages.contains(where: { message in
            guard case .user(_, _, _, _, let recordedSource, _) = message else { return false }
            // By delivery: the card is presentation and may differ on a retry.
            return recordedSource?.isSameDelivery(as: source) == true
        }) else { return true }

        session.enqueue(
            id: id,
            blocks: ACPSessionRunner.blocks(text: text, attachments: []),
            delegatedSource: source
        )
        let fence = leaseFence(sessionId: sessionId)
        let queueSnapshot = queueSnapshotForPersistence(for: session)
        beginManagerQueuePersistence(sessionId: sessionId)
        session.pendingQueuePersistenceCount += 1
        let task = enqueuePersistenceResult { persistence in
            let items = await queueSnapshot()
            return try await persistence.upsertQueue(sessionId: sessionId, items: items, fence: fence)
        }
        let persisted = await task.value == true
        session.pendingQueuePersistenceCount -= 1
        endManagerQueuePersistence(sessionId: sessionId)
        guard persisted else {
            if let index = session.queue.firstIndex(where: { $0.id == id }) {
                session.queue.remove(at: index)
            }
            runners[sessionId]?.flushQueueIfIdle()
            return false
        }
        runners[sessionId]?.flushQueueIfIdle()
        return true
    }

    /// Composer submit. Returns `true` if the prompt was accepted (either
    /// sent immediately or queued for delivery once the agent is ready).
    /// `onCompleted` fires once the underlying send/enqueue resolves; the
    /// composer uses it to decide whether to clear or re-persist the draft.
    ///
    /// Branches on `session.agentState`:
    /// - `.ready`: wait for queued model/mode selections, then dispatch via the runner.
    /// - `.spawning`: enqueue only — an `attach` is already in flight and
    ///   the post-attach `flushQueueIfIdle()` will drain the head.
    /// - `.idle` / `.disconnected` / `.failed`: enqueue AND kick `reattach`
    ///   so the user's prompt is what brings the agent back online.
    ///
    @discardableResult
    public func submit(
        sessionId: ACPSession.ID,
        text: String,
        attachments: [ACPMessage.Attachment],
        intent: ACPSubmitIntent,
        draft: ACPComposerDraft? = nil,
        onCompleted: @escaping @MainActor (Bool) -> Void
    ) -> Bool {
        submit(
            sessionId: sessionId,
            text: text,
            attachments: attachments,
            intent: intent,
            draft: draft,
            waitForModelModeSelections: true,
            onCompleted: onCompleted
        )
    }

    @discardableResult
    private func submit(
        sessionId: ACPSession.ID,
        text: String,
        attachments: [ACPMessage.Attachment],
        intent: ACPSubmitIntent,
        draft: ACPComposerDraft?,
        waitForModelModeSelections: Bool,
        delegatedSource: ACPDelegatedPromptSource? = nil,
        normalUserTurn: Bool = true,
        onCompleted: @escaping @MainActor (Bool) -> Void,
        onDispatchRegistered: (@Sendable () -> Void)? = nil
    ) -> Bool {
        guard legacyRuntimeAllowed(sessionId) else { return false }
        guard !isDisposed, !mergingForks.contains(sessionId), let session = sessions[sessionId] else { return false }
        // Prompts into an attached session start turns without attaching, so
        // the worktree operation gate is enforced here too.
        guard admitsNewWork() else {
            session.lastError = Self.worktreeOperationInProgressMessage
            return false
        }
        session.nextPromptActivity.send()
        if case .needsAuth = session.setupState {
            return false
        }
        let scheduledAt: Date?
        if case .schedule(let date) = intent {
            scheduledAt = date
        } else {
            scheduledAt = nil
        }
        if scheduledAt != nil, session.pendingQueuePersistenceCount > 0 {
            return false
        }
        let onScheduledPersisted: (@MainActor (Bool) -> Void)?
        if scheduledAt == nil {
            onScheduledPersisted = nil
        } else {
            onScheduledPersisted = { persisted in
                onCompleted(persisted)
                if persisted, let scheduledAt, scheduledAt > Date() {
                    self.scheduleScheduledQueueReconnect(sessionId: sessionId)
                }
            }
        }

        let onQueuedPromptEnqueued: (@MainActor (UUID) -> Void)?
        if let waiter = onDispatchRegistered, scheduledAt == nil {
            onQueuedPromptEnqueued = { [weak self] itemId in
                guard let self else {
                    waiter()
                    return
                }
                self.registerQueuedPromptDispatchWaiter(
                    sessionId: sessionId,
                    itemId: itemId,
                    waiter: waiter
                )
            }
        } else {
            onQueuedPromptEnqueued = nil
        }
        switch session.agentState {
        case .ready:
            if waitForModelModeSelections,
               modelModeSelectionTails[sessionId] != nil {
                enqueueAfterModelModeSelections(
                    for: sessionId,
                    onInvalidated: { onCompleted(false) }
                ) { [weak self] in
                    guard let self,
                          self.sessions[sessionId] === session
                    else {
                        onCompleted(false)
                        return
                    }
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let accepted = self.submit(
                            sessionId: sessionId,
                            text: text,
                            attachments: attachments,
                            intent: intent,
                            draft: draft,
                            waitForModelModeSelections: false,
                            delegatedSource: delegatedSource,
                            normalUserTurn: normalUserTurn,
                            onCompleted: onCompleted,
                            onDispatchRegistered: { continuation.resume() }
                        )
                        if !accepted {
                            onCompleted(false)
                            continuation.resume()
                        }
                    }
                }
                return true
            }
            guard let runner = runners[sessionId] else {
                // State and registry disagree — somehow we lost the runner
                // without the stream-end branch flipping agentState. Reflect
                // reality (`.disconnected`, same surface as the runner's
                // stream-end branch) so `reattach()` actually fires a fresh
                // attach instead of no-opping on `.ready`. Defer `onCompleted`
                // to the next tick so it runs after the composer's submit
                // closure returns and registers its pending id (without the
                // hop the completion fires too early and gets ignored).
                session.agentState = .disconnected
                enqueueWhileRecovering(
                    text: text,
                    attachments: attachments,
                    draft: draft,
                    scheduledAt: scheduledAt,
                    delegatedSource: delegatedSource,
                    normalUserTurn: normalUserTurn,
                    into: sessionId,
                    onQueuedPromptEnqueued: onQueuedPromptEnqueued,
                    onPersisted: onScheduledPersisted
                )
                if onQueuedPromptEnqueued == nil { onDispatchRegistered?() }
                if scheduledAt == nil {
                    Task { @MainActor in onCompleted(true) }
                }
                if scheduledAt.map({ $0 <= Date() }) ?? true {
                    Task { @MainActor in await reattach(to: sessionId) }
                }
                return true
            }
            runner.sendRegistered(
                text: text,
                attachments: attachments,
                intent: intent,
                draft: draft,
                delegatedSource: delegatedSource,
                normalUserTurn: normalUserTurn,
                onQueuedPromptEnqueued: onQueuedPromptEnqueued,
                onDispatchRegistered: { onDispatchRegistered?() },
                onPromptFinished: { succeeded in onCompleted(succeeded) }
            )
            return true

        case .spawning:
            // An attach is in flight; the post-attach `flushQueueIfIdle()`
            // will pick up the freshly enqueued head.
            enqueueWhileRecovering(
                text: text,
                attachments: attachments,
                draft: draft,
                scheduledAt: scheduledAt,
                delegatedSource: delegatedSource,
                normalUserTurn: normalUserTurn,
                into: sessionId,
                onQueuedPromptEnqueued: onQueuedPromptEnqueued,
                onPersisted: onScheduledPersisted
            )
            if onQueuedPromptEnqueued == nil { onDispatchRegistered?() }
            if scheduledAt == nil {
                Task { @MainActor in onCompleted(true) }
            }
            return true

        case .idle, .disconnected, .failed:
            // Prompt is accepted the moment it lands in the queue. Defer
            // `onCompleted` to the next tick so it runs after the composer's
            // submit closure returns and registers its pending id — firing
            // synchronously here would race the composer's bookkeeping and
            // get ignored, leaving the persisted draft uncleared.
            enqueueWhileRecovering(
                text: text,
                attachments: attachments,
                draft: draft,
                scheduledAt: scheduledAt,
                delegatedSource: delegatedSource,
                normalUserTurn: normalUserTurn,
                into: sessionId,
                onQueuedPromptEnqueued: onQueuedPromptEnqueued,
                onPersisted: onScheduledPersisted
            )
            if onQueuedPromptEnqueued == nil { onDispatchRegistered?() }
            if scheduledAt == nil {
                Task { @MainActor in onCompleted(true) }
            }
            if scheduledAt.map({ $0 <= Date() }) ?? true {
                Task { @MainActor in await reattach(to: sessionId) }
            }
            return true
        }
    }

    /// Swap `spec.command` for the verified absolute launch path when one can
    /// be resolved. Managed package adapters fail closed when their package
    /// does not own the resolved executable.
    private func resolvedLaunchSpec(for spec: ACPLaunchSpec, host: String?) async throws -> ACPLaunchSpec {
        if let host {
            if ACPManagedAdapterDescriptor.descriptor(for: spec.agentID) != nil {
                let key = remoteAdapterKey(host: host, agentID: spec.agentID)
                guard let resolved = resolvedRemoteAdapters[key] else {
                    return spec
                }
                return spec.overridingCommand(
                    resolved.adapterPath,
                    remoteNodeBinDirectory: resolved.nodeBinDirectory
                )
            }
            guard let command = ACPRemoteLaunch.launchPathProbeCommand(for: spec),
                  let probe = try? await RemoteExec.run(host: host, cwd: nil, command: command),
                  probe.exitCode == 0
            else {
                return spec
            }
            let path = probe.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty ? spec : spec.overridingCommand(path)
        } else {
            // A custom setup evaluator owns adapter readiness. This also lets
            // injected transports use virtual commands without consulting the
            // host filesystem a second time.
            guard resolvesManagedLaunchPath else { return spec }
            // An adapter on the login shell's PATH only is found once it resolved.
            await ShellEnvResolver.shared.waitUntilResolved()
            let env = ACPProcessEnvironment.baseEnvironment()
            let resolver = ACPLaunchPathResolver(
                env: env,
                additionalPathDirectories: AgentPath.wellKnownDirectories,
                npmGlobalBinDirectory: ACPLaunchPathResolver.defaultNpmGlobalBinDirectory(env: env),
                npmGlobalRootDirectory: ACPLaunchPathResolver.defaultNpmGlobalRootDirectory(env: env))
            guard let path = await resolver.resolvedLaunchPath(for: spec) else {
                if case .npxPackage(let package) = spec.setupCheck {
                    throw ACPLaunchPathError.packageExecutableUnavailable(package)
                }
                return spec
            }
            return spec.overridingCommand(path)
        }
    }

    /// The SSH host this manager's agents run on, if not this Mac: where
    /// their adapters are checked and installed.
    public var executionRemoteHost: String? { effectiveRemoteHost() }

    private func effectiveRemoteHost() -> String? {
        remoteHost ?? (usesRemoteHostRegistry ? RemoteHostRegistry.shared.host(forPath: worktreePath) : nil)
    }

    /// Marks `sessionId`'s adapter install running until `end` is called.
    public func beginAdapterInstall(sessionId: ACPSession.ID) {
        adapterInstallsInProgress.insert(sessionId)
    }

    public func endAdapterInstall(sessionId: ACPSession.ID) {
        adapterInstallsInProgress.remove(sessionId)
    }

    /// Checks the agent's setup for a session no attach has started, as an
    /// attach would, so a viewer that loads it without prompting still learns
    /// that its adapter is missing. A session an attach or an adapter install
    /// has reached since is left to it.
    public func checkSetupBeforeAttach(sessionId: ACPSession.ID) async {
        guard let session = sessionAwaitingSetupCheck(sessionId),
              let spec = ACPLaunchCatalog.spec(for: session.agentId) else { return }
        let setup = await evaluateSetup(for: launchSpecTransformer(spec, !session.readOnlyRestricted))
        guard sessionAwaitingSetupCheck(sessionId) === session, setup != .ready else { return }
        session.setupState = setup.sessionSetupState
    }

    private func sessionAwaitingSetupCheck(_ sessionId: ACPSession.ID) -> ACPSession? {
        guard !isDisposed, !adapterInstallsInProgress.contains(sessionId), let session = sessions[sessionId],
              session.agentState == .idle, case .checking = session.setupState else { return nil }
        return session
    }

    private func evaluateSetup(for spec: ACPLaunchSpec) async -> ACPSetupResult {
        guard let host = effectiveRemoteHost() else {
            return await setupEvaluator(spec)
        }

        if let descriptor = ACPManagedAdapterDescriptor.descriptor(for: spec.agentID),
           spec.setupCheck == ACPLaunchCatalog.spec(for: spec.agentID)?.setupCheck {
            let key = remoteAdapterKey(host: host, agentID: spec.agentID)
            let resolution = await remoteAdapterResolver(host, descriptor, spec.setupCheck)
            switch resolution {
            case .ready(let resolved):
                resolvedRemoteAdapters[key] = resolved
                return .ready
            case .missing(let reason):
                resolvedRemoteAdapters.removeValue(forKey: key)
                return .missing(reason: reason)
            case .error(let message):
                resolvedRemoteAdapters.removeValue(forKey: key)
                return .error(message: message)
            }
        }

        do {
            let probe = try await RemoteExec.run(
                host: host,
                cwd: worktreePath,
                command: ACPRemoteLaunch.setupProbeCommand(check: spec.setupCheck)
            )
            guard probe.exitCode == 0 else {
                return .error(message: "Required agent setup for \(spec.agentID) is missing on \(host)")
            }
            return .ready
        } catch {
            return .error(message: "Could not verify \(spec.command) on \(host): \(error.localizedDescription)")
        }
    }

    private func remoteAdapterKey(host: String, agentID: String) -> String {
        "\(host)\u{0}\(agentID)"
    }

    private func handleAuthRequiredRunner(
        _ runner: ACPSessionRunner,
        sessionId: ACPSession.ID
    ) async {
        guard runners[sessionId] === runner else { return }
        endReviewTurn(sessionId: sessionId)
        recordUnreportedUsage(of: runner)
        runner.invalidateActivePrompt()
        if let session = sessions[sessionId] {
            session.transcript.streamingState = .idle
            session.restoreQueue(session.queue)
        }
        runner.stop()
        await runner.flushPersistence()
        runners[sessionId] = nil
        elicitationCoordinators.removeValue(forKey: sessionId)?.stop()
        onQueueChanged?(sessionId, false)
        await runner.connection.shutdown()
    }

    public func disposeSession(id: ACPSession.ID) async throws {
        if let entry = v2PreviewOwners[id] {
            var failure: (any Error)?
            do { try await entry.owner.end()
            v2PreviewProcessesEnded.insert(id) }
            catch { failure = error
            persistenceError = error.localizedDescription }
            await entry.owner.flushDisplay()
            if v2PreviewOwners[id]?.epoch == entry.epoch { v2PreviewOwners.removeValue(forKey: id) }
            await releaseWriterLease(sessionId: id, leaseToken: ownedLeaseTokens[id])
            if let failure { throw failure }
            return
        }
        if !legacyRuntimeAllowed(id) {
            await releaseWriterLease(sessionId: id, leaseToken: ownedLeaseTokens[id])
            return
        }
        sessions[id]?.nextPromptActivity.send()
        if let task = disposalTasks[id] {
            try await task.value
            return
        }
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { return }
            try await self.tearDownSession(sessionId: id, closeRemote: true)
        }
        disposalTasks[id] = task
        defer { disposalTasks.removeValue(forKey: id) }
        try await task.value
    }

    public func disposeAllLiveSessions() async {
        // Side sessions are deleted rather than left for the next launch's
        // purge, which spares fresh lease-free rows.
        for parentID in Array(sideQuestions.keys) {
            await dismissSideQuestion(parentID: parentID)
        }
        let ids = Set(runners.keys)
            .union(v2PreviewOwners.keys)
            .union(v2PreviewCreations.keys)
            .union(attachingSessions.keys)
            .union(attachmentAttempts.keys)
        for id in ids {
            try? await disposeSession(id: id)
        }
    }

    /// Sessions whose writer lease this instance holds, attached or still
    /// attaching: the ones whose socket links it owns. Each lease is
    /// re-read from the store, since the cached claim lags a takeover by
    /// another instance; an attempt still waiting on a lease is not included.
    public func confirmedWriterLeaseSessionIDs() async -> [ACPSession.ID] {
        var confirmed: [ACPSession.ID] = []
        for sessionId in _ownedLeases where await confirmedWriterLease(for: sessionId) {
            confirmed.append(sessionId)
        }
        return confirmed
    }

    public func detach(sessionId: ACPSession.ID) async {
        try? await tearDownSession(sessionId: sessionId, closeRemote: false)
    }

    /// Replaces an adopted agent that runs an outdated built-in MCP server
    /// with a fresh one, as the user's Reconnect does: detaching closes the
    /// broker (and its agent), so the attach starts a new agent that receives
    /// the current MCP configuration and restores the conversation. Retained
    /// throughout, so a session no view holds is not evicted by the detach.
    private func restartAgentWithOutdatedBuiltInMCP(sessionId: ACPSession.ID) async {
        guard sessions[sessionId] != nil, runners[sessionId] != nil else { return }
        retainSession(id: sessionId)
        defer { releaseSession(id: sessionId) }
        mcpRegistrationLogger.notice("restarting agent with outdated built-in MCP session=\(sessionId, privacy: .public)")
        await detach(sessionId: sessionId)
        guard sessions[sessionId] != nil else { return }
        await attach(to: sessionId, freshlyCreated: false)
    }

    /// The `configOptions` for this session's `session/new`, decided once.
    /// Every `session/new` of a session shares one startup key, and the
    /// broker refuses that key replayed with a different payload, so each
    /// sends what the first one did, including after a restart, when the
    /// queued choices are gone: entries are stored before they are first
    /// sent, and none are sent unless they were stored. Only a session that
    /// has never started (`decide`) picks them; any other may already have
    /// sent a `session/new` without them.
    private func startupConfigOptions(
        for sessionId: ACPSession.ID,
        cwd: String,
        using connection: ACPConnection,
        sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities,
        decide: Bool = false
    ) async -> [ACPInitialConfigOption] {
        if let decided = decidedStartupConfigOptions[sessionId] { return decided }
        var entries: [ACPInitialConfigOption] = []
        if let stored = try? await persistence.loadInitialConfigOptions(sessionId: sessionId) {
            entries = stored
        } else if decide, sessionCapabilities.supportsOptions,
                  pendingModel[sessionId] != nil || pendingConfigOptionValues[sessionId]?.isEmpty == false
                      || delegatedStartupSelections[sessionId] != nil,
                  let preview = try? await connection.sessionOptions(cwd: cwd) {
            var values = pendingConfigOptionValues[sessionId] ?? [:]
            if let selection = delegatedStartupSelections[sessionId],
               let agentId = sessions[sessionId]?.agentId {
                values.merge(
                    ACPSessionOrchestrationPolicy.startupConfigValues(
                        for: selection, agentId: agentId, preview: preview),
                    uniquingKeysWith: { _, delegated in delegated })
            }
            let chosen = ACPInitialConfigOption.entries(
                model: pendingModel[sessionId],
                values: values,
                preview: preview.configOptions)
            if !chosen.isEmpty,
               let stored = try? await persistence.saveInitialConfigOptions(
                   sessionId: sessionId, chosen, fence: leaseFence(sessionId: sessionId)) {
                entries = stored
            }
        }
        decidedStartupConfigOptions[sessionId] = entries
        return entries
    }

    /// Forgets the queued choices the setup response shows as applied. One
    /// the agent skipped stays queued, for the attach to set as before.
    private func dropAppliedInitialConfigOptions(
        _ sent: [ACPInitialConfigOption],
        shownBy options: [ACPConfigOption],
        for sessionId: ACPSession.ID
    ) {
        for entry in sent where options.first(where: { $0.id == entry.configId })?.currentValue == entry.value {
            if pendingConfigOptionValues[sessionId]?.removeValue(forKey: entry.configId) == nil,
               entry.value == pendingModel[sessionId].map(ACPConfigValue.string) {
                pendingModel[sessionId] = nil
            }
        }
        if pendingConfigOptionValues[sessionId]?.isEmpty == true {
            pendingConfigOptionValues[sessionId] = nil
        }
    }

    private func performRemoteSessionCreation(
        for attempt: AttachmentAttempt,
        using connection: ACPConnection,
        sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?,
        operation: () async throws -> ACPSessionNewResult
    ) async throws -> ACPSessionNewResult {
        attempt.remoteSessionCreationsInFlight += 1
        do {
            let result = try await operation()
            if attempt.shouldCloseRemoteResultOnCompletion {
                // Keep the attempt counted until the close finishes so teardown
                // cannot shut down the transport between session/new and close.
                do {
                    try await closeRemoteSession(
                        id: result.sessionId,
                        using: connection,
                        sessionCapabilities: sessionCapabilities
                    )
                } catch {
                    attempt.remoteSessionCreationCloseError = error
                }
            } else {
                attempt.pendingRemoteSessionResults.append(.init(
                    sessionId: result.sessionId,
                    connection: connection,
                    sessionCapabilities: sessionCapabilities
                ))
            }
            finishRemoteSessionCreation(for: attempt)
            return result
        } catch {
            finishRemoteSessionCreation(for: attempt)
            throw error
        }
    }

    private func finishRemoteSessionCreation(for attempt: AttachmentAttempt) {
        attempt.remoteSessionCreationsInFlight = max(0, attempt.remoteSessionCreationsInFlight - 1)
        guard attempt.remoteSessionCreationsInFlight == 0 else { return }
        let waiters = Array(attempt.remoteSessionCreationWaiters.values)
        attempt.remoteSessionCreationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }

    private func waitForRemoteSessionCreations(
        for attempt: AttachmentAttempt,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        guard attempt.remoteSessionCreationsInFlight > 0 else { return true }
        let waiterID = UUID()
        return await withCheckedContinuation { continuation in
            attempt.remoteSessionCreationWaiters[waiterID] = continuation
            Task { @MainActor [weak attempt] in
                try? await Task.sleep(for: timeout)
                guard let continuation = attempt?.remoteSessionCreationWaiters.removeValue(forKey: waiterID) else {
                    return
                }
                continuation.resume(returning: false)
            }
        }
    }

    private func closePendingRemoteSessionResults(for attempt: AttachmentAttempt) async -> (any Error)? {
        let pendingResults = attempt.pendingRemoteSessionResults
        attempt.pendingRemoteSessionResults.removeAll()
        var closeError: (any Error)?
        for pending in pendingResults {
            do {
                try await closeRemoteSession(
                    id: pending.sessionId,
                    using: pending.connection,
                    sessionCapabilities: pending.sessionCapabilities
                )
            } catch {
                if closeError == nil { closeError = error }
            }
        }
        return closeError
    }

    private func scheduleRemoteSessionCreationCleanup(
        for attempt: AttachmentAttempt,
        using connection: ACPConnection
    ) {
        guard !attempt.remoteSessionCreationCleanupScheduled else { return }
        attempt.remoteSessionCreationCleanupScheduled = true
        Task { @MainActor [weak self, weak attempt] in
            guard let self, let attempt else {
                await connection.shutdown()
                return
            }
            // Disposal returns after its short bound, but keep the transport
            // alive briefly so a delayed session/new response can still be
            // closed. If it never resolves, shut down after the extended grace.
            _ = await self.waitForRemoteSessionCreations(for: attempt, timeout: .seconds(30))
            _ = await self.closePendingRemoteSessionResults(for: attempt)
            await connection.shutdown()
        }
    }

    private func claimRemoteSessionCreationResult(
        _ result: ACPSessionNewResult,
        for attempt: AttachmentAttempt
    ) {
        attempt.pendingRemoteSessionResults.removeAll { $0.sessionId == result.sessionId }
    }

    private func closeTrackedRemoteSessionResult(
        _ result: ACPSessionNewResult,
        sessionId: ACPSession.ID,
        attempt: AttachmentAttempt,
        using connection: ACPConnection,
        sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?
    ) async {
        guard !attempt.shouldCloseRemoteResultOnCompletion,
              attachmentAttempts[sessionId] === attempt
        else { return }
        attempt.remoteSessionCreationsInFlight += 1
        claimRemoteSessionCreationResult(result, for: attempt)
        try? await closeRemoteSession(
            id: result.sessionId,
            using: connection,
            sessionCapabilities: sessionCapabilities
        )
        finishRemoteSessionCreation(for: attempt)
    }

    private func closeRemoteSession(
        id: String,
        using connection: ACPConnection,
        sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities?
    ) async throws {
        guard sessionCapabilities?.supportsClose == true else { return }
        let outcome = await runBounded(timeout: .seconds(2)) {
            try await connection.closeSession(sessionId: id)
        }
        switch outcome {
        case .succeeded:
            return
        case .failed(let error):
            throw error
        case .timedOut:
            throw SessionDisposalError.timedOut
        }
    }

    private func runBounded(
        timeout: Duration,
        operation: @escaping () async throws -> Void
    ) async -> BoundedOperationOutcome {
        let (stream, continuation) = AsyncStream<BoundedOperationOutcome>.makeStream()
        let operationTask = Task {
            do {
                try await operation()
                continuation.yield(.succeeded)
            } catch {
                continuation.yield(.failed(error))
            }
        }
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
                continuation.yield(.timedOut)
            } catch {}
        }
        var iterator = stream.makeAsyncIterator()
        let outcome = await iterator.next() ?? .timedOut
        continuation.finish()
        operationTask.cancel()
        timeoutTask.cancel()
        return outcome
    }

    private func runBoundedValue<Value: Sendable>(
        timeout: Duration,
        operation: @escaping () async throws -> Value
    ) async -> BoundedValueOutcome<Value> {
        let (stream, continuation) = AsyncStream<BoundedValueOutcome<Value>>.makeStream()
        let operationTask = Task {
            do {
                try Task.checkCancellation()
                continuation.yield(.succeeded(try await operation()))
            } catch {
                continuation.yield(.failed(error))
            }
        }
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
                continuation.yield(.timedOut)
            } catch {}
        }
        var iterator = stream.makeAsyncIterator()
        let outcome = await iterator.next() ?? .timedOut
        continuation.finish()
        operationTask.cancel()
        timeoutTask.cancel()
        return outcome
    }

    private func tearDownSession(sessionId: ACPSession.ID, closeRemote: Bool) async throws {
        stopFollowing(sessionId: sessionId)
        endReviewTurn(sessionId: sessionId)
        abandonFirstAttach(of: sessionId)
        invalidateHookReview(sessionId: sessionId, retire: true)
        sessions[sessionId]?.nextPromptActivity.send()
        teardownCounts[sessionId, default: 0] += 1
        takeoverAttemptIDs.removeValue(forKey: sessionId)
        restartValidationIDs.removeValue(forKey: sessionId)
        defer {
            let remaining = teardownCounts[sessionId, default: 1] - 1
            if remaining == 0 {
                teardownCounts.removeValue(forKey: sessionId)
                for waiter in teardownWaiters.removeValue(forKey: sessionId) ?? [] {
                    waiter.resume()
                }
            } else {
                teardownCounts[sessionId] = remaining
            }
        }
        cancelAutoReconnect(sessionId: sessionId)
        discardDeferredModelModeUpdates(for: sessionId)
        let session = sessions[sessionId]
        let shouldCloseRemote = closeRemote && session?.agentState != .disconnected
        let sessionCapabilities = session?.sessionCapabilities
        let attempt = attachmentAttempts[sessionId]
        if closeRemote {
            attempt?.shouldCloseRemoteResultOnCompletion = true
        }
        if attempt != nil {
            disposingAttachments.insert(sessionId)
            if !closeRemote {
                cancelledInFlightAttachments.insert(sessionId)
            }
        }
        let attemptConnection = attempt?.connection
        let retiringConnection = attempt?.retiringConnection
        attempt?.retiringConnection = nil
        let isolatedStartupID: UUID?
        if let attempt,
           let startupID = attempt.brokerClientStartupID,
           attempt.isolatedBrokerStartupIDs.contains(startupID)
        {
            // Record shutdown before any await below. The isolated open can
            // finish while remote-session teardown is suspended; its late
            // completion must not fall back to detach and orphan the broker.
            attempt.shutdownRequestedBrokerStartupIDs.insert(startupID)
            isolatedStartupID = startupID
        } else {
            isolatedStartupID = nil
        }
        connectionOwnerIDs[sessionId] = nil
        retireBuiltInMCPAttachment(sessionId: sessionId)
        brokerCallbackOwnerIDs[sessionId] = nil
        let attaching = attachingConnections.removeValue(forKey: sessionId)
        if attemptConnection != nil || attaching != nil {
            attempt?.connectionShutdownRequested = true
        }
        let remoteSessionId = attaching?.remoteSessionId ?? session?.remoteSessionId
        let runner = runners.removeValue(forKey: sessionId) ?? attempt?.retiringRunner
        attempt?.retiringRunner = nil
        let remoteCloseConnection: ACPConnection? = if attempt?.connectionIsInitializedForRemoteClose == true {
            attemptConnection ?? attaching?.connection ?? runner?.connection
        } else {
            retiringConnection ?? runner?.connection ?? attaching?.connection ?? attemptConnection
        }
        let remoteCloseCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities? = if remoteCloseConnection === attemptConnection {
            attempt?.sessionCapabilities ?? attaching?.sessionCapabilities ?? session?.sessionCapabilities
        } else if remoteCloseConnection === attaching?.connection {
            attaching?.sessionCapabilities ?? session?.sessionCapabilities ?? sessionCapabilities
        } else {
            sessionCapabilities
        }
        let unhandedQueueDispatches = runner?.takeUnhandedQueueDispatchesForTeardown() ?? []
        recordUnreportedUsage(of: runner)
        // Reset transient session state SYNCHRONOUSLY before any await.
        // The steer task is unstructured and can resume during the
        // `connection.shutdown()` await below — if `agentState` is still
        // `.ready` at that point, its post-`userCancel` liveness
        // check passes and it dispatches `sendNow` against a connection
        // being torn down. Flipping the state here closes that window.
        var queueChangedAtRestore = false
        if let session {
            // .idle (user-initiated teardown), not .disconnected — the latter
            // is reserved for the runner's unexpected stream-end branch.
            session.agentState = .idle
            session.clearConnectionRecovery()
            session.transcript.streamingState = .idle
            // Normalize any in-flight queue head: the sendNow task that
            // owned it is gone with the runner, so the next attach must
            // see a `.pending` head to be able to flush it. Without this,
            // closing a tab mid-flush leaves the cached session's head
            // as `.sending`; the next `placeholderSession` returns the
            // cached object (skipping `restoreQueue`), the post-attach
            // flush sees `.sending`, and the queue stays stuck until a
            // full app restart reloads from SQLite.
            queueChangedAtRestore = session.restoreQueue(
                session.queue,
                markLegacySendingUncertain: true,
                knownUnsentDispatches: unhandedQueueDispatches,
                useLiveTranscript: true
            )
        }
        var closeError: (any Error)?
        var deferConnectionShutdownForRemoteSessionCreation = false
        if closeRemote, let attempt {
            let remoteSessionCreationFinished = await waitForRemoteSessionCreations(for: attempt)
            if remoteSessionCreationFinished {
                closeError = attempt.remoteSessionCreationCloseError
            } else {
                deferConnectionShutdownForRemoteSessionCreation = true
                closeError = SessionDisposalError.timedOut
                if let connection = attempt.connection ?? attaching?.connection ?? runner?.connection
                    ?? attemptConnection ?? retiringConnection {
                    scheduleRemoteSessionCreationCleanup(for: attempt, using: connection)
                } else {
                    deferConnectionShutdownForRemoteSessionCreation = false
                }
            }
            if let pendingCloseError = await closePendingRemoteSessionResults(for: attempt), closeError == nil {
                closeError = pendingCloseError
            }
        }
        if let runner {
            // Invalidate the in-flight prompt BEFORE shutting down the
            // connection. The unstructured `sendNow` task survives stop()
            // and the connection close will make its RPC throw — we want
            // its catch path to recognise the failure as "deliberately
            // cancelled" so it skips `setQueueHeadError` and the queue
            // head can come back as cleanly `.pending` after restoreQueue.
            runner.invalidateActivePrompt()
            runner.stop()
            await runner.flushPersistence()
            if queueChangedAtRestore || !unhandedQueueDispatches.isEmpty, let session {
                // Flush recovery changes before releasing the writer lease.
                // A cold reopen must retain the drop or continuation as well
                // as the cleared provenance for known-unsent work.
                persistQueue(for: session)
                await flushPersistence()
            }
            if shouldCloseRemote, let remoteSessionId, !remoteSessionId.isEmpty,
               let remoteCloseConnection {
                do {
                    try await closeRemoteSession(
                        id: remoteSessionId,
                        using: remoteCloseConnection,
                        sessionCapabilities: remoteCloseCapabilities
                    )
                } catch {
                    closeError = error
                }
            }
            if closeRemote {
                if !deferConnectionShutdownForRemoteSessionCreation {
                    let shutdownOutcome = await runBounded(timeout: .seconds(2)) {
                        await runner.connection.shutdown()
                    }
                    if case .timedOut = shutdownOutcome, closeError == nil {
                        closeError = SessionDisposalError.timedOut
                    }
                }
            } else {
                await runner.connection.shutdown()
            }
        } else if let attaching {
            if shouldCloseRemote, let remoteSessionId, !remoteSessionId.isEmpty,
               let remoteCloseConnection {
                do {
                    try await closeRemoteSession(
                        id: remoteSessionId,
                        using: remoteCloseConnection,
                        sessionCapabilities: remoteCloseCapabilities
                    )
                } catch {
                    closeError = error
                }
            }
            if deferConnectionShutdownForRemoteSessionCreation {
                // The cleanup task shuts this connection down after the RPC
                // resolves, preserving the only transport that can close its result.
            } else if let attempt, let isolatedStartupID {
                await shutdownBrokerClient(for: attempt, startupID: isolatedStartupID, isolated: true)
            } else if closeRemote {
                let shutdownOutcome = await runBounded(timeout: .seconds(2)) {
                    await attaching.connection.shutdown()
                }
                if case .timedOut = shutdownOutcome, closeError == nil {
                    closeError = SessionDisposalError.timedOut
                }
            } else {
                await attaching.connection.detach()
            }
        } else if let attemptConnection {
            if shouldCloseRemote, let remoteSessionId, !remoteSessionId.isEmpty {
                if let remoteCloseConnection {
                    do {
                        try await closeRemoteSession(
                            id: remoteSessionId,
                            using: remoteCloseConnection,
                            sessionCapabilities: remoteCloseCapabilities
                        )
                    } catch {
                        closeError = error
                    }
                }
            }
            if deferConnectionShutdownForRemoteSessionCreation {
                // The cleanup task shuts this connection down after the RPC
                // resolves, preserving the only transport that can close its result.
            } else if let attempt, let isolatedStartupID {
                await shutdownBrokerClient(for: attempt, startupID: isolatedStartupID, isolated: true)
            } else if closeRemote {
                let shutdownOutcome = await runBounded(timeout: .seconds(2)) {
                    await attemptConnection.shutdown()
                }
                if case .timedOut = shutdownOutcome, closeError == nil {
                    closeError = SessionDisposalError.timedOut
                }
            } else {
                await attemptConnection.detach()
            }
        } else if shouldCloseRemote, let remoteSessionId, !remoteSessionId.isEmpty,
                  let remoteCloseConnection {
            do {
                try await closeRemoteSession(
                    id: remoteSessionId,
                    using: remoteCloseConnection,
                    sessionCapabilities: remoteCloseCapabilities
                )
            } catch {
                closeError = error
            }
        }
        if runner == nil, queueChangedAtRestore, let session {
            persistQueue(for: session)
            await flushPersistence()
        }
        let primaryConnection = runner?.connection ?? attaching?.connection ?? attemptConnection
        if let retiringConnection, retiringConnection !== primaryConnection {
            let retirementOutcome = await runBounded(timeout: .seconds(2)) {
                if closeRemote {
                    await retiringConnection.shutdown()
                } else {
                    await retiringConnection.detach()
                }
            }
            if case .timedOut = retirementOutcome, closeError == nil {
                closeError = SessionDisposalError.timedOut
            }
        }
        elicitationCoordinators.removeValue(forKey: sessionId)?.stop()
        stopWriterWatch(sessionId: sessionId)
        await releaseWriterLease(sessionId: sessionId)
        endMirroring(sessionId: sessionId)
        if closeRemote {
            closeSession(id: sessionId)
        } else {
            // SwiftUI's `.onDisappear` retain release for a closing tab can
            // arrive BEFORE this async detach starts, so the release runs while
            // agentState is still `.ready` and short-circuits eviction. Re-check
            // now that state is `.idle` so a closed-while-attached session
            // doesn't keep its transcript + caches resident indefinitely.
            evictIfIdle(id: sessionId)
            onSessionRuntimeEnded?(sessionId)
        }
        if let closeError { throw closeError }
    }
}

/// Lets a broker client's callbacks reach the client itself without a cycle.
private final class WeakBrokerClientBox: @unchecked Sendable {
    weak var client: ACPBrokerClient?
}

extension ACPSessionManager {
    private var v2PreviewAdmissionRecords: [ACPV2PreviewQualifiedAdapter] {
#if DEBUG
        if let v2PreviewAdmissionRecordsForTesting { return v2PreviewAdmissionRecordsForTesting }
#endif
        return ACPV2PreviewEligibility.qualifiedAdapters
    }

    public var offersV2PreviewCreation: Bool {
#if DEBUG
        !isDisposed && experimentalACP2Enabled() && effectiveRemoteHost() == nil && !v2PreviewAdmissionRecords.isEmpty
#else
        false
#endif
    }

    private func legacyRuntimeAllowed(_ id: ACPSession.ID) -> Bool {
        (sessions[id]?.runtimeKind ?? persistedRows[id]?.runtimeKind ?? .v1) == .v1
    }

    public func v2PreviewPresentation(for id: ACPSession.ID) -> ACPV2PreviewPresentation {
        if let entry = v2PreviewOwners[id] { return entry.owner.presentation }
        return .init(runtimeKind: sessions[id]?.runtimeKind ?? persistedRows[id]?.runtimeKind ?? .unsupported("missing"),
            status: v2PreviewProcessesEnded.contains(id) ? .ended : nil, foreground: .unknown,
            writerAuthority: false, pendingDecision: false)
    }
    public func v2PreviewPermissions(for id: ACPSession.ID) -> [ACPV2PreviewPermissionItem] {
        v2PreviewOwners[id]?.owner.permissions ?? []
    }
    public func v2PreviewCanEndRemainingProcess(for id: ACPSession.ID) -> Bool {
        guard !v2PreviewProcessesEnded.contains(id), v2PreviewPresentation(for: id).viewOnly,
              let row = persistedRows[id], row.runtimeKind == .v2FreshPreview else { return false }
        return row.acpBrokerId != nil && row.acpBrokerGeneration != nil
    }

    private func prepareV2PreviewLaunch(agentId: String) async throws -> ACPV2PreviewPreparedLaunch {
#if DEBUG
        if let prepareV2PreviewLaunchForTesting { return try canonicalV2PreviewLaunch(await prepareV2PreviewLaunchForTesting(agentId)) }
#endif
        guard let base = ACPLaunchCatalog.spec(for: agentId), ACPManagedAdapterDescriptor.descriptor(for: agentId) != nil else { throw ACPV2PreviewManagerError.unavailable }
        await ShellEnvResolver.shared.waitUntilResolved()
        var spec = launchSpecTransformer(base, false)
        let environment = ACPProcessEnvironment.baseEnvironment()
        let resolver = ACPLaunchPathResolver(env: environment, additionalPathDirectories: AgentPath.wellKnownDirectories,
            npmGlobalBinDirectory: ACPLaunchPathResolver.defaultNpmGlobalBinDirectory(env: environment),
            npmGlobalRootDirectory: ACPLaunchPathResolver.defaultNpmGlobalRootDirectory(env: environment))
        guard let path = await resolver.resolvedLaunchPath(for: spec), path.hasPrefix("/") else { throw ACPV2PreviewManagerError.unavailable }
        spec = spec.overridingCommand(path)
        if agentId == "codex" { spec = spec.mergingExtraEnv(["INITIAL_AGENT_MODE": "read-only"]) }
        let launchEnvironment = ACPProcessEnvironment.sanitizedForACP(extra: spec.extraEnv)
        let helper = try LocalACPBrokerService.resolveBundledHelper(resourceURL: Bundle.main.resourceURL ?? Bundle.main.bundleURL)
        let identity = try await ACPV2PreviewEligibility.resolveIdentity(launchSpec: spec, helperURL: helper,
            environment: launchEnvironment, cwd: URL(fileURLWithPath: worktreePath))
        return try canonicalV2PreviewLaunch(.init(spec: spec, environment: launchEnvironment, helperURL: helper, identity: identity))
    }

    private func canonicalV2PreviewLaunch(_ prepared: ACPV2PreviewPreparedLaunch) throws -> ACPV2PreviewPreparedLaunch {
        guard prepared.spec.command.hasPrefix("/"),
              URL(fileURLWithPath: prepared.spec.command).resolvingSymlinksInPath().standardizedFileURL.path
                == prepared.identity.executable.path else { throw ACPV2PreviewManagerError.changedLaunch }
        return .init(spec: prepared.spec.overridingCommand(prepared.identity.executable.path),
            environment: prepared.environment, helperURL: prepared.helperURL, identity: prepared.identity)
    }

    private func qualifiedV2Preview(_ prepared: ACPV2PreviewPreparedLaunch, writerLeaseCurrent: Bool) throws -> ACPV2PreviewQualifiedAdapter {
#if DEBUG
        let debugBuild = true
#else
        let debugBuild = false
#endif
        guard prepared.spec.agentID == prepared.identity.agentID,
              prepared.spec.command == prepared.identity.executable.path,
              prepared.helperURL.resolvingSymlinksInPath().path == prepared.identity.helper.path else { throw ACPV2PreviewManagerError.changedLaunch }
        let admission = ACPV2PreviewEligibility.evaluate(identity: prepared.identity,
            records: v2PreviewAdmissionRecords, debugBuild: debugBuild,
            experimentalEnabled: experimentalACP2Enabled(), explicitPreview: true, local: effectiveRemoteHost() == nil,
            fresh: true, writerLeaseCurrent: writerLeaseCurrent)
        guard case .allowed(let record) = admission else { throw ACPV2PreviewManagerError.unavailable }
        return record
    }

    public func createV2PreviewSession(agentId: String) async throws -> ACPSession {
        guard offersV2PreviewCreation, admitsNewWork() else { throw ACPV2PreviewManagerError.unavailable }
        await previousManagerDisposal?.value
        #if DEBUG
        let startupTimeout = v2PreviewStartupTimeoutForTesting ?? .seconds(60)
        #else
        let startupTimeout: Duration = .seconds(60)
        #endif
        let deadline = ContinuousClock.now.advanced(by: startupTimeout)
        let prepared = try await prepareV2PreviewLaunch(agentId: agentId)
        // Preflight avoids creating a row for an unqualified package. Actual
        // writer authority is established and checked again before open.
        let qualification = try qualifiedV2Preview(prepared, writerLeaseCurrent: true)
        guard offersV2PreviewCreation, admitsNewWork(), deadline > .now else { throw ACPV2PreviewManagerError.unavailable }
        let id = UUID().uuidString
        let epoch = UUID()
        let token = UUID().uuidString
        v2PreviewCreations[id] = epoch
        defer { if v2PreviewCreations[id] == epoch { v2PreviewCreations.removeValue(forKey: id) } }
        let now = Int64(Date().timeIntervalSince1970)
        let row = ACPSessionRow(id: id, agentId: agentId, title: "ACP v2 preview", runtimeKind: .v2FreshPreview,
            titleSource: .manual, autoRun: false, createdAt: now, updatedAt: now, lastOpenedAt: now, archived: false)
        let fence = try await persistence.createV2PreviewSession(row: row, ownerInstance: instanceId, pid: pid, now: now, leaseToken: token)
        guard !isDisposed, v2PreviewCreations[id] == epoch else {
            try? await persistence.releaseLease(sessionId: id, instanceId: instanceId, leaseToken: token)
            throw ACPV2PreviewManagerError.invalidated
        }
        let session = ACPSession(id: id, agentId: agentId, worktreeId: worktreeId, title: row.title,
            runtimeKind: .v2FreshPreview, owner: owner, titleSource: .manual)
        let stored = try await persistence.loadSession(id: id) ?? row
        let storedLease = try await persistence.loadLease(sessionId: id)
        guard !isDisposed, v2PreviewCreations[id] == epoch else {
            try? await persistence.releaseLease(sessionId: id, instanceId: instanceId, leaseToken: token)
            throw ACPV2PreviewManagerError.invalidated
        }
        installSession(session)
        persistedRows[id] = stored
        recent.insert(stored, at: 0)
        _ownedLeases.insert(id)
        ownedLeaseTokens[id] = token
        observedLeases[id] = storedLease
        startHeartbeat(sessionId: id)
        session.agentState = .spawning
        willChange.send()
        do {
            guard let factory = isolatedBrokerServiceFactory ?? brokerServiceFactory else { throw ACPV2PreviewManagerError.unavailable }
            let service = try await factory()
            guard !isDisposed, sessions[id] === session, v2PreviewCreations[id] == epoch else { throw ACPV2PreviewManagerError.invalidated }
            let revalidated = prepared
            _ = try qualifiedV2Preview(prepared, writerLeaseCurrent: await confirmedWriterLease(for: id))
            guard !isDisposed, sessions[id] === session, v2PreviewCreations[id] == epoch else { throw ACPV2PreviewManagerError.invalidated }
            let client = ACPBrokerClient(service: service, brokerId: .init(rawValue: "alas-v2-preview-\(epoch.uuidString)"),
                sessionId: id, command: revalidated.spec.command, args: revalidated.spec.arguments, cwd: worktreePath,
                env: revalidated.environment, operationKeyPrefix: "alas:v2:preview:\(epoch)", wireContext: .rawV2)
            let preview = ACPV2PreviewOwner(session: session, client: client, persistence: persistence, fence: fence,
                qualification: qualification, installationID: epoch,
                isCurrent: { [weak self, weak session] in
                    guard let self, let session else { return false }
                    return self.sessions[id] === session && self.v2PreviewOwners[id]?.epoch == epoch
                        && self._ownedLeases.contains(id) && self.ownedLeaseTokens[id] == token
                }, onChange: { [weak self] in self?.v2PreviewChanged(id: id, epoch: epoch) },
                prepareForOpen: { [weak self, weak session] in
                    guard let self, let session, !self.isDisposed, self.sessions[id] === session,
                          self.v2PreviewOwners[id]?.epoch == epoch else { throw ACPV2PreviewManagerError.invalidated }
                    guard await self.confirmedWriterLease(for: id) else { throw ACPV2PreviewManagerError.invalidated }
                    let current = try await self.prepareV2PreviewLaunch(agentId: agentId)
                    guard !self.isDisposed, self.sessions[id] === session, self.v2PreviewOwners[id]?.epoch == epoch,
                          self._ownedLeases.contains(id), self.ownedLeaseTokens[id] == token else { throw ACPV2PreviewManagerError.invalidated }
                    guard current.identity == prepared.identity, current.environment == prepared.environment,
                          current.spec.command == prepared.spec.command, deadline > .now else { throw ACPV2PreviewManagerError.changedLaunch }
                    _ = try self.qualifiedV2Preview(current, writerLeaseCurrent: true)
                })
            v2PreviewOwners[id] = (epoch, preview)
            try await preview.start(params: .init(cwd: worktreePath, mcpServers: []), deadline: deadline)
            guard !isDisposed, sessions[id] === session, v2PreviewOwners[id]?.epoch == epoch else { throw ACPV2PreviewManagerError.invalidated }
            if let stored = try await persistence.loadSession(id: id) {
                persistedRows[id] = stored
                recent.removeAll { $0.id == id }
                recent.insert(stored, at: 0)
            }
        } catch {
            if sessions[id] === session, !isDisposed {
                session.lastError = error.localizedDescription
                session.agentState = .failed(error.localizedDescription)
            }
        }
        return session
    }

    private func v2PreviewChanged(id: ACPSession.ID, epoch: UUID) {
        guard let entry = v2PreviewOwners[id], entry.epoch == epoch, let session = sessions[id] else { return }
        switch entry.owner.status {
        case .idle, .starting: session.agentState = .spawning
        case .ready: session.setupState = .ready
        session.agentState = .ready
        case .failed(let message): session.lastError = message
        session.agentState = .failed(message)
        case .ending, .ended, .interrupted: session.agentState = .idle
        }
        session.willChange.send()
        willChange.send()
        summaryWillChange.send()
    }

    public func sendV2PreviewText(for id: ACPSession.ID, text: String) async throws -> ACPV2SubmissionRecord {
        guard !isDisposed, let entry = v2PreviewOwners[id], sessions[id]?.runtimeKind == .v2FreshPreview,
              await confirmedWriterLease(for: id), v2PreviewOwners[id]?.epoch == entry.epoch else { throw ACPV2PreviewManagerError.viewOnly }
        return try await entry.owner.send(text: text)
    }
    public func respondToV2PreviewPermission(for id: ACPSession.ID, itemID: UUID, optionID: String?) async throws -> ACPV2ResponseOwner.Receipt {
        guard !isDisposed, let entry = v2PreviewOwners[id], sessions[id]?.runtimeKind == .v2FreshPreview,
              await confirmedWriterLease(for: id), v2PreviewOwners[id]?.epoch == entry.epoch else { throw ACPV2PreviewManagerError.viewOnly }
        return try await entry.owner.decide(itemID: itemID, optionID: optionID)
    }
    public func endV2PreviewSession(for id: ACPSession.ID) async throws {
        guard let entry = v2PreviewOwners[id] else { throw ACPV2PreviewManagerError.viewOnly }
        try await entry.owner.end()
        await entry.owner.flushDisplay()
        v2PreviewProcessesEnded.insert(id)
        if v2PreviewOwners[id]?.epoch == entry.epoch { v2PreviewOwners.removeValue(forKey: id) }
        await releaseWriterLease(sessionId: id, leaseToken: ownedLeaseTokens[id])
        willChange.send()
    }

    private func hydrateV2Preview(_ session: ACPSession) async {
        let id = session.id
        do {
            let snapshot = try await persistence.loadV2PreviewDisplay(sessionId: id)
            guard sessions[id] === session else { return }
            let messages = try snapshot?.decodeMessages() ?? []
            session.transcript.replaceMessages(with: messages)
            session.hydrationState = .ready
            session.agentState = .idle
            session.lastError = snapshot?.failureMessage
            if snapshot?.status == .ended { v2PreviewProcessesEnded.insert(id) }
            if let draft = try await persistence.loadComposerDraftRecord(sessionId: id), sessions[id] === session {
                session.replaceComposerDraft(draft.draft)
            }
        } catch {
            guard sessions[id] === session else { return }
            session.hydrationState = .failed("Saved preview display is unavailable: \(error.localizedDescription)")
        }
    }

    public func endRemainingV2PreviewProcess(for id: ACPSession.ID) async throws {
        guard !isDisposed, v2PreviewOwners[id] == nil, effectiveRemoteHost() == nil,
              let row = try await persistence.loadSession(id: id), row.runtimeKind == .v2FreshPreview,
              let descriptor = try ACPBrokerRestorePolicy.resolve(row: row, supportedVersions: [.v2]),
              let generation = descriptor.generation, descriptor.wireContext == .rawV2,
              let factory = isolatedBrokerServiceFactory ?? brokerServiceFactory else { throw ACPV2PreviewManagerError.cleanupUnavailable }
        // Cleanup can reclaim a dead process's lease, never a live writer's
        // merely stale heartbeat. It does not install a session consumer.
        let requested = ownedLeaseTokens[id] ?? UUID().uuidString
        guard let lease = try await persistence.claimLease(sessionId: id, instanceId: instanceId, pid: pid,
            now: Int64(Date().timeIntervalSince1970), staleAfter: Int64.max, leaseToken: requested) else { throw ACPV2PreviewManagerError.cleanupUnavailable }
        _ownedLeases.insert(id)
        ownedLeaseTokens[id] = lease.token
        observedLeases[id] = lease
        do {
        let service = try await factory()
        var params = ACPBrokerAttachParams(brokerId: descriptor.brokerId, generation: generation,
            acknowledgedCursor: descriptor.acknowledgedCursor, replayAfterCursor: descriptor.acknowledgedCursor, maxReplayBytes: 1)
        params.wireContext = .rawV2
        guard let snapshot = try await service.attach(params).snapshot,
              snapshot.metadata.wireContext == .rawV2, snapshot.metadata.brokerId == descriptor.brokerId,
              snapshot.metadata.generation == generation,
              snapshot.metadata.alasSessionId.utf8.elementsEqual(id.utf8),
              await confirmedWriterLease(for: id),
              let current = try await persistence.loadSession(id: id), current.runtimeKind == .v2FreshPreview,
              current.acpBrokerId == row.acpBrokerId, current.acpBrokerGeneration == row.acpBrokerGeneration,
              !isDisposed else { throw ACPV2PreviewManagerError.cleanupUnavailable }
        var close = ACPBrokerCloseParams(brokerId: descriptor.brokerId, generation: generation)
        close.wireContext = .rawV2
        guard try await service.close(close).ok else { throw ACPV2PreviewManagerError.cleanupUnavailable }
        v2PreviewOwners.removeValue(forKey: id)?.owner.withdraw()
        v2PreviewProcessesEnded.insert(id)
        await releaseWriterLease(sessionId: id, leaseToken: lease.token)
        willChange.send()
        } catch {
            await releaseWriterLease(sessionId: id, leaseToken: lease.token)
            throw error
        }
    }
}
