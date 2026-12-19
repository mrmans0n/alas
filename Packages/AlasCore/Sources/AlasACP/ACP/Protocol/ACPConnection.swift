import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode

public final class ACPRequestHandoff: @unchecked Sendable {
    private let lock = NSLock()
    private var hasFired = false
    private let action: @Sendable () -> Void

    public init(_ action: @escaping @Sendable () -> Void) {
        self.action = action
    }

    public func fire() {
        lock.lock()
        guard !hasFired else {
            lock.unlock()
            return
        }
        hasFired = true
        lock.unlock()
        action()
    }
}

private final class ACPRequestHandoffBoundary: @unchecked Sendable {
    private let lock = NSLock()
    private var hasFired = false
    private let action: @Sendable () throws -> Void

    package init(_ action: @escaping @Sendable () throws -> Void) {
        self.action = action
    }

    func fire() throws {
        lock.lock()
        guard !hasFired else {
            lock.unlock()
            return
        }
        hasFired = true
        lock.unlock()
        try action()
    }
}

public struct ACPInitializeOutcome: Equatable, Sendable {
    public let promptCapabilities: ACPInitializeResult.ACPPromptCapabilities
    public let authMethods: [ACPInitializeResult.ACPAuthMethod]
    public let loadSession: Bool
    public let sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities
    public let mcpCapabilities: ACPMCPServerCapabilities
    public let providerCapabilities: EmptyObject?
    public let goalCapability: ACPGoalCapability?
    /// Whether the agent advertised the `_auth/status_update` extension marker.
    public let advertisesAuthStatus: Bool
    public let supportsSteering: Bool
    public let supportsAsyncTasks: Bool
    public let supportsContextBreakdown: Bool
    /// The adapter ends a foreground turn at its result while background
    /// children keep running (see `ACPSubagentTurnPolicy`).
    public let settlesAtResult: Bool
    /// The adapter advertised `_meta.systemPrompt.append` (codex-acp).
    public let supportsSystemPromptAppend: Bool
    /// The advertised append limit in UTF-8 bytes, if any.
    public let systemPromptAppendMaxBytes: Int?
    /// The client-neutral session index, when the agent advertised it.
    public let sessionIndex: ACPSessionIndexSupport?
    /// Where the adapter can cut a fork, when it advertised `_meta.forkPoint`.
    public let forkPoint: ACPForkPointCapability?
    /// Exact git patches on edits, when it advertised `_meta.diffPatch`.
    public let diffPatch: ACPDiffPatchCapability?
    /// The approved plan's file and digest, when it advertised `_meta.planFile`.
    public let planFile: ACPPlanFileCapability?
    /// Structured failure incidents, when it advertised `_meta.sessionFailure`.
    public let sessionFailure: ACPSessionFailureCapability?
    /// Per-turn changed-file reports, when it advertised `_meta.agentFileChangeReport`.
    public let agentFileChangeReport: ACPAgentFileChangeReportCapability?
    /// The adapter ends a `session/load` replay with `_meta.loadReplayEnd`.
    public let supportsLoadReplayEnd: Bool
    /// A prompt can ask the adapter for its turn's predicted follow-up prompt.
    public let supportsPredictedPrompt: Bool
    /// The adapter serves `_session/rewind` (`_meta.sessionRewind`).
    public let supportsSessionRewind: Bool
    /// The adapter's self-reported name/version, when it sent `agentInfo`.
    public let agentInfo: ACPImplementationInfo?

    public init(
        promptCapabilities: ACPInitializeResult.ACPPromptCapabilities,
        authMethods: [ACPInitializeResult.ACPAuthMethod],
        loadSession: Bool,
        sessionCapabilities: ACPInitializeResult.ACPAgentSessionCapabilities,
        mcpCapabilities: ACPMCPServerCapabilities,
        providerCapabilities: EmptyObject?,
        goalCapability: ACPGoalCapability? = nil,
        advertisesAuthStatus: Bool = false,
        agentInfo: ACPImplementationInfo? = nil,
        supportsSteering: Bool = false,
        supportsAsyncTasks: Bool = false,
        supportsContextBreakdown: Bool = false,
        settlesAtResult: Bool = false,
        supportsSystemPromptAppend: Bool = false,
        systemPromptAppendMaxBytes: Int? = nil,
        sessionIndex: ACPSessionIndexSupport? = nil,
        forkPoint: ACPForkPointCapability? = nil,
        diffPatch: ACPDiffPatchCapability? = nil,
        planFile: ACPPlanFileCapability? = nil,
        sessionFailure: ACPSessionFailureCapability? = nil,
        agentFileChangeReport: ACPAgentFileChangeReportCapability? = nil,
        supportsLoadReplayEnd: Bool = false,
        supportsPredictedPrompt: Bool = false,
        supportsSessionRewind: Bool = false
    ) {
        self.promptCapabilities = promptCapabilities
        self.authMethods = authMethods
        self.loadSession = loadSession
        self.sessionCapabilities = sessionCapabilities
        self.mcpCapabilities = mcpCapabilities
        self.providerCapabilities = providerCapabilities
        self.goalCapability = goalCapability
        self.advertisesAuthStatus = advertisesAuthStatus
        self.agentInfo = agentInfo
        self.supportsSteering = supportsSteering
        self.supportsAsyncTasks = supportsAsyncTasks
        self.supportsContextBreakdown = supportsContextBreakdown
        self.settlesAtResult = settlesAtResult
        self.supportsSystemPromptAppend = supportsSystemPromptAppend
        self.systemPromptAppendMaxBytes = systemPromptAppendMaxBytes
        self.sessionIndex = sessionIndex
        self.forkPoint = forkPoint
        self.diffPatch = diffPatch
        self.planFile = planFile
        self.sessionFailure = sessionFailure
        self.agentFileChangeReport = agentFileChangeReport
        self.supportsLoadReplayEnd = supportsLoadReplayEnd
        self.supportsPredictedPrompt = supportsPredictedPrompt
        self.supportsSessionRewind = supportsSessionRewind
    }
}

/// Result of `session/prompt`: the durable-consumption acknowledgement (see
/// `ACPResponse`) plus the decoded `_meta.quota`, when the agent sent it.
public struct ACPPromptOutcome: Sendable {
    public let acknowledgement: ACPDurableConsumptionAcknowledgement?
    public let quota: ACPPromptQuota?
    public let stopReason: ACPStopReason
    /// `_meta.sessionFailure` of the response; `.absent` unless negotiated.
    public let failure: ACPSessionFailureSignal

    public init(
        acknowledgement: ACPDurableConsumptionAcknowledgement?,
        quota: ACPPromptQuota?,
        stopReason: ACPStopReason = .init(),
        failure: ACPSessionFailureSignal = .absent
    ) {
        self.acknowledgement = acknowledgement
        self.quota = quota
        self.stopReason = stopReason
        self.failure = failure
    }
}

public enum ACPSteeringOutcome: String, Decodable, Sendable {
    case injected, startedNewTurn, promptRequired, failed
}

public struct ACPSteeringResult: Sendable {
    public let outcome: Result<ACPSteeringOutcome, Error>
    public let acknowledgement: ACPDurableConsumptionAcknowledgement?

    public init(outcome: Result<ACPSteeringOutcome, Error>, acknowledgement: ACPDurableConsumptionAcknowledgement?) {
        self.outcome = outcome
        self.acknowledgement = acknowledgement
    }
}

public struct ACPSteeringParams: Encodable, Sendable {
    public let sessionId: String
    public let prompt: [ACPContentBlock]
    // Claude honors this opt-in. Older adapters may still return startedNewTurn.
    public var meta = ["steering": ["idleBehavior": "promptRequired"]]

    public enum CodingKeys: String, CodingKey, Sendable {
        case sessionId, prompt
        case meta = "_meta"
    }
}

/// Higher-level wrapper that owns one `ACPClient` and exposes typed
/// methods for the messages we send.
public final class ACPConnection: @unchecked Sendable {
    public let client: ACPClient
    public let protocolSelection: ACPProtocolSelection
    private let protocolStateLock = NSLock()
    private var selectedProtocolVersion: ACPProtocolVersion?
    public var negotiatedProtocolVersion: ACPProtocolVersion? {
        protocolStateLock.withLock { selectedProtocolVersion }
    }
    private static let protocolLogger = Logger(subsystem: "io.nlopez.alas", category: "acp-protocol")
    private let durableResponseLock = NSLock()
    private let restoreLock = NSLock()
    private var restoreResponseUpdateCount: Int?
    private var pendingDurableSessionResponses: [ACPDurableConsumptionAcknowledgement] = []

    /// `_meta` attached to every session/new, session/load, session/resume,
    /// and session/fork this connection sends. Set once, right after the
    /// connection is created and before any session request, from the
    /// policy the Alas session was created with — so a reconnect or restore
    /// re-sends exactly what the fresh session got.
    public var sessionMeta: ACPSessionMeta?
    /// Set after `initialize` from `ACPMCPStartupWaitPolicy`. Sent on
    /// session/new, session/resume, and session/fork when Alas requests MCP
    /// servers; never on session/load, which ignores it.
    public var mcpStartupAwaitTimeoutMs: Int?
    /// The session index the agent advertised on `initialize`, if any.
    public private(set) var negotiatedSessionIndex: ACPSessionIndexSupport?
    /// The agent serves `_session/read`; see `readSession`.
    public private(set) var negotiatedSessionRead = false
    /// Where this connection's auth status comes from, after `initialize`.
    public private(set) var negotiatedAuthStatus: ACPAuthStatusSource = .none
    /// Whether the agent advertised `_meta.sessionFailure` on `initialize`.
    public private(set) var negotiatedSessionFailure = false
    /// Whether the agent serves `quota/status`, after `initialize`.
    public private(set) var negotiatedQuotaStatus = false
    /// Set after `initialize` from `ACPSessionInstructionsPolicy`. Sent as
    /// `_meta.systemPrompt.append` on session/new, load, resume, and fork.
    public var sessionInstructions: String?
    /// Set after `initialize` from `ACPClaudeSessionHooksPolicy`. Sent as
    /// `_meta.claudeCode.options.settings.hooks` on session/new, load,
    /// resume, and fork.
    public var sessionHooks: LSPJSONValue?
    private struct CodexHooksState {
        var enabled = false
        var negotiated = false
        var token: String?
        var brokerMismatch = false
        var review: (@MainActor @Sendable () async throws -> Void)?
        var invalidate: (@Sendable () async -> Void)?
    }
    private let codexHooksLock = NSLock()
    private var codexHooksState = CodexHooksState()

    /// Hook state changes during active operations, unlike startup-only session metadata.
    /// Snapshot under the lock and release it before callbacks or transport awaits.
    public var codexHooksReviewEnabled: Bool {
        get { codexHooksLock.withLock { codexHooksState.enabled } }
        set { codexHooksLock.withLock { codexHooksState.enabled = newValue } }
    }
    public private(set) var negotiatedCodexHooks: Bool {
        get { codexHooksLock.withLock { codexHooksState.negotiated } }
        set { codexHooksLock.withLock { codexHooksState.negotiated = newValue } }
    }
    public var codexHooksReviewToken: String? {
        get { codexHooksLock.withLock { codexHooksState.token } }
        set { codexHooksLock.withLock { codexHooksState.token = newValue } }
    }
    /// The attachment installs its token under its current owner/generation fence.
    public var reviewCodexHooks: (@MainActor @Sendable () async throws -> Void)? {
        get { codexHooksLock.withLock { codexHooksState.review } }
        set { codexHooksLock.withLock { codexHooksState.review = newValue } }
    }
    public var onCodexHooksInvalidated: (@Sendable () async -> Void)? {
        get { codexHooksLock.withLock { codexHooksState.invalidate } }
        set { codexHooksLock.withLock { codexHooksState.invalidate = newValue } }
    }
    private var codexHooksBrokerMismatch: Bool {
        get { codexHooksLock.withLock { codexHooksState.brokerMismatch } }
        set { codexHooksLock.withLock { codexHooksState.brokerMismatch = newValue } }
    }
    private var reviewedCodexHooksToken: String? {
        codexHooksLock.withLock { codexHooksState.negotiated ? codexHooksState.token : nil }
    }

    @MainActor public func invalidateCodexHooksReview() async {
        codexHooksReviewToken = nil
        await onCodexHooksInvalidated?()
    }

    private func withCodexHooksInvalidation<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        guard negotiatedCodexHooks || onCodexHooksInvalidated != nil else {
            codexHooksReviewToken = nil
            defer { codexHooksReviewToken = nil }
            return try await operation()
        }
        return try await withActiveCodexHooksInvalidation(operation)
    }

    @MainActor private func withActiveCodexHooksInvalidation<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await invalidateCodexHooksReview()
        do {
            let result = try await operation()
            await invalidateCodexHooksReview()
            return result
        } catch {
            await invalidateCodexHooksReview()
            throw error
        }
    }

    private func withCodexHooksReview<T: Sendable>(required: Bool = true, _ operation: @Sendable () async throws -> T) async throws -> T {
        // Ordinary adapters keep their original executor and transport path.
        guard required, negotiatedCodexHooks, let reviewCodexHooks else { return try await operation() }
        return try await withActiveCodexHooksReview(review: reviewCodexHooks, operation)
    }

    @MainActor private func withActiveCodexHooksReview<T: Sendable>(
        review: @MainActor @Sendable () async throws -> Void,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        while true {
            try Task.checkCancellation()
            if codexHooksBrokerMismatch { throw ACPCodexHooksBrokerMismatchError() }
            if codexHooksReviewToken == nil {
                try await review()
                try Task.checkCancellation()
                guard codexHooksReviewToken != nil else { continue }
            }
            let attemptedToken = codexHooksReviewToken
            try Task.checkCancellation()
            do { return try await operation() }
            catch {
                if case RemoteHelperClientError.jsonrpc(let rpc) = error,
                   rpc.code == -32076, rpc.message == "broker state error: OperationKeyPayloadMismatch" {
                    codexHooksBrokerMismatch = true
                    throw ACPCodexHooksBrokerMismatchError()
                }
                guard ACPCodexHookReviewError.classify(error) != nil else { throw error }
                // A concurrent operation may already have reviewed the replacement.
                if codexHooksReviewToken == attemptedToken { codexHooksReviewToken = nil }
            }
        }
    }

    public init(
        client: ACPClient,
        sessionMeta: ACPSessionMeta? = nil,
        protocolSelection: ACPProtocolSelection = .init()
    ) {
        self.client = client
        self.sessionMeta = sessionMeta
        self.protocolSelection = protocolSelection
    }

    /// `sessionMeta` plus the per-connection fields. `mcpServers` is nil for
    /// session/load, which never gets the MCP startup wait.
    private func requestMeta(mcpServers: [ACPMCPServer]?) -> ACPSessionMeta? {
        var meta = sessionMeta ?? ACPSessionMeta()
        if let mcpStartupAwaitTimeoutMs, let mcpServers, !mcpServers.isEmpty {
            meta.mcpStartupAwaitTimeoutMs = mcpStartupAwaitTimeoutMs
        }
        if let token = reviewedCodexHooksToken {
            meta.codexHooks = .init(reviewToken: token)
        }
        if let sessionInstructions {
            meta.systemPrompt = .init(append: sessionInstructions)
        }
        if let sessionHooks {
            // Joins the native-subagent `disallowedTools` instead of replacing them.
            var options = meta.claudeCode?.options ?? .init()
            options.settings = .init(hooks: sessionHooks)
            meta.claudeCode = .init(options: options)
        }
        return meta == ACPSessionMeta() ? sessionMeta : meta
    }

    /// Returns the initialize outcome advertised by the agent, defaulting
    /// missing prompt capability fields to false and missing auth methods to empty.
    @discardableResult
    public func initialize(brokerOperationKey: String? = nil) async throws -> ACPInitializeOutcome {
        codexHooksReviewToken = nil
        negotiatedCodexHooks = false
        negotiatedSessionFailure = false
        guard client.sessionUpdateProtocolVersion == protocolSelection.requestedVersion else {
            throw ACPProtocolNegotiationError.sessionSupportUnavailable(version: client.sessionUpdateProtocolVersion.rawValue)
        }
        let meta = ACPClientCapabilitiesMeta(
            terminalAuth: true,
            parameterizedModelPicker: true,
            openCodeChildSessionUpdates: true,
            asyncTasks: true,
            contextUsage: true,
            terminalOutputDelta: true,
            codexHooks: codexHooksReviewEnabled ? .init() : nil,
            forkPoint: .init(),
            diffPatch: .init(),
            planFile: .init(),
            sessionFailure: .init(),
            agentFileChangeReport: .init()
        )
        let req = ACPRequest(method: "initialize",
                             params: ACPInitializeParams(
                                protocolVersion: protocolSelection.requestedVersion.rawValue,
                                clientCapabilities: .init(
                                    fs: .init(readTextFile: true, writeTextFile: true),
                                    terminal: client.advertisesTerminalCapability,
                                    meta: meta)),
                             brokerOperationKey: brokerOperationKey)
        let resp = try await client.send(req)
        defer { resp.acknowledgeDurableConsumption() }
        let decoded = try ACPInitializationResult.decode(
            from: resp.body,
            requestedVersion: protocolSelection.requestedVersion,
            supportedVersions: protocolSelection.supportedVersions)
        guard case .v1(let result) = decoded else {
            throw ACPProtocolNegotiationError.sessionSupportUnavailable(version: 2)
        }
        guard client.sessionUpdateProtocolVersion == .v1 else {
            throw ACPProtocolNegotiationError.sessionSupportUnavailable(version: 1)
        }
        protocolStateLock.withLock { selectedProtocolVersion = .v1 }
        Self.protocolLogger.info(
            "initialized ACP \(result.protocolVersion) agent=\(result.agentInfo?.name ?? "unknown", privacy: .public) version=\(result.agentInfo?.version ?? "unknown", privacy: .public) experimentalV2=\(self.protocolSelection.experimentalV2Enabled)")
        let capabilities = result.agentCapabilities
        negotiatedCodexHooks = codexHooksReviewEnabled
            && ACPCodexHooksCapability.supports(agentInfo: result.agentInfo)
            && result.meta?.codexHooks?.isSupported == true
        negotiatedSessionIndex = result.meta?.sessionIndex?.support
        negotiatedSessionRead = result.meta?.sessionRead?.supported == true
        negotiatedAuthStatus = .negotiated(
            advertisesExtension: capabilities?.advertisesAuthStatus ?? false,
            supportsStandardQuery: capabilities?.supportsAuthStatusQuery ?? false
        )
        negotiatedQuotaStatus = capabilities?.supportsQuotaStatus ?? false
        // The extension is ACP v1 only.
        let sessionFailure = negotiatedProtocolVersion == .v1 ? result.meta?.sessionFailure?.capability : nil
        negotiatedSessionFailure = sessionFailure != nil
        let agentFileChangeReport = negotiatedProtocolVersion == .v1 ? result.meta?.agentFileChangeReport?.capability : nil
        return ACPInitializeOutcome(
            promptCapabilities: capabilities?.promptCapabilities ?? .init(),
            authMethods: result.authMethods,
            loadSession: capabilities?.loadSession ?? false,
            sessionCapabilities: capabilities?.sessionCapabilities ?? .init(),
            mcpCapabilities: capabilities?.mcpCapabilities ?? .init(),
            providerCapabilities: capabilities?.providerCapabilities,
            goalCapability: result.meta?.goal ?? capabilities?.meta.goal,
            advertisesAuthStatus: capabilities?.advertisesAuthStatus ?? false,
            agentInfo: result.agentInfo,
            supportsSteering: result.supportsSteering,
            supportsAsyncTasks: result.meta?.asyncTasks?.supportsStop == true,
            supportsContextBreakdown: result.supportsContextBreakdown,
            settlesAtResult: ACPSubagentTurnPolicy.endsTurnsAtResult(agentInfo: result.agentInfo),
            supportsSystemPromptAppend: result.supportsSystemPromptAppend,
            systemPromptAppendMaxBytes: result.systemPromptAppendMaxBytes,
            sessionIndex: result.meta?.sessionIndex?.support,
            forkPoint: result.meta?.forkPoint?.capability,
            diffPatch: result.meta?.diffPatch?.capability,
            planFile: result.meta?.planFile?.capability,
            sessionFailure: sessionFailure,
            agentFileChangeReport: agentFileChangeReport,
            // ACP v1 only, like the other neutral contracts.
            supportsLoadReplayEnd: negotiatedProtocolVersion == .v1
                && (result.meta?.loadReplayEnd?.version ?? 0) >= 1,
            supportsPredictedPrompt: negotiatedProtocolVersion == .v1
                && (result.meta?.promptSuggestions?.version ?? 0) >= 1,
            supportsSessionRewind: negotiatedProtocolVersion == .v1
                && (result.meta?.sessionRewind?.version ?? 0) >= 1
        )
    }

    public func newSession(
        cwd: String,
        mcpServers: [ACPMCPServer],
        configOptions: [ACPInitialConfigOption] = [],
        brokerOperationKey: String? = nil
    ) async throws -> ACPSessionNewResult {
        return try await withCodexHooksReview() {
            let req = ACPRequest(method: "session/new",
                                 params: ACPSessionNewParams(cwd: cwd, mcpServers: mcpServers, meta: requestMeta(mcpServers: mcpServers), configOptions: configOptions),
                                 brokerOperationKey: brokerOperationKey)
            let resp = try await client.send(req)
            let result = try JSONDecoder().decode(ACPSessionNewResult.self, from: resp.body)
            guard !result.sessionId.isEmpty else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: [],
                    debugDescription: "session/new response is missing sessionId"
                ))
            }
            deferDurableSessionResponse(resp)
            return result
        }
    }

    public func authenticate(methodId: String) async throws {
        return try await withCodexHooksInvalidation {
            let resp = try await client.send(ACPRequest(
                method: "authenticate",
                params: ACPAuthenticateParams(methodId: methodId)
            ))
            resp.acknowledgeDurableConsumption()
                }
    }

    /// Where the replay of the last successful `session/load` or
    /// `session/resume` ends among the client's updates. An agent can send
    /// live updates right after the response (Claude announces a still-running
    /// child's current state), and the count read after the call returns
    /// would include them. Falls back to that count when the transport
    /// cannot place the response.
    public var restoreReplayCutoff: Int {
        restoreLock.withLock { restoreResponseUpdateCount } ?? client.yieldedUpdateCount
    }

    /// `loadReplayEndID` names this load for the adapter's end-of-replay event
    /// (see `ACPLoadReplayEnd`).
    public func loadSession(
        cwd: String,
        sessionId: String,
        mcpServers: [ACPMCPServer],
        configOptions: [ACPInitialConfigOption] = [],
        brokerOperationKey: String? = nil,
        loadReplayEndID: String? = nil
    ) async throws -> ACPSessionNewResult {
        return try await withCodexHooksReview() {
            var meta = requestMeta(mcpServers: nil)
            if let loadReplayEndID {
                meta = meta ?? ACPSessionMeta()
                meta?.loadReplayEnd = .init(id: loadReplayEndID)
            }
            let req = ACPRequest(method: "session/load",
                                 params: ACPSessionLoadParams(cwd: cwd, sessionId: sessionId, mcpServers: mcpServers, meta: meta, configOptions: configOptions),
                                 brokerOperationKey: brokerOperationKey)
            restoreLock.withLock { restoreResponseUpdateCount = nil }
            let resp = try await client.send(req)
            restoreLock.withLock { restoreResponseUpdateCount = resp.updatesYieldedBefore }
            let result = try JSONDecoder().decode(ACPSessionNewResult.self, from: resp.body)
            deferDurableSessionResponse(resp)
            return result.sessionId.isEmpty ? result.withSessionId(sessionId) : result
        }
    }

    public func resumeSession(
        cwd: String,
        sessionId: String,
        mcpServers: [ACPMCPServer],
        configOptions: [ACPInitialConfigOption] = [],
        brokerOperationKey: String? = nil
    ) async throws -> ACPSessionNewResult {
        return try await withCodexHooksReview() {
            let req = ACPRequest(
                method: "session/resume",
                params: ACPSessionResumeParams(cwd: cwd, sessionId: sessionId, mcpServers: mcpServers, meta: requestMeta(mcpServers: mcpServers), configOptions: configOptions),
                brokerOperationKey: brokerOperationKey
            )
            restoreLock.withLock { restoreResponseUpdateCount = nil }
            let resp = try await client.send(req)
            restoreLock.withLock { restoreResponseUpdateCount = resp.updatesYieldedBefore }
            let result = try JSONDecoder().decode(ACPSessionNewResult.self, from: resp.body)
            deferDurableSessionResponse(resp)
            return result.sessionId.isEmpty ? result.withSessionId(sessionId) : result
        }
    }

    /// `index` asks for the session index page; send it only to an agent
    /// that advertised `_meta.sessionIndex`.
    public func listSessions(
        cwd: String?,
        cursor: String? = nil,
        index: ACPSessionIndexListOptions? = nil
    ) async throws -> ACPSessionListResult {
        let req = ACPRequest(
            method: "session/list",
            params: ACPSessionListParams(cwd: cwd, cursor: cursor, index: index)
        )
        let resp = try await client.send(req)
        defer { resp.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPSessionListResult.self, from: resp.body)
    }

    /// The rows the agent can read of `sessionIds`, in request order and
    /// whatever their cwd or list page. An id left out may still exist.
    public func batchGetSessions(sessionIds: [String]) async throws -> [ACPAgentSessionInfo] {
        let resp = try await client.send(ACPRequest(
            method: "_session/batch_get",
            params: ACPSessionBatchGetParams(sessionIds: sessionIds)
        ))
        defer { resp.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPSessionListResult.self, from: resp.body).sessions
    }

    public func renameSession(sessionId: String, title: String) async throws {
        try await sendIgnoringResult(method: "_session/rename", params: ACPSessionRenameParams(sessionId: sessionId, title: title))
    }

    /// The standard `auth/status` query: the agent's last observation, or nil
    /// while it does not know yet.
    /// The account quota now. Codex pushes `quota/status_update` only after
    /// a client has asked once.
    public func queryQuotaStatus() async throws -> ACPQuotaStatus {
        let resp = try await client.send(ACPRequest(method: ACPQuotaStatus.statusMethod, params: EmptyObject()))
        defer { resp.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPQuotaStatus.self, from: resp.body)
    }

    public func queryAuthStatus() async throws -> ACPAuthStatus? {
        let resp = try await client.send(ACPRequest(method: "auth/status", params: EmptyObject()))
        defer { resp.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPAuthState.self, from: resp.body).status
    }

    /// Standard `session/set_title`, for an agent without the session index.
    public func setSessionTitle(sessionId: String, title: String) async throws {
        try await sendIgnoringResult(method: "session/set_title", params: ACPSessionRenameParams(sessionId: sessionId, title: title))
    }

    public func archiveSession(sessionId: String) async throws {
        try await sendIgnoringResult(method: "_session/archive", params: ACPSessionArchiveParams(sessionId: sessionId))
    }

    public func unarchiveSession(sessionId: String) async throws {
        try await sendIgnoringResult(method: "_session/unarchive", params: ACPSessionArchiveParams(sessionId: sessionId))
    }

    /// Returns the subscription id; changes arrive on
    /// `client.sessionListChanges`.
    public func subscribeSessionList(cwd: String) async throws -> String {
        let resp = try await client.send(ACPRequest(
            method: "_session/list/subscribe",
            params: ACPSessionListSubscribeParams(cwd: cwd)
        ))
        defer { resp.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPSessionListSubscribeResult.self, from: resp.body).subscriptionId
    }

    public func unsubscribeSessionList(subscriptionId: String) async throws {
        try await sendIgnoringResult(
            method: "_session/list/unsubscribe",
            params: ACPSessionListUnsubscribeParams(subscriptionId: subscriptionId)
        )
    }

    private func sendIgnoringResult(method: String, params: some Encodable & Sendable) async throws {
        let resp = try await client.send(ACPRequest(method: method, params: params))
        resp.acknowledgeDurableConsumption()
    }

    public func forkSession(
        cwd: String,
        sessionId: String,
        mcpServers: [ACPMCPServer],
        forkPoint: ACPForkPointTarget? = nil,
        cursorId: String? = nil,
        configOptions: [ACPInitialConfigOption] = [],
        brokerOperationKey: String? = nil
    ) async throws -> ACPSessionNewResult {
        return try await withCodexHooksReview() {
            var meta = requestMeta(mcpServers: mcpServers) ?? ACPSessionMeta()
            // The adapters reject a cursor together with a fork point.
            meta.forkPoint = cursorId == nil ? forkPoint : nil
            let req = ACPRequest(
                method: "session/fork",
                params: ACPSessionForkParams(
                    cwd: cwd, sessionId: sessionId, mcpServers: mcpServers,
                    meta: meta == ACPSessionMeta() ? nil : meta, cursorId: cursorId, configOptions: configOptions),
                brokerOperationKey: brokerOperationKey
            )
            let resp = try await client.send(req)
            deferDurableSessionResponse(resp)
            let result = try JSONDecoder().decode(ACPSessionNewResult.self, from: resp.body)
            guard !result.sessionId.isEmpty else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: [],
                    debugDescription: "session/fork response is missing sessionId"
                ))
            }
            return result
        }
    }

    /// Cuts the session back to `cursorId`, a cursor it announced with the
    /// `rewind` capability. A refusal leaves the conversation as it was.
    ///
    /// Asks with the standard `session/rewind`, which also stops the session's
    /// running and background work. Adapter forks before Claude 0.118.1 and
    /// codex-acp 2.16 know only `_session/rewind`, which refuses under work.
    public func rewindSession(sessionId: String, cursorId: String) async throws -> ACPSessionRewindOutcome {
        let params = ACPSessionRewindParams(sessionId: sessionId, cursorId: cursorId)
        if !standardRewindUnavailable {
            do {
                let response = try await client.send(ACPRequest(method: "session/rewind", params: params))
                response.acknowledgeDurableConsumption()
                return .rewound
            } catch ACPClientError.jsonrpc(let rpc) where rpc.code == -32601 {
                standardRewindUnavailable = true
            } catch ACPClientError.jsonrpc(let rpc) where rpc.code == -32602 {
                // The agent cannot resume at this cursor (before a compaction,
                // or a history its provider cannot cut), but can fork from it.
                return .refused(.beforeCompaction)
            }
        }
        let response = try await client.send(ACPRequest(method: "_session/rewind", params: params))
        defer { response.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPSessionRewindOutcome.self, from: response.body)
    }

    /// Replays a stored session's history as `session/update` notifications
    /// without opening it: from the start, or after `cursorId`, the cursor
    /// the previous read returned. Returns the cursor to read after next,
    /// or nil when the agent gave none (an empty history, or an adapter
    /// that replayed everything). Throws `ACPSessionReadError.invalidCursor`
    /// when the history before `cursorId` changed.
    public func readSession(sessionId: String, cwd: String, after cursorId: String?) async throws -> String? {
        struct Params: Encodable {
            struct ReplayFrom: Encodable {
                let type: String
                let cursorId: String?
            }
            let sessionId: String
            let cwd: String
            let replayFrom: ReplayFrom
        }
        struct Result: Decodable { let cursorId: String? }
        let params = Params(sessionId: sessionId, cwd: cwd, replayFrom: .init(
            type: cursorId == nil ? "start" : "cursor", cursorId: cursorId))
        do {
            let response = try await client.send(ACPRequest(method: "_session/read", params: params))
            defer { response.acknowledgeDurableConsumption() }
            return try JSONDecoder().decode(Result.self, from: response.body).cursorId
        } catch ACPClientError.jsonrpc(let rpc)
            where rpc.code == -32602 && AnyCodable.object(rpc.data)?["reason"] as? String == "invalid_cursor" {
            throw ACPSessionReadError.invalidCursor
        }
    }

    /// The agent answered `session/rewind` as an unknown method.
    private var standardRewindUnavailable = false

    public func closeSession(sessionId: String) async throws {
        let response = try await client.send(ACPRequest(
            method: "session/close",
            params: ACPSessionCloseParams(sessionId: sessionId)
        ))
        response.acknowledgeDurableConsumption()
    }

    /// For an agent with the session index (our adapter forks), an unknown
    /// session (`-32002`) counts as deleted: they answer that for a session
    /// that is already gone. ACP gives `-32002` no such meaning, so for any
    /// other agent it stays an error.
    public func deleteSession(sessionId: String) async throws {
        let response: ACPResponse
        do {
            response = try await client.send(ACPRequest(
                method: "session/delete",
                params: ACPSessionDeleteParams(sessionId: sessionId)
            ))
        } catch ACPClientError.jsonrpc(let error) where error.code == -32002 && negotiatedSessionIndex != nil {
            return
        } catch ACPClientError.jsonrpc(let error)
            where error.code == -32600 && AnyCodable.object(error.data)?["reason"] as? String == "forked_history_in_use" {
            throw ACPSessionDiscoveryError.forkedHistoryInUse
        }
        defer { response.acknowledgeDurableConsumption() }
        _ = try JSONDecoder().decode(EmptyObject.self, from: response.body)
    }

    public func cancel(sessionId: String) async throws {
        // ACP defines `session/cancel` as a JSON-RPC NOTIFICATION
        // (no `id`, no reply). Sending it as a request and awaiting a
        // response left `userCancel()` suspended forever against
        // spec-compliant agents, so the UI never returned to idle.
        try await client.notify(ACPRequest(method: "session/cancel",
                                           params: ACPSessionCancelParams(sessionId: sessionId)))
    }

    public func stopBackgroundTask(sessionId: String, asyncTaskId: String) async throws -> Bool {
        struct Params: Encodable { let sessionId: String
        let asyncTaskId: String }
        struct Result: Decodable { let stopped: Bool }
        let response = try await client.send(ACPRequest(
            method: "_session/async_task/stop", params: Params(sessionId: sessionId, asyncTaskId: asyncTaskId)))
        defer { response.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(Result.self, from: response.body).stopped
    }

    /// `detail: "full"` counts each category with the token-count API;
    /// `"summary"` estimates locally from the last response's usage.
    public func contextBreakdown(sessionId: String, detail: String) async throws -> ACPContextBreakdown {
        struct Params: Encodable { let sessionId: String
        let detail: String }
        let response = try await client.send(ACPRequest(
            method: "_alas/context_usage", params: Params(sessionId: sessionId, detail: detail)))
        defer { response.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPContextBreakdown.self, from: response.body)
    }

    // ACP wire methods use snake_case (`session/set_mode`,
    // `session/set_model`). Cursor / Kiro / claude-agent-acp all
    // method-not-found camelCase variants, which previously left Alas
    // showing the new selection while the agent stayed on the old one.
    public func setMode(sessionId: String, modeId: String) async throws {
        let resp = try await client.send(ACPRequest(method: "session/set_mode",
                                                    params: ACPSessionSetModeParams(sessionId: sessionId, modeId: modeId)))
        resp.acknowledgeDurableConsumption()
    }

    public func setModel(sessionId: String, modelId: String) async throws {
        let resp = try await client.send(ACPRequest(method: "session/set_model",
                                                    params: ACPSessionSetModelParams(sessionId: sessionId, modelId: modelId)))
        resp.acknowledgeDurableConsumption()
    }

    public func controlGoal(
        sessionId: String,
        capability: ACPGoalCapability,
        action: ACPGoalAction,
        objective: String? = nil
    ) async throws {
        return try await withCodexHooksReview(required: action == .set || action == .resume) {
            guard capability.actions.contains(action) else {
                throw ACPGoalControlError.unsupportedAction(action)
            }
            let normalizedObjective: String?
            if action == .set {
                let trimmed = objective?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !trimmed.isEmpty else { throw ACPGoalControlError.objectiveRequired }
                normalizedObjective = trimmed
            } else {
                normalizedObjective = nil
            }
            var params = ACPGoalControlParams(sessionId: sessionId, action: action, objective: normalizedObjective)
            if action == .set || action == .resume { params.meta = hookRequestMeta }
            let response = try await client.send(ACPRequest(
                method: capability.controlMethod,
                params: params
            ))
            defer { response.acknowledgeDurableConsumption() }
            _ = try JSONDecoder().decode(EmptyObject.self, from: response.body)
        }
    }

    public func listProviders() async throws -> [ACPProviderInfo] {
        let response = try await client.send(ACPRequest(
            method: "providers/list",
            params: ACPProvidersListParams()
        ))
        defer { response.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPProvidersListResult.self, from: response.body).providers
    }

    public func setProvider(_ params: ACPProviderSetParams) async throws -> [ACPProviderInfo] {
        return try await withCodexHooksInvalidation {
            let response = try await client.send(ACPRequest(method: "providers/set", params: params))
            response.acknowledgeDurableConsumption()
            return try await listProviders()
                }
    }

    public func disableProvider(providerId: String) async throws -> [ACPProviderInfo] {
        return try await withCodexHooksInvalidation {
            let response = try await client.send(ACPRequest(
                method: "providers/disable",
                params: ACPProviderDisableParams(providerId: providerId)
            ))
            response.acknowledgeDurableConsumption()
            return try await listProviders()
                }
    }

    /// The options a session would start with in `cwd`, or the ones
    /// `sessionId` would restore or fork with. Only for an agent that
    /// advertised `sessionCapabilities.options`; nothing is created.
    public func sessionOptions(
        cwd: String,
        additionalDirectories: [String] = [],
        sessionId: String? = nil
    ) async throws -> ACPSessionNewResult {
        let resp = try await client.send(ACPRequest(
            method: "session/options",
            params: ACPSessionOptionsParams(cwd: cwd, additionalDirectories: additionalDirectories, sessionId: sessionId)))
        defer { resp.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPSessionNewResult.self, from: resp.body)
    }

    /// Sends a config-option change and returns the agent's refreshed
    /// `configOptions` list. The agent may return empty (older/non-compliant
    /// implementations) in which case the caller's optimistic local update
    /// stands; on a full echo the caller should overwrite local state so
    /// dependent options stay in sync.
    public func setConfigOption(sessionId: String,
                         configId: String,
                         value: ACPConfigValue) async throws -> [ACPConfigOption] {
        let resp = try await client.send(ACPRequest(method: "session/set_config_option",
                                                    params: ACPSessionSetConfigOptionParams(
                                                        sessionId: sessionId,
                                                        configId: configId,
                                                        value: value)))
        defer { resp.acknowledgeDurableConsumption() }
        let result = try? JSONDecoder().decode(ACPSessionSetConfigOptionResult.self, from: resp.body)
        return result?.configOptions ?? []
    }

    @discardableResult
    public func prompt(
        sessionId: String,
        blocks: [ACPContentBlock],
        brokerOperationKey: String? = nil,
        acknowledgeDurableConsumption: Bool = true,
        fileChangeReportRequestId: String? = nil,
        predictedPromptRequestID: String? = nil,
        onRequestHandoff: (@Sendable () -> Void)? = nil,
        onTransportHandoff: (@Sendable () -> Void)? = nil,
        beforeRequestHandoff: (@Sendable (ACPBrokerGeneration?) async throws -> Void)? = nil,
        onRequestHandoffDidOccur: (@Sendable () throws -> Void)? = nil
    ) async throws -> ACPPromptOutcome {
        let handoff = onRequestHandoff.map(ACPRequestHandoff.init)
        let handoffBoundary = onRequestHandoffDidOccur.map(ACPRequestHandoffBoundary.init)
        return try await withCodexHooksReview() {
            var params = ACPSessionPromptParams(sessionId: sessionId, prompt: blocks)
            params.meta = hookRequestMeta
            if let fileChangeReportRequestId {
                var meta = params.meta ?? ACPSessionMeta()
                meta.agentFileChangeReportRequest = .init(requestId: fileChangeReportRequestId)
                params.meta = meta
            }
            if let predictedPromptRequestID {
                var meta = params.meta ?? ACPSessionMeta()
                meta.promptSuggestions = .init(id: predictedPromptRequestID)
                params.meta = meta
            }
            let request = ACPRequest(
                method: "session/prompt",
                params: params,
                brokerOperationKey: brokerOperationKey
            )
            let resp: ACPResponse
            do {
                if let beforeRequestHandoff,
                   let preparingClient = client as? ACPRequestHandoffPreparing {
                    resp = try await preparingClient.send(
                        request,
                        beforeRequestHandoff: beforeRequestHandoff,
                        onRequestHandoff: {
                            try handoffBoundary?.fire()
                            onTransportHandoff?()
                            handoff?.fire()
                        }
                    )
                } else if handoff != nil || onTransportHandoff != nil {
                    resp = try await client.send(request, onRequestHandoff: {
                        onTransportHandoff?()
                        handoff?.fire()
                    })
                } else {
                    resp = try await client.send(request)
                }
            } catch {
                handoff?.fire()
                throw error
            }
            let result = try? JSONDecoder().decode(ACPSessionPromptResult.self, from: resp.body)
            let failure = negotiatedSessionFailure ? result?.failure ?? .absent : .absent
            // A failure record is acknowledged by the runner, once its row is saved.
            if acknowledgeDurableConsumption, !failure.isPresent {
                resp.acknowledgeDurableConsumption()
                return ACPPromptOutcome(acknowledgement: nil, quota: result?.quota, stopReason: result?.stopReason ?? .init(), failure: failure)
            }
            return ACPPromptOutcome(acknowledgement: resp.durableConsumptionAcknowledgement,
                quota: result?.quota, stopReason: result?.stopReason ?? .init(), failure: failure)
        }
    }

    public func steer(
        sessionId: String, blocks: [ACPContentBlock],
        brokerOperationKey: String? = nil,
        onRequestHandoff: (@Sendable () -> Void)? = nil
    ) async throws -> ACPSteeringResult {
        let handoff = onRequestHandoff.map(ACPRequestHandoff.init)
        return try await withCodexHooksReview() {
            var params = ACPSteeringParams(sessionId: sessionId, prompt: blocks)
            if let token = reviewedCodexHooksToken { params.meta["codexHooks"] = ["reviewToken": token] }
            let request = ACPRequest(
                method: "_session/steering",
                params: params,
                brokerOperationKey: brokerOperationKey
            )
            let response: ACPResponse
            func dispatch() async throws -> ACPResponse {
                if let handoff {
                    return try await client.send(request, onRequestHandoff: { handoff.fire() })
                }
                return try await client.send(request)
            }
            do {
                do {
                    response = try await dispatch()
                } catch {
                    // The broker already completed this exact operation. Reusing
                    // its saved key recovers the outcome without another delivery.
                    guard brokerOperationKey != nil, error is ACPBrokerDurableCompletionReplayError else { throw error }
                    response = try await dispatch()
                }
            } catch {
                handoff?.fire()
                throw error
            }
            struct DecodedResult: Decodable { let outcome: ACPSteeringOutcome }
            return ACPSteeringResult(
                outcome: Result { try JSONDecoder().decode(DecodedResult.self, from: response.body).outcome },
                acknowledgement: response.durableConsumptionAcknowledgement)
        }
    }

    public func acknowledgeDurableSessionResponses() {
        durableResponseLock.lock()
        let acknowledgements = pendingDurableSessionResponses
        pendingDurableSessionResponses.removeAll(keepingCapacity: true)
        durableResponseLock.unlock()
        for acknowledgement in acknowledgements {
            acknowledgement()
        }
    }

    private func deferDurableSessionResponse(_ response: ACPResponse) {
        guard let acknowledgement = response.durableConsumptionAcknowledgement else { return }
        durableResponseLock.lock()
        pendingDurableSessionResponses.append(acknowledgement)
        durableResponseLock.unlock()
    }

    private var hookRequestMeta: ACPSessionMeta? {
        guard let token = reviewedCodexHooksToken else { return nil }
        var meta = ACPSessionMeta()
        meta.codexHooks = .init(reviewToken: token)
        return meta
    }

    public func listCodexHooks(cwd: String) async throws -> ACPCodexHooksList {
        guard negotiatedCodexHooks else { throw ACPClientError.decoding("Codex hook review was not negotiated") }
        struct Params: Encodable { let cwd: String }
        let response = try await client.send(ACPRequest(method: "_codex/hooks/list", params: Params(cwd: cwd)))
        defer { response.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(ACPCodexHooksList.self, from: response.body)
    }

    public func trustCodexHooks(cwd: String, reviewToken: String, hooks: [ACPCodexHookIdentity]) async throws -> Bool {
        guard negotiatedCodexHooks else { throw ACPClientError.decoding("Codex hook review was not negotiated") }
        struct Params: Encodable {
            let cwd: String
            let reviewToken: String
            let hooks: [ACPCodexHookIdentity]
        }
        struct Response: Decodable { let trusted: Bool }
        let response = try await client.send(ACPRequest(method: "_codex/hooks/trust", params: Params(cwd: cwd, reviewToken: reviewToken, hooks: hooks)))
        defer { response.acknowledgeDurableConsumption() }
        return try JSONDecoder().decode(Response.self, from: response.body).trusted
    }

    public func shutdown() async {
        await invalidateCodexHooksReview()
        await client.shutdown()
    }

    public func detach() async {
        await invalidateCodexHooksReview()
        await client.detach()
    }
}

public enum ACPSessionReadError: Error, Equatable {
    /// The history before the cursor changed: read from the start again.
    case invalidCursor
}
