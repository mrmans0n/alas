import Foundation

/// Wire protocol version advertised in `hello`. Bump only for changes an
/// older client or server cannot tolerate; additive optional fields do not
/// count.
public enum RemoteProtocolVersion: Sendable {
    public static let current = 1
}

/// One of the sending Mac's peers, as reported in `hello` so a client can
/// render the gateway's peer list without a separate request. `state` is
/// `"online"` only when that peer's sessions are actually reachable through
/// this Mac; `"unverified"` marks a record that connects but is not pinned
/// to a proven key, and the rest mirror `RemotePeerConnection.State`.
public struct RemoteHelloPeer: Codable, Equatable, Sendable {
    public let serverId: String
    public let name: String
    public let state: String
    /// That peer's own icon; nil when it never sent one or sent an id this
    /// build does not know.
    public let icon: PeerIcon?

    public init(serverId: String, name: String, state: String, icon: PeerIcon? = nil) {
        self.serverId = serverId
        self.name = name
        self.state = state
        self.icon = icon
    }

    private enum CodingKeys: String, CodingKey { case serverId, name, state, icon }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverId = try c.decode(String.self, forKey: .serverId)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(String.self, forKey: .state)
        icon = PeerIcon(wireValue: try? c.decodeIfPresent(String.self, forKey: .icon))
    }
}

/// What a Mac says about itself in the first frame of every socket.
public struct RemoteServerIdentity: Equatable, Sendable {
    public let serverId: String
    public let name: String
    /// The icon this Mac's owner picked.
    public let icon: PeerIcon?
    public let peers: [RemoteHelloPeer]
    /// The `PeerConsoleCapability` values this server serves; empty for one
    /// with no terminal consoles.
    public let consoleCapabilities: [String]
    /// The `HostProtocolCapability` values this server serves.
    public let hostCapabilities: [String]
    /// The release a headless host runs, when it knows it.
    public let hostVersion: String?

    public init(
        serverId: String, name: String, icon: PeerIcon? = nil, peers: [RemoteHelloPeer] = [],
        consoleCapabilities: [String], hostCapabilities: [String],
        hostVersion: String? = nil
    ) {
        self.serverId = serverId
        self.name = name
        self.icon = icon
        self.peers = peers
        self.consoleCapabilities = consoleCapabilities
        self.hostCapabilities = hostCapabilities
        self.hostVersion = hostVersion
    }

    /// The same identity naming no other paired Macs.
    public var withoutPeers: RemoteServerIdentity {
        RemoteServerIdentity(serverId: serverId, name: name, icon: icon, consoleCapabilities: consoleCapabilities,
                             hostCapabilities: hostCapabilities, hostVersion: hostVersion)
    }
}

/// An `@` mention, offered by the host's `mentionCandidates` and sent back
/// with a prompt. The host resolves `value` itself and refuses a prompt
/// whose mention it can't resolve inside the session's project.
public struct RemoteMention: Codable, Equatable, Hashable, Sendable {
    public static let file = "file"
    public static let session = "session"
    public static let symbol = "symbol"
    /// An agent, or one of its models, to delegate to (`ACPAgentReference`).
    public static let agent = "agent"

    /// `file`, `session`, `symbol` or `agent`.
    public let kind: String
    /// A worktree-relative path, a session id, an `alas-symbol` URI, or an
    /// `alas-agent` URI.
    public let value: String
    /// What the composer shows after the `@`.
    public let name: String
    /// Secondary text for the picker row.
    public var detail: String? = nil

    public init(kind: String, value: String, name: String, detail: String? = nil) {
        self.kind = kind
        self.value = value
        self.name = name
        self.detail = detail
    }
}

public struct RemoteModelInfo: Codable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct RemoteAttachment: Codable, Equatable, Sendable {
    public let name: String?
    public let mimeType: String
    public let dataBase64: String

    public init(name: String?, mimeType: String, dataBase64: String) {
        self.name = name
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
    }
}

public struct RemoteSessionConfig: Codable, Equatable, Sendable {
    public var sessionId: String
    public let models: [RemoteModelInfo]
    public let modes: [RemoteModelInfo]
    public var currentModel: String?
    public var currentMode: String?
    public var autoRunEnabled: Bool
    public let acceptsImages: Bool
    public var chips: RemoteChipState? = nil
    public var supportsSteering: Bool? = nil
    /// The agent's slash commands, for the viewer's picker. Nil on older hosts.
    public var availableCommands: [RemoteSlashCommand]? = nil
    /// Context window and token usage for the composer's ring. Nil until the
    /// agent reports any, and on older hosts.
    public var usage: RemoteUsage? = nil
    /// Set by hosts that serve `queueMove` and `queuePromote`. Older hosts
    /// drop unknown verbs, so viewers hide reordering without it.
    public var supportsQueueReorder: Bool? = nil
    /// Set by hosts that serve `searchMentions` and resolve `sendPrompt`
    /// mentions. Older hosts would drop both.
    public var supportsMentions: Bool? = nil
    /// Set by hosts that schedule a `sendPrompt` with `scheduledAt`. Older
    /// hosts would send it at once, so viewers hide Schedule without it.
    public var supportsScheduledPrompts: Bool? = nil
    /// Why the session's agent cannot run on the host, or the error it last
    /// hit, as the host's own banner words it. Nil when nothing is wrong,
    /// and on older hosts.
    public var agentIssue: RemoteAgentIssue? = nil
    /// The session's goal, as the Mac's goal pill shows it. Nil without one, and on older hosts.
    public var goal: RemoteSessionGoal? = nil
    /// The worktree's GitHub or GitLab repository, which references in its
    /// text point into and `resolveReferences` looks up. Nil without one,
    /// and on older hosts.
    public var codeHost: RemoteCodeHost? = nil
    /// The session's MCP servers, as the Mac's MCP pill lists them. Nil without any, and on older hosts.
    public var mcp: RemoteMCPStatus? = nil

    public init(sessionId: String, models: [RemoteModelInfo], modes: [RemoteModelInfo], currentModel: String? = nil, currentMode: String? = nil, autoRunEnabled: Bool, acceptsImages: Bool, chips: RemoteChipState? = nil, supportsSteering: Bool? = nil, availableCommands: [RemoteSlashCommand]? = nil, usage: RemoteUsage? = nil, supportsQueueReorder: Bool? = nil, supportsMentions: Bool? = nil, agentIssue: RemoteAgentIssue? = nil, codeHost: RemoteCodeHost? = nil) {
        self.sessionId = sessionId
        self.models = models
        self.modes = modes
        self.currentModel = currentModel
        self.currentMode = currentMode
        self.autoRunEnabled = autoRunEnabled
        self.acceptsImages = acceptsImages
        self.chips = chips
        self.supportsSteering = supportsSteering
        self.availableCommands = availableCommands
        self.usage = usage
        self.supportsQueueReorder = supportsQueueReorder
        self.supportsMentions = supportsMentions
        self.agentIssue = agentIssue
        self.codeHost = codeHost
    }
}

public struct RemoteAgentIssue: Codable, Equatable, Sendable {
    /// `needsSetup`, `needsAuth`, `setupError`, `failed` (the agent could
    /// not start or attach) or `error` (a prompt failed on a running agent).
    public var kind: String
    public var message: String

    public init(kind: String, message: String) {
        self.kind = kind
        self.message = message
    }
}

public struct RemoteSlashCommand: Codable, Equatable, Sendable {
    public var command: String
    public var description: String?
    public var hint: String?
    /// Set when the command is a skill. Nil on older hosts.
    public var skill: RemoteSkillInfo? = nil

    public init(command: String, description: String? = nil, hint: String? = nil, skill: RemoteSkillInfo? = nil) {
        self.command = command
        self.description = description
        self.hint = hint
        self.skill = skill
    }
}

public struct RemoteUsage: Codable, Equatable, Sendable {
    public var modelName: String?
    public var context: RemoteContextWindow?
    /// Per-model totals for the last turn and for the session so far, each
    /// already reduced to the one number the popover shows.
    public var lastTurn: [RemoteTokenUsage]
    public var cumulative: [RemoteTokenUsage]

    public init(modelName: String? = nil, context: RemoteContextWindow? = nil, lastTurn: [RemoteTokenUsage], cumulative: [RemoteTokenUsage]) {
        self.modelName = modelName
        self.context = context
        self.lastTurn = lastTurn
        self.cumulative = cumulative
    }
}

public struct RemoteContextWindow: Codable, Equatable, Sendable {
    public var used: Int
    public var size: Int
    public var costAmount: Double?
    public var costCurrency: String?

    public init(used: Int, size: Int, costAmount: Double? = nil, costCurrency: String? = nil) {
        self.used = used
        self.size = size
        self.costAmount = costAmount
        self.costCurrency = costCurrency
    }
}

public struct RemoteTokenUsage: Codable, Equatable, Sendable {
    public var label: String
    public var tokens: Int

    public init(label: String, tokens: Int) {
        self.label = label
        self.tokens = tokens
    }
}

public struct RemoteChipState: Codable, Equatable, Sendable {
    public var model: RemoteChip?
    public var thinking: RemoteChip?
    public var mode: RemoteChip?
    public var parameters: [RemoteParameterChip]
    public var booleans: [RemoteBooleanOption]
    /// "supported" | "ignored"
    public var autoRun: String

    public init(model: RemoteChip? = nil, thinking: RemoteChip? = nil, mode: RemoteChip? = nil, parameters: [RemoteParameterChip], booleans: [RemoteBooleanOption], autoRun: String) {
        self.model = model
        self.thinking = thinking
        self.mode = mode
        self.parameters = parameters
        self.booleans = booleans
        self.autoRun = autoRun
    }
}

public struct RemoteChip: Codable, Equatable, Sendable {
    /// "model" | "mode" | "config"
    public var source: String
    public var configId: String?
    public var options: [RemoteChipOption]
    public var currentId: String?
    /// Absent from older hosts. Display only.
    public var recommendedId: String?

    public init(source: String, configId: String? = nil, options: [RemoteChipOption], currentId: String? = nil,
                recommendedId: String? = nil) {
        self.source = source
        self.configId = configId
        self.options = options
        self.currentId = currentId
        self.recommendedId = recommendedId
    }
}

public struct RemoteChipOption: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var description: String?
    public var kind: String?

    public init(id: String, name: String, description: String? = nil, kind: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
        self.kind = kind
    }
}

public struct RemoteParameterChip: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var presentation: String
    public var chip: RemoteChip

    public init(id: String, label: String, presentation: String, chip: RemoteChip) {
        self.id = id
        self.label = label
        self.presentation = presentation
        self.chip = chip
    }
}

public struct RemoteBooleanOption: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var value: Bool

    public init(id: String, name: String, value: Bool) {
        self.id = id
        self.name = name
        self.value = value
    }
}

/// The hello capability of a host that takes a phone's `pushRegistration`.
public enum PushRelayCapability {
    public static let v1 = "push.relay.v1"
}

/// What a phone asks a host to push for, in `pushRegistration`.
public enum RemotePushKind {
    /// A session waits on a permission request.
    public static let permission = "permission"
    /// A session waits on a question, plan, form or visual aid.
    public static let input = "input"
    /// A session's turn ended.
    public static let finished = "finished"
    /// A new item in the Mac's own inbox: a failed run, conflicts, CI or review feedback.
    public static let inbox = "inbox"
    /// What a registration without kinds gets, as before kinds existed.
    public static let defaults: Set<String> = [permission, input]
}

/// Client → server. `type` discriminates. The first generic parameter is this message's own `.host` payload and the second is the `.peerHost` payload; the Mac pins them via the typealiases in AlasHostCore.
public enum RemoteClientMessageOf<ClientHost: Codable & Equatable & Sendable, ServerHost: Codable & Equatable & Sendable>: Equatable, Sendable {
    /// Sent by Alas peer connections after the server's `hello`. Browsers
    /// never send it and servers never wait for it.
    ///
    /// `challenge` is a fresh nonce the connecting peer minted for THIS
    /// socket. A peer whose record is pinned to key material sends one and
    /// refuses to go online until the answering `identityProof` verifies
    /// against that key; a browser, and a peer with nothing pinned yet,
    /// omits it and the server signs nothing.
    ///
    /// `capabilities` lists what this peer serves the server in return, from
    /// those the server's `hello` offered, such as
    /// `HostProtocolCapability.delegationReverseV1`. Empty for a browser and
    /// for an older peer.
    case helloAck(protocolVersion: Int, challenge: String? = nil, capabilities: [String] = [])
    case listSessions
    case listWorktrees
    case listAgents
    /// Answered at once with `pong` carrying the same id; clients time it for latency.
    case ping(requestId: String)
    case listProjects
    case listBranches(projectId: String)
    case createWorktreeSession(
        projectId: String, base: String, branch: String, agentId: String,
        modelId: String? = nil, effortId: String? = nil, repoHook: RepoHookConsent? = nil, useBranchNaming: Bool? = nil)
    case createSession(worktreeId: String, agentId: String, modelId: String? = nil, effortId: String? = nil)
    case subscribe(sessionId: String)
    case unsubscribe(sessionId: String)
    case permissionDecision(sessionId: String, requestId: Int, optionId: String, persistScope: String?)
    case questionAnswer(sessionId: String, requestId: Int, answers: [RemoteQuestionAnswer])
    case planResponse(sessionId: String, requestId: JSONRPCID, action: String, reason: String?)
    case elicitationResponse(
        sessionId: String,
        requestId: String,
        action: String,
        content: [String: ACPElicitationValue]?
    )
    case takeOver(sessionId: String)
    /// Hands the host the push relay it posts this phone's attention pings
    /// to; a nil token unregisters. Sent only to hosts that advertise
    /// `PushRelayCapability.v1`. `kinds` (`RemotePushKind`) nil means the defaults.
    case pushRegistration(relayURL: String, relayToken: String?, kinds: [String]? = nil)
    /// Opens a stored session as a tab on the host; see `PeerSessionTabsCapability`.
    case openSessionTab(sessionId: String)
    /// Closes the host's tab for a session, keeping it in recent history.
    case closeSessionTab(sessionId: String)
    /// Installs the ACP adapter the session's agent is missing on the host,
    /// then connects it again; see `PeerAdapterInstallCapability`.
    case installAdapter(sessionId: String)
    /// `pastedSpans` mark collapsed pastes in `text`, so the row shows their
    /// badges; older hosts ignore them. `scheduledAt` queues the prompt to
    /// send then, as Schedule send does locally; only for a host whose config
    /// sets `supportsScheduledPrompts`, as an older one would send it at once.
    case sendPrompt(
        sessionId: String, text: String, attachments: [RemoteAttachment], intent: String,
        mentions: [RemoteMention] = [], pastedSpans: [ACPPastedTextSpan] = [], scheduledAt: Date? = nil)
    /// Asks for `@` candidates matching `query`; answered by
    /// `mentionCandidates`. Served when `supportsMentions` is set.
    case searchMentions(sessionId: String, query: String)
    case stop(sessionId: String)
    case setModel(sessionId: String, modelId: String)
    case setMode(sessionId: String, modeId: String)
    case setAutoRun(sessionId: String, enabled: Bool)
    case setConfigOption(sessionId: String, configId: String, value: ACPConfigValue)
    case renameSession(sessionId: String, title: String)
    case fetchOlder(sessionId: String, beforeIndex: Int, limit: Int)
    case queueForceSend(sessionId: String, itemId: String)
    case queueRemove(sessionId: String, itemId: String)
    case queueRetry(sessionId: String, itemId: String)
    case queueEdit(sessionId: String, itemId: String)
    case queueClear(sessionId: String)
    /// Moves `itemId` into `targetItemId`'s slot, as dropping one queue row
    /// on another does locally. Served when `supportsQueueReorder` is set.
    case queueMove(sessionId: String, itemId: String, targetItemId: String)
    /// Moves `itemId` to the front without interrupting a running turn.
    case queuePromote(sessionId: String, itemId: String)
    /// `base`, on these three reads, compares against that branch in place
    /// of the host's base branch; see `HostProtocolCapability.changesBaseV1`.
    case listChanges(
        sessionId: String,
        comparisonMode: ChangesComparisonMode? = nil,
        base: String? = nil
    )
    case fileDiff(
        sessionId: String,
        path: String,
        stage: String?,
        comparisonMode: ChangesComparisonMode? = nil,
        base: String? = nil
    )
    /// `includeIgnored` also lists the nodes git ignores or excludes; see
    /// `HostProtocolCapability.filesIgnoredV1`.
    case listFiles(
        sessionId: String,
        path: String?,
        comparisonMode: ChangesComparisonMode? = nil,
        includeIgnored: Bool = false,
        base: String? = nil
    )
    case listCommitFiles(sessionId: String, sha: String)
    case commitFileDiff(sessionId: String, sha: String, path: String)
    case readFile(sessionId: String, path: String)
    case readTranscriptImage(sessionId: String, path: String)
    /// One Version of an artifact the session's owner published, answered by
    /// `artifactContents` or `artifactUnavailable`; see `HostProtocolCapability.artifacts`.
    case readArtifact(sessionId: String, path: String, version: Int)
    /// A skill command's `SKILL.md`, answered by `fileContents` with `path`
    /// set to the command, or `fileUnavailable`. The host reads only the
    /// file the session's own command list names.
    case readSkill(sessionId: String, command: String)
    /// Asks what `#N`/`!N` references name; answered by `referenceSummaries`.
    /// Served when the session's config carries `codeHost`.
    case resolveReferences(sessionId: String, spellings: [String])
    /// The tail of a tool call's terminal; see `PeerToolTerminalCapability`.
    case readToolTerminal(sessionId: String, terminalId: String)
    /// A subagent's own transcript; see `PeerSubagentCapability`.
    case readSubagent(sessionId: String, subagentId: String)
    /// A suggestion for the session's next prompt; see
    /// `HostProtocolCapability.sessionsNextPromptV1`.
    case suggestNextPrompt(sessionId: String)
    /// Asks `question` in a read-only side session forked from the session,
    /// replacing its open side question, as the Mac's `/btw` does. Answered by
    /// `sideQuestionStarted` or `sideQuestionFailed` echoing `requestId`, a
    /// client token that tells this question's replies from an earlier one's;
    /// see `PeerSideQuestionCapability`.
    case askSideQuestion(sessionId: String, question: String, requestId: String)
    /// Closes the session's side question `requestId` and deletes its side
    /// session; a question that replaced it meanwhile stays.
    case dismissSideQuestion(sessionId: String, requestId: String)
    /// Keeps the session's side question as a regular session, refused unless
    /// `sideSessionId` is still its side session. Answered by
    /// `sideQuestionKept` or `sideQuestionFailed` echoing the question's `requestId`.
    case keepSideQuestion(sessionId: String, requestId: String, sideSessionId: String)
    /// The phone's answer to a visual aid question. `action` is "answer" or
    /// "dismiss"; the gateway validates the choices against the question.
    /// `requestId` is an opaque correlation token echoed on any `visualAidRejected`, so one of several
    /// phones on a federated session can tell its own rejection from another's.
    case visualAidResponse(sessionId: String, visualId: String, action: String, selectedOptionIds: [String], note: String?, requestId: String? = nil)
    /// Peer console traffic; see `PeerConsoleRequest`.
    case console(PeerConsoleRequest)
    /// Direct peer device traffic; see `PeerDeviceRequest`.
    case device(PeerDeviceRequest)
    /// Forwarded run endpoint traffic; see `PeerPortForwardRequest`.
    case portForward(PeerPortForwardRequest)
    /// A host protocol message; see `HostClientMessage`.
    case host(ClientHost)
    /// The answer to a `RemoteServerMessage.peerHost` request, or an event of
    /// a subscription it opened: see `HostProtocolCapability.delegationReverseV1`.
    case peerHost(ServerHost)
}

extension RemoteClientMessageOf: Codable {
    private enum CodingKeys: String, CodingKey { case type, sessionId, requestId, optionId, persistScope, answers, action, reason, content, text, attachments, modelId, effortId, modeId, enabled, configId, value, title, worktreeId, agentId, beforeIndex, limit, itemId, targetItemId, intent, mentions, pastedSpans, scheduledAt, query, projectId, base, branch, path, stage, comparisonMode, protocolVersion, challenge, capabilities, sha, visualId, selectedOptionIds, note, console, device, portForward, host, peerHost, repoHook, useBranchNaming, includeIgnored, relayURL, relayToken, pushKinds, terminalId, subagentId, command, spellings, sideSessionId, version }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "helloAck":
            self = .helloAck(
                protocolVersion: try c.decode(Int.self, forKey: .protocolVersion),
                challenge: try c.decodeIfPresent(String.self, forKey: .challenge),
                capabilities: (try? c.decodeIfPresent([String].self, forKey: .capabilities)) ?? [])
        case "listSessions": self = .listSessions
        case "listWorktrees": self = .listWorktrees
        case "listAgents": self = .listAgents
        case "ping": self = .ping(requestId: try c.decode(String.self, forKey: .requestId))
        case "listProjects": self = .listProjects
        case "listBranches":
            self = .listBranches(projectId: try c.decode(String.self, forKey: .projectId))
        case "createWorktreeSession":
            self = .createWorktreeSession(
                projectId: try c.decode(String.self, forKey: .projectId),
                base: try c.decode(String.self, forKey: .base),
                branch: try c.decode(String.self, forKey: .branch),
                agentId: try c.decode(String.self, forKey: .agentId),
                modelId: try c.decodeIfPresent(String.self, forKey: .modelId),
                effortId: try c.decodeIfPresent(String.self, forKey: .effortId),
                repoHook: try c.decodeIfPresent(RepoHookConsent.self, forKey: .repoHook),
                useBranchNaming: try c.decodeIfPresent(Bool.self, forKey: .useBranchNaming))
        case "createSession":
            self = .createSession(
                worktreeId: try c.decode(String.self, forKey: .worktreeId),
                agentId: try c.decode(String.self, forKey: .agentId),
                modelId: try c.decodeIfPresent(String.self, forKey: .modelId),
                effortId: try c.decodeIfPresent(String.self, forKey: .effortId))
        case "subscribe": self = .subscribe(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "unsubscribe": self = .unsubscribe(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "permissionDecision":
            self = .permissionDecision(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(Int.self, forKey: .requestId),
                optionId: try c.decode(String.self, forKey: .optionId),
                persistScope: try c.decodeIfPresent(String.self, forKey: .persistScope))
        case "questionAnswer":
            self = .questionAnswer(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(Int.self, forKey: .requestId),
                answers: try c.decode([RemoteQuestionAnswer].self, forKey: .answers))
        case "visualAidResponse":
            self = .visualAidResponse(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                visualId: try c.decode(String.self, forKey: .visualId),
                action: try c.decode(String.self, forKey: .action),
                selectedOptionIds: try c.decodeIfPresent([String].self, forKey: .selectedOptionIds) ?? [],
                note: try c.decodeIfPresent(String.self, forKey: .note),
                requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "planResponse":
            self = .planResponse(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(JSONRPCID.self, forKey: .requestId),
                action: try c.decode(String.self, forKey: .action),
                reason: try c.decodeIfPresent(String.self, forKey: .reason))
        case "elicitationResponse":
            self = .elicitationResponse(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(String.self, forKey: .requestId),
                action: try c.decode(String.self, forKey: .action),
                content: try c.decodeIfPresent(
                    [String: ACPElicitationValue].self,
                    forKey: .content
                )
            )
        case "takeOver":
            self = .takeOver(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "pushRegistration":
            self = .pushRegistration(
                relayURL: try c.decode(String.self, forKey: .relayURL),
                relayToken: try c.decodeIfPresent(String.self, forKey: .relayToken),
                kinds: try c.decodeIfPresent([String].self, forKey: .pushKinds))
        case "openSessionTab":
            self = .openSessionTab(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "closeSessionTab":
            self = .closeSessionTab(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "installAdapter":
            self = .installAdapter(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "sendPrompt":
            self = .sendPrompt(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                text: try c.decode(String.self, forKey: .text),
                attachments: try c.decodeIfPresent([RemoteAttachment].self, forKey: .attachments) ?? [],
                // Absent on clients cached before queue parity shipped; those
                // clients only ever meant "auto".
                intent: try c.decodeIfPresent(String.self, forKey: .intent) ?? "auto",
                mentions: try c.decodeIfPresent([RemoteMention].self, forKey: .mentions) ?? [],
                // Spans are presentation only: a malformed list must not refuse the prompt.
                pastedSpans: (try? c.decodeIfPresent([ACPPastedTextSpan].self, forKey: .pastedSpans)) ?? [],
                // Unix milliseconds, as a queued prompt's `scheduledAt`.
                scheduledAt: try c.decodeIfPresent(Double.self, forKey: .scheduledAt)
                    .map { Date(timeIntervalSince1970: $0 / 1_000) })
        case "searchMentions":
            self = .searchMentions(sessionId: try c.decode(String.self, forKey: .sessionId),
                                   query: try c.decode(String.self, forKey: .query))
        case "stop":
            self = .stop(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "setModel":
            self = .setModel(sessionId: try c.decode(String.self, forKey: .sessionId), modelId: try c.decode(String.self, forKey: .modelId))
        case "setMode":
            self = .setMode(sessionId: try c.decode(String.self, forKey: .sessionId), modeId: try c.decode(String.self, forKey: .modeId))
        case "setConfigOption":
            self = .setConfigOption(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                configId: try c.decode(String.self, forKey: .configId),
                value: try c.decode(ACPConfigValue.self, forKey: .value))
        case "setAutoRun":
            self = .setAutoRun(sessionId: try c.decode(String.self, forKey: .sessionId), enabled: try c.decode(Bool.self, forKey: .enabled))
        case "renameSession":
            self = .renameSession(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                title: try c.decode(String.self, forKey: .title))
        case "fetchOlder":
            self = .fetchOlder(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                beforeIndex: try c.decode(Int.self, forKey: .beforeIndex),
                limit: try c.decode(Int.self, forKey: .limit))
        case "queueForceSend":
            self = .queueForceSend(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                itemId: try c.decode(String.self, forKey: .itemId))
        case "queueRemove":
            self = .queueRemove(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                itemId: try c.decode(String.self, forKey: .itemId))
        case "queueRetry":
            self = .queueRetry(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                itemId: try c.decode(String.self, forKey: .itemId))
        case "queueEdit":
            self = .queueEdit(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                itemId: try c.decode(String.self, forKey: .itemId))
        case "queueClear":
            self = .queueClear(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "queueMove":
            self = .queueMove(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                itemId: try c.decode(String.self, forKey: .itemId),
                targetItemId: try c.decode(String.self, forKey: .targetItemId))
        case "queuePromote":
            self = .queuePromote(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                itemId: try c.decode(String.self, forKey: .itemId))
        case "listChanges":
            self = .listChanges(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                comparisonMode: try c.decodeIfPresent(
                    ChangesComparisonMode.self,
                    forKey: .comparisonMode
                ),
                base: try c.decodeIfPresent(String.self, forKey: .base)
            )
        case "fileDiff":
            self = .fileDiff(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                stage: try c.decodeIfPresent(String.self, forKey: .stage),
                comparisonMode: try c.decodeIfPresent(
                    ChangesComparisonMode.self,
                    forKey: .comparisonMode
                ),
                base: try c.decodeIfPresent(String.self, forKey: .base)
            )
        case "listFiles":
            self = .listFiles(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decodeIfPresent(String.self, forKey: .path),
                comparisonMode: try c.decodeIfPresent(
                    ChangesComparisonMode.self,
                    forKey: .comparisonMode
                ),
                includeIgnored: try c.decodeIfPresent(Bool.self, forKey: .includeIgnored) ?? false,
                base: try c.decodeIfPresent(String.self, forKey: .base)
            )
        case "listCommitFiles":
            self = .listCommitFiles(sessionId: try c.decode(String.self, forKey: .sessionId),
                                    sha: try c.decode(String.self, forKey: .sha))
        case "commitFileDiff":
            self = .commitFileDiff(sessionId: try c.decode(String.self, forKey: .sessionId),
                                   sha: try c.decode(String.self, forKey: .sha),
                                   path: try c.decode(String.self, forKey: .path))
        case "readTranscriptImage":
            self = .readTranscriptImage(sessionId: try c.decode(String.self, forKey: .sessionId),
                                        path: try c.decode(String.self, forKey: .path))
        case "readArtifact":
            self = .readArtifact(sessionId: try c.decode(String.self, forKey: .sessionId),
                                 path: try c.decode(String.self, forKey: .path),
                                 version: try c.decode(Int.self, forKey: .version))
        case "readFile":
            self = .readFile(sessionId: try c.decode(String.self, forKey: .sessionId),
                             path: try c.decode(String.self, forKey: .path))
        case "readSkill":
            self = .readSkill(sessionId: try c.decode(String.self, forKey: .sessionId),
                              command: try c.decode(String.self, forKey: .command))
        case "resolveReferences":
            self = .resolveReferences(sessionId: try c.decode(String.self, forKey: .sessionId),
                                      spellings: try c.decode([String].self, forKey: .spellings))
        case "readToolTerminal":
            self = .readToolTerminal(sessionId: try c.decode(String.self, forKey: .sessionId),
                                     terminalId: try c.decode(String.self, forKey: .terminalId))
        case "readSubagent":
            self = .readSubagent(sessionId: try c.decode(String.self, forKey: .sessionId),
                                 subagentId: try c.decode(String.self, forKey: .subagentId))
        case "suggestNextPrompt":
            self = .suggestNextPrompt(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "askSideQuestion":
            self = .askSideQuestion(sessionId: try c.decode(String.self, forKey: .sessionId),
                                    question: try c.decode(String.self, forKey: .text),
                                    requestId: try c.decode(String.self, forKey: .requestId))
        case "dismissSideQuestion":
            self = .dismissSideQuestion(sessionId: try c.decode(String.self, forKey: .sessionId),
                                        requestId: try c.decode(String.self, forKey: .requestId))
        case "keepSideQuestion":
            self = .keepSideQuestion(sessionId: try c.decode(String.self, forKey: .sessionId),
                                     requestId: try c.decode(String.self, forKey: .requestId),
                                     sideSessionId: try c.decode(String.self, forKey: .sideSessionId))
        case "console":
            self = .console(try c.decode(PeerConsoleRequest.self, forKey: .console))
        case "device":
            self = .device(try c.decode(PeerDeviceRequest.self, forKey: .device))
        case "portForward":
            self = .portForward(try c.decode(PeerPortForwardRequest.self, forKey: .portForward))
        case "host":
            self = .host(try c.decode(ClientHost.self, forKey: .host))
        case "peerHost":
            self = .peerHost(try c.decode(ServerHost.self, forKey: .peerHost))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown type \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .helloAck(let protocolVersion, let challenge, let capabilities):
            try c.encode("helloAck", forKey: .type)
            try c.encodeIfPresent(challenge, forKey: .challenge)
            try c.encode(protocolVersion, forKey: .protocolVersion)
            if !capabilities.isEmpty { try c.encode(capabilities, forKey: .capabilities) }
        case .listSessions: try c.encode("listSessions", forKey: .type)
        case .listWorktrees:
            try c.encode("listWorktrees", forKey: .type)
        case .listAgents:
            try c.encode("listAgents", forKey: .type)
        case .ping(let requestId):
            try c.encode("ping", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
        case .listProjects:
            try c.encode("listProjects", forKey: .type)
        case .listBranches(let projectId):
            try c.encode("listBranches", forKey: .type)
            try c.encode(projectId, forKey: .projectId)
        case .createWorktreeSession(let projectId, let base, let branch, let agentId, let modelId, let effortId, let repoHook, let useBranchNaming):
            try c.encode("createWorktreeSession", forKey: .type)
            try c.encode(projectId, forKey: .projectId)
            try c.encode(base, forKey: .base)
            try c.encode(branch, forKey: .branch)
            try c.encode(agentId, forKey: .agentId)
            try c.encodeIfPresent(modelId, forKey: .modelId)
            try c.encodeIfPresent(effortId, forKey: .effortId)
            try c.encodeIfPresent(repoHook, forKey: .repoHook)
            try c.encodeIfPresent(useBranchNaming, forKey: .useBranchNaming)
        case .createSession(let worktreeId, let agentId, let modelId, let effortId):
            try c.encode("createSession", forKey: .type)
            try c.encode(worktreeId, forKey: .worktreeId)
            try c.encode(agentId, forKey: .agentId)
            try c.encodeIfPresent(modelId, forKey: .modelId)
            try c.encodeIfPresent(effortId, forKey: .effortId)
        case .subscribe(let s): try c.encode("subscribe", forKey: .type)
        try c.encode(s, forKey: .sessionId)
        case .unsubscribe(let s): try c.encode("unsubscribe", forKey: .type)
        try c.encode(s, forKey: .sessionId)
        case .permissionDecision(let s, let r, let o, let p):
            try c.encode("permissionDecision", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(r, forKey: .requestId)
            try c.encode(o, forKey: .optionId)
            try c.encodeIfPresent(p, forKey: .persistScope)
        case .questionAnswer(let s, let r, let a):
            try c.encode("questionAnswer", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(r, forKey: .requestId)
            try c.encode(a, forKey: .answers)
        case .visualAidResponse(let s, let v, let a, let ids, let n, let requestId):
            try c.encode("visualAidResponse", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(v, forKey: .visualId)
            try c.encode(a, forKey: .action)
            try c.encode(ids, forKey: .selectedOptionIds)
            try c.encodeIfPresent(n, forKey: .note)
            try c.encodeIfPresent(requestId, forKey: .requestId)
        case .planResponse(let s, let r, let action, let reason):
            try c.encode("planResponse", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(r, forKey: .requestId)
            try c.encode(action, forKey: .action)
            try c.encodeIfPresent(reason, forKey: .reason)
        case .elicitationResponse(let s, let r, let action, let content):
            try c.encode("elicitationResponse", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(r, forKey: .requestId)
            try c.encode(action, forKey: .action)
            try c.encodeIfPresent(content, forKey: .content)
        case .takeOver(let s):
            try c.encode("takeOver", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .pushRegistration(let url, let token, let kinds):
            try c.encode("pushRegistration", forKey: .type)
            try c.encode(url, forKey: .relayURL)
            try c.encodeIfPresent(token, forKey: .relayToken)
            try c.encodeIfPresent(kinds, forKey: .pushKinds)
        case .openSessionTab(let s):
            try c.encode("openSessionTab", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .closeSessionTab(let s):
            try c.encode("closeSessionTab", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .installAdapter(let s):
            try c.encode("installAdapter", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .sendPrompt(let s, let t, let a, let intent, let mentions, let pastedSpans, let scheduledAt):
            try c.encode("sendPrompt", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(t, forKey: .text)
            try c.encode(a, forKey: .attachments)
            try c.encode(intent, forKey: .intent)
            if !mentions.isEmpty { try c.encode(mentions, forKey: .mentions) }
            if !pastedSpans.isEmpty { try c.encode(pastedSpans, forKey: .pastedSpans) }
            if let scheduledAt { try c.encode(scheduledAt.timeIntervalSince1970 * 1_000, forKey: .scheduledAt) }
        case .searchMentions(let s, let query):
            try c.encode("searchMentions", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(query, forKey: .query)
        case .stop(let s):
            try c.encode("stop", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .setModel(let id, let m):
            try c.encode("setModel", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(m, forKey: .modelId)
        case .setMode(let id, let m):
            try c.encode("setMode", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(m, forKey: .modeId)
        case .setConfigOption(let id, let configId, let value):
            try c.encode("setConfigOption", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(configId, forKey: .configId)
            try c.encode(value, forKey: .value)
        case .setAutoRun(let id, let e):
            try c.encode("setAutoRun", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(e, forKey: .enabled)
        case .renameSession(let id, let title):
            try c.encode("renameSession", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(title, forKey: .title)
        case .fetchOlder(let id, let beforeIndex, let limit):
            try c.encode("fetchOlder", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(beforeIndex, forKey: .beforeIndex)
            try c.encode(limit, forKey: .limit)
        case .queueForceSend(let s, let itemId):
            try c.encode("queueForceSend", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(itemId, forKey: .itemId)
        case .queueRemove(let s, let itemId):
            try c.encode("queueRemove", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(itemId, forKey: .itemId)
        case .queueRetry(let s, let itemId):
            try c.encode("queueRetry", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(itemId, forKey: .itemId)
        case .queueEdit(let s, let itemId):
            try c.encode("queueEdit", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(itemId, forKey: .itemId)
        case .queueClear(let s):
            try c.encode("queueClear", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .queueMove(let s, let itemId, let targetItemId):
            try c.encode("queueMove", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(itemId, forKey: .itemId)
            try c.encode(targetItemId, forKey: .targetItemId)
        case .queuePromote(let s, let itemId):
            try c.encode("queuePromote", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(itemId, forKey: .itemId)
        case .listChanges(let s, let comparisonMode, let base):
            try c.encode("listChanges", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encodeIfPresent(comparisonMode, forKey: .comparisonMode)
            try c.encodeIfPresent(base, forKey: .base)
        case .fileDiff(let s, let path, let stage, let comparisonMode, let base):
            try c.encode("fileDiff", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(stage, forKey: .stage)
            try c.encodeIfPresent(comparisonMode, forKey: .comparisonMode)
            try c.encodeIfPresent(base, forKey: .base)
        case .listFiles(let s, let path, let comparisonMode, let includeIgnored, let base):
            try c.encode("listFiles", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encodeIfPresent(path, forKey: .path)
            try c.encodeIfPresent(comparisonMode, forKey: .comparisonMode)
            // Omitted unless set, so older hosts read the same request.
            if includeIgnored { try c.encode(true, forKey: .includeIgnored) }
            try c.encodeIfPresent(base, forKey: .base)
        case .listCommitFiles(let s, let sha):
            try c.encode("listCommitFiles", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(sha, forKey: .sha)
        case .commitFileDiff(let s, let sha, let path):
            try c.encode("commitFileDiff", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(sha, forKey: .sha)
            try c.encode(path, forKey: .path)
        case .readTranscriptImage(let s, let path):
            try c.encode("readTranscriptImage", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
        case .readArtifact(let s, let path, let version):
            try c.encode("readArtifact", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(version, forKey: .version)
        case .readFile(let s, let path):
            try c.encode("readFile", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
        case .readSkill(let s, let command):
            try c.encode("readSkill", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(command, forKey: .command)
        case .resolveReferences(let s, let spellings):
            try c.encode("resolveReferences", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(spellings, forKey: .spellings)
        case .readToolTerminal(let s, let terminalId):
            try c.encode("readToolTerminal", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(terminalId, forKey: .terminalId)
        case .readSubagent(let s, let subagentId):
            try c.encode("readSubagent", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(subagentId, forKey: .subagentId)
        case .suggestNextPrompt(let s):
            try c.encode("suggestNextPrompt", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .askSideQuestion(let s, let question, let requestId):
            try c.encode("askSideQuestion", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(question, forKey: .text)
            try c.encode(requestId, forKey: .requestId)
        case .dismissSideQuestion(let s, let requestId):
            try c.encode("dismissSideQuestion", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(requestId, forKey: .requestId)
        case .keepSideQuestion(let s, let requestId, let side):
            try c.encode("keepSideQuestion", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(side, forKey: .sideSessionId)
        case .console(let request):
            try c.encode("console", forKey: .type)
            try c.encode(request, forKey: .console)
        case .device(let request):
            try c.encode("device", forKey: .type)
            try c.encode(request, forKey: .device)
        case .portForward(let request):
            try c.encode("portForward", forKey: .type)
            try c.encode(request, forKey: .portForward)
        case .host(let message):
            try c.encode("host", forKey: .type)
            try c.encode(message, forKey: .host)
        case .peerHost(let message):
            try c.encode("peerHost", forKey: .type)
            try c.encode(message, forKey: .peerHost)
        }
    }
}

extension RemoteClientMessageOf {
    /// Control messages bypass the per-connection serial processing chain
    /// (RemoteConnection.dispatchMessage): they are idempotent and must not
    /// queue behind transcript work. Everything else stays strictly ordered
    /// (e.g. takeOver-before-sendPrompt).
    public var isControl: Bool {
        if case .stop = self { return true }
        return false
    }

    /// A read against another base answers differently, so it is its own request.
    private static func dedupKey(_ key: String, base: String?) -> String {
        base.map { key + "\u{0}base\u{0}" + $0 } ?? key
    }

    /// Dedup key for the read-only file-request verbs, matching
    /// `RemoteSessionGateway`'s own per-verb key shape (kept identical so
    /// the two dedup layers agree on identity). `nil` for every other
    /// message.
    ///
    /// `RemoteConnection.dispatchMessage` checks this BEFORE enqueueing into
    /// the per-connection processing chain: these verbs are not `isControl`,
    /// so they're always serialized behind `processingTail` like any other
    /// ordered message — by the time a duplicate's `handle` call would run,
    /// the original's has already completed and released its key, so a
    /// dedup guard that only lives inside `handle` never actually rejects
    /// anything for a real client. Checking here, at enqueue time, catches a
    /// duplicate that arrives while the original is still queued or
    /// in-flight, before it wastes a spot in the ordered chain (and,
    /// downstream, a git process) on a request that will show identical
    /// results to the one already running.
    public var fileRequestDedupKey: String? {
        switch self {
        case .listChanges(let sessionId, let comparisonMode, let base):
            let key = if let comparisonMode {
                "listChanges\u{0}\(sessionId)\u{0}\(comparisonMode.rawValue)"
            } else {
                "listChanges\u{0}\(sessionId)"
            }
            return Self.dedupKey(key, base: base)
        case .fileDiff(let sessionId, let path, let stage, let comparisonMode, let base):
            let key = if let comparisonMode {
                "fileDiff\u{0}\(sessionId)\u{0}\(path)\u{0}\(stage ?? "")\u{0}\(comparisonMode.rawValue)"
            } else {
                "fileDiff\u{0}\(sessionId)\u{0}\(path)\u{0}\(stage ?? "")"
            }
            return Self.dedupKey(key, base: base)
        case .listFiles(let sessionId, let path, let comparisonMode, let includeIgnored, let base):
            let key = if let comparisonMode {
                "listFiles\u{0}\(sessionId)\u{0}\(path ?? "")\u{0}\(comparisonMode.rawValue)"
            } else {
                "listFiles\u{0}\(sessionId)\u{0}\(path ?? "")"
            }
            return Self.dedupKey(includeIgnored ? key + "\u{0}ignored" : key, base: base)
        case .listCommitFiles(let sessionId, let sha):
            return "listCommitFiles\u{0}\(sessionId)\u{0}\(sha)"
        case .commitFileDiff(let sessionId, let sha, let path):
            return "commitFileDiff\u{0}\(sessionId)\u{0}\(sha)\u{0}\(path)"
        case .readTranscriptImage(let sessionId, let path):
            return "readTranscriptImage\u{0}\(sessionId)\u{0}\(path)"
        case .readArtifact(let sessionId, let path, let version):
            return "readArtifact\u{0}\(sessionId)\u{0}\(path)\u{0}\(version)"
        case .readFile(let sessionId, let path):
            return "readFile\u{0}\(sessionId)\u{0}\(path)"
        case .readSkill(let sessionId, let command):
            return "readSkill\u{0}\(sessionId)\u{0}\(command)"
        case .readToolTerminal(let sessionId, let terminalId):
            return "readToolTerminal\u{0}\(sessionId)\u{0}\(terminalId)"
        case .readSubagent(let sessionId, let subagentId):
            return "readSubagent\u{0}\(sessionId)\u{0}\(subagentId)"
        default:
            return nil
        }
    }

    /// Messages that establish or change which turn is active (answering a
    /// visual aid starts one with its prompt; dismissing one sends nothing),
    /// and so a
    /// following `stop` must wait for them specifically (not the whole
    /// ordered queue) before running — otherwise stop could land before a
    /// still-in-flight `sendPrompt`/`takeOver` finishes, find no active turn
    /// to cancel, and the turn the user just started would proceed anyway
    /// right after they pressed Stop. Read/list/config verbs are excluded so
    /// stop stays fast when a client is simply scrolled up mid-backfill.
    public var isDriveOrdering: Bool {
        switch self {
        case .visualAidResponse(_, _, let action, _, _, _):
            return action == "answer"
        case .sendPrompt, .takeOver,
             .queueForceSend, .queueRemove, .queueRetry, .queueEdit,
             .queueClear, .queueMove, .queuePromote:
            return true
        default: return false
        }
    }
}

/// Server → client. `type` discriminates. The first generic parameter is this message's own `.host` payload and the second is the `.peerHost` payload; the Mac pins them via the typealiases in AlasHostCore.
public enum RemoteServerMessageOf<ServerHost: Codable & Equatable & Sendable, ClientHost: Codable & Equatable & Sendable>: Equatable, Sendable {
    /// First frame after a successful upgrade, before any reply.
    /// `capabilities` lists optional features this Mac serves, such as
    /// `PeerConsoleCapability.v1`; absent on older Macs.
    case hello(protocolVersion: Int, serverId: String, name: String, icon: PeerIcon? = nil,
               federationEnabled: Bool = false, peers: [RemoteHelloPeer] = [], capabilities: [String] = [],
               hostVersion: String? = nil)
    /// Answer to a `helloAck` that carried a challenge: this Mac's public
    /// key and a signature over the asking peer's own nonce. Sent on the
    /// socket that will carry traffic, so what is proved is the identity of
    /// whoever is actually on the other end of THIS connection — not of
    /// whatever answered a side-channel probe.
    case identityProof(challenge: String, publicKey: String, signature: String)
    case sessionList(sessions: [RemoteSessionSummary])
    case worktreeList(worktrees: [RemoteWorktreeOption])
    case agentList(agents: [RemoteAgentOption])
    case projectList(projects: [RemoteProjectOption])
    case branchList(projectId: String, branches: [String], preferredBase: String)
    case branchListFailed(projectId: String, message: String)
    case worktreeSessionCreated(session: RemoteSessionSummary)
    case worktreeSessionCreationFailed(stage: RemoteWorktreeSessionCreationStage, message: String, worktreeId: String?)
    /// Nothing was created: the client's user must approve `hook` first.
    case worktreeSessionNeedsRepoHookApproval(hook: PeerRepoHook)
    case sessionCreated(session: RemoteSessionSummary)
    case createSessionFailed(message: String)
    case transcriptSnapshot(
        sessionId: String, streamingState: String, canDrive: Bool, messages: [RemoteWireMessage],
        firstIndex: Int, totalCount: Int, epoch: Int, revision: Int, hasCancellableBackgroundWork: Bool = false)
    case transcriptDelta(
        sessionId: String, streamingState: String, canDrive: Bool, upserts: [RemoteWireMessage],
        epoch: Int, revision: Int, hasCancellableBackgroundWork: Bool = false)
    case transcriptPage(sessionId: String, epoch: Int, firstIndex: Int, messages: [RemoteWireMessage])
    case stopPending(sessionId: String)
    /// Answer to a client's `ping`. Hosts before it ignore `ping`.
    case pong(requestId: String)
    case permissionRequest(sessionId: String, payload: RemotePermissionPayload)
    case permissionResolved(sessionId: String, requestId: Int)
    case questionRequest(sessionId: String, payload: RemoteQuestionPayload)
    case questionResolved(sessionId: String, requestId: Int)
    case planRequest(sessionId: String, payload: RemotePlanPayload)
    case planResolved(sessionId: String, requestId: JSONRPCID)
    case elicitationRequest(sessionId: String, payload: RemoteElicitationPayload)
    case elicitationResolved(sessionId: String, requestId: String)
    case sessionClosed(sessionId: String)
    /// The server dropped a `sendPrompt` (caller is no longer the writer, or
    /// the prompt was empty), so the client should restore the user's text
    /// instead of silently losing it. `reason` is why the session's agent
    /// cannot take it, when the host knows; nil on older hosts.
    case promptRejected(sessionId: String, reason: String? = nil)
    /// The server refused a `visualAidResponse` (reason: notWriter, notFound,
    /// alreadyAnswered, invalid or failed), so the phone re-enables the card.
    /// `requestId` echoes the response's token when it carried one.
    case visualAidRejected(sessionId: String, visualId: String, reason: String, requestId: String? = nil)
    /// The host opened or closed the tab for `sessionId`. Every tab action
    /// gets exactly one of these two replies, in request order; the session
    /// list refresh that follows a success carries the new `isActive`.
    case sessionTabActionSucceeded(sessionId: String)
    /// The host could not open or close the tab for `sessionId` (unknown id,
    /// archived row, worktree gone, or a peer that does not serve tab actions).
    case sessionTabActionFailed(sessionId: String, message: String)
    case sessionConfig(RemoteSessionConfig)
    case sessionRenamed(sessionId: String, title: String)
    case queueState(sessionId: String, items: [RemoteQueuedPrompt])
    case queueEditRestored(sessionId: String, itemId: String, text: String)
    /// `sessionId` is set when the error is about a specific session (e.g. a
    /// failed rename), so a gateway forwarding it from a peer's home Mac can
    /// route it back to whichever federated client asked — an unscoped error
    /// has nowhere to be routed and is only ever shown on the connection that
    /// triggered it. Nil for every non-session-specific error.
    case error(message: String, sessionId: String? = nil)
    case changeList(
        sessionId: String, comparisonRef: String?, metricsAvailable: Bool,
        files: [RemoteChangedFile], staged: [RemoteChangedFile], unstaged: [RemoteChangedFile],
        commits: [RemoteCommit], truncated: Bool, commitsTruncated: Bool = false,
        // Whether `staged`/`unstaged` were capped, apart from `files`; nil from older hosts.
        workingTreeTruncated: Bool? = nil,
        // The worktree's in-progress cherry-pick/revert/merge/rebase; nil from older hosts and with none.
        operation: MergeOperation? = nil,
        // The commit checked out; nil from older hosts.
        headSHA: String? = nil)
    case changeListFailed(sessionId: String, reason: RemoteFileAccessReason, message: String?)
    case fileDiffResult(
        sessionId: String, path: String, stage: String? = nil, hunks: [RemoteDiffHunk], truncated: Bool,
        metadataNote: String? = nil)
    case fileDiffFailed(sessionId: String, path: String, stage: String? = nil, reason: RemoteFileAccessReason, message: String?)
    case commitFiles(sessionId: String, sha: String, files: [RemoteChangedFile], truncated: Bool)
    case commitFilesFailed(sessionId: String, sha: String, reason: RemoteFileAccessReason, message: String?)
    case commitDiffResult(sessionId: String, sha: String, path: String, hunks: [RemoteDiffHunk], truncated: Bool,
                          metadataNote: String? = nil)
    case commitDiffFailed(sessionId: String, sha: String, path: String, reason: RemoteFileAccessReason, message: String?)
    case fileTree(sessionId: String, path: String?, nodes: [RemoteFileNode], truncated: Bool)
    case fileTreeFailed(sessionId: String, path: String?, reason: RemoteFileAccessReason, message: String?)
    /// `version` is the read bytes' version; nil from a host that predates it.
    case fileContents(sessionId: String, path: String, text: String, truncated: Bool, version: WorktreeFileVersion? = nil)
    case fileUnavailable(
        sessionId: String, path: String, reason: RemoteFileAccessReason,
        byteSize: Int?, message: String?)
    /// A file's raw bytes, the answer to `HostWorktreeRead.fileBytes`.
    case fileBytes(sessionId: String, path: String, data: Data, byteSize: Int)
    /// Session-scoped browser image response, separate from editor file replies.
    case transcriptImage(sessionId: String, path: String, data: Data?)
    /// The answer to `readArtifact`: the Version's bytes and the artifact's kind.
    case artifactContents(sessionId: String, path: String, version: Int, kind: ArtifactKind, data: Data)
    /// `readArtifact` was not answered with bytes; `byteSize` is set for `tooLarge`.
    case artifactUnavailable(
        sessionId: String, path: String, version: Int,
        reason: RemoteArtifactUnavailableReason, byteSize: Int?)
    /// The answer to `readToolTerminal`: up to 8 KiB of the terminal's
    /// ANSI-stripped output and its exit status, or `retained: false` with
    /// empty text when the host no longer has the terminal.
    case toolTerminal(sessionId: String, terminalId: String, text: String, truncated: Bool, exitCode: Int?, signal: String?, retained: Bool)
    /// The answer to `readSubagent`: the newest rows of the child's own
    /// transcript that fit a frame, and its `ACPSubagentState` raw value, or
    /// `found: false` with no state and no rows when the session has no such child.
    case subagentTranscript(sessionId: String, subagentId: String, found: Bool, state: String?, messages: [RemoteWireMessage])
    /// The answer to `suggestNextPrompt`: nil when the host has none for the
    /// session as it stands.
    case nextPromptSuggestion(sessionId: String, text: String?)
    /// The answer to `askSideQuestion`: the question went to `sideSessionId`,
    /// a hidden session the client subscribes to for the answer. Its rows
    /// below `answerStart` are the parent's conversation, copied in so the
    /// side agent knows it, and whatever that agent said as it attached; a
    /// viewer shows only the rows from there on. Nil from hosts that predate it.
    case sideQuestionStarted(sessionId: String, requestId: String, sideSessionId: String, answerStart: Int? = nil)
    /// The answer to `keepSideQuestion`: `sideSessionId` is now a regular session.
    case sideQuestionKept(sessionId: String, requestId: String, sideSessionId: String)
    /// `askSideQuestion` or `keepSideQuestion` was refused, and why.
    case sideQuestionFailed(sessionId: String, requestId: String, message: String)
    /// Every caption the host holds for the session's turn changes cards, replacing those sent before:
    /// after the session's transcript, and again whenever one is written. A client that does not know
    /// the case skips it.
    case turnCaptions(sessionId: String, captions: [RemoteTurnCaption])
    /// The answer to `HostWorktreeRead.fileHistory`: `truncated` when more commits touched it.
    case fileHistory(sessionId: String, path: String, entries: [HostFileHistoryEntry], truncated: Bool)
    case fileHistoryFailed(sessionId: String, path: String, reason: RemoteFileAccessReason, message: String?)
    /// The answer to `searchMentions`, echoing its query so a viewer drops
    /// answers to keystrokes it has moved past.
    case mentionCandidates(sessionId: String, query: String, candidates: [RemoteMention])
    /// The answer to `resolveReferences`, one entry per spelling the host
    /// could look up.
    case referenceSummaries(sessionId: String, entries: [RemoteReferenceEntry])
    /// Peer console traffic; see `PeerConsoleEvent`.
    case console(PeerConsoleEvent)
    /// Direct peer device traffic; see `PeerDeviceEvent`.
    case device(PeerDeviceEvent)
    /// Forwarded run endpoint traffic; see `PeerPortForwardEvent`.
    case portForward(PeerPortForwardEvent)
    /// A host protocol message; see `HostServerMessage`.
    case host(ServerHost)
    /// A host protocol request from this server to the client, sent only on a
    /// socket whose `helloAck` acknowledged
    /// `HostProtocolCapability.delegationReverseV1`. A client that does not
    /// know the case skips it.
    case peerHost(ClientHost)
}

extension RemoteServerMessageOf: Codable {
    private enum CodingKeys: String, CodingKey {
        case headSHA
        case type, sessions, sessionId, projectId, streamingState, canDrive, messages, upserts, payload, requestId, message
        case hasCancellableBackgroundWork
        case worktrees, agents, session, projects, branches, preferredBase, stage, worktreeId
        case chips, supportsSteering, availableCommands, usage, supportsQueueReorder, supportsScheduledPrompts, supportsMentions, agentIssue, goal, codeHost, mcp
        case query, candidates
        case models, modes, currentModel, currentMode, autoRunEnabled, acceptsImages, title
        case firstIndex, totalCount, epoch, revision
        case items, itemId, text
        case path, files, staged, unstaged, commits, comparisonRef, metricsAvailable, truncated, hunks, nodes, reason, byteSize
        case metadataNote, commitsTruncated, workingTreeTruncated, operation, sha
        case protocolVersion, serverId, name, icon, hubEnabled, federationEnabled, peers, capabilities, hostVersion, console, device, portForward, host, peerHost
        case challenge, publicKey, signature
        case visualId
        case hook
        case version, entries, kind
        case data
        case terminalId, exitCode, signal, retained
        case subagentId, found, state
        case captions
        case sideSessionId
        case answerStart
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "hello":
            self = .hello(
                protocolVersion: try c.decode(Int.self, forKey: .protocolVersion),
                serverId: try c.decode(String.self, forKey: .serverId),
                name: try c.decode(String.self, forKey: .name),
                icon: PeerIcon(wireValue: try? c.decodeIfPresent(String.self, forKey: .icon)),
                federationEnabled: try c.decodeIfPresent(Bool.self, forKey: .federationEnabled) ?? false,
                peers: try c.decodeIfPresent([RemoteHelloPeer].self, forKey: .peers) ?? [],
                capabilities: try c.decodeIfPresent([String].self, forKey: .capabilities) ?? [],
                hostVersion: try c.decodeIfPresent(String.self, forKey: .hostVersion))
        case "console":
            self = .console(try c.decode(PeerConsoleEvent.self, forKey: .console))
        case "device":
            self = .device(try c.decode(PeerDeviceEvent.self, forKey: .device))
        case "portForward":
            self = .portForward(try c.decode(PeerPortForwardEvent.self, forKey: .portForward))
        case "host":
            self = .host(try c.decode(ServerHost.self, forKey: .host))
        case "peerHost":
            self = .peerHost(try c.decode(ClientHost.self, forKey: .peerHost))
        case "identityProof":
            self = .identityProof(
                challenge: try c.decode(String.self, forKey: .challenge),
                publicKey: try c.decode(String.self, forKey: .publicKey),
                signature: try c.decode(String.self, forKey: .signature))
        case "sessionList": self = .sessionList(sessions: try c.decode([RemoteSessionSummary].self, forKey: .sessions))
        case "worktreeList":
            self = .worktreeList(worktrees: try c.decode([RemoteWorktreeOption].self, forKey: .worktrees))
        case "agentList":
            self = .agentList(agents: try c.decode([RemoteAgentOption].self, forKey: .agents))
        case "projectList":
            self = .projectList(projects: try c.decode([RemoteProjectOption].self, forKey: .projects))
        case "branchList":
            self = .branchList(
                projectId: try c.decode(String.self, forKey: .projectId),
                branches: try c.decode([String].self, forKey: .branches),
                preferredBase: try c.decode(String.self, forKey: .preferredBase))
        case "branchListFailed":
            self = .branchListFailed(
                projectId: try c.decode(String.self, forKey: .projectId),
                message: try c.decode(String.self, forKey: .message))
        case "worktreeSessionCreated":
            self = .worktreeSessionCreated(session: try c.decode(RemoteSessionSummary.self, forKey: .session))
        case "worktreeSessionCreationFailed":
            self = .worktreeSessionCreationFailed(
                stage: try c.decode(RemoteWorktreeSessionCreationStage.self, forKey: .stage),
                message: try c.decode(String.self, forKey: .message),
                worktreeId: try c.decodeIfPresent(String.self, forKey: .worktreeId))
        case "worktreeSessionNeedsRepoHookApproval":
            self = .worktreeSessionNeedsRepoHookApproval(hook: try c.decode(PeerRepoHook.self, forKey: .hook))
        case "sessionCreated":
            self = .sessionCreated(session: try c.decode(RemoteSessionSummary.self, forKey: .session))
        case "createSessionFailed":
            self = .createSessionFailed(message: try c.decode(String.self, forKey: .message))
        case "transcriptSnapshot":
            self = .transcriptSnapshot(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                streamingState: try c.decode(String.self, forKey: .streamingState),
                canDrive: try c.decode(Bool.self, forKey: .canDrive),
                messages: try c.decode([RemoteWireMessage].self, forKey: .messages),
                firstIndex: try c.decode(Int.self, forKey: .firstIndex),
                totalCount: try c.decode(Int.self, forKey: .totalCount),
                epoch: try c.decode(Int.self, forKey: .epoch),
                revision: try c.decode(Int.self, forKey: .revision),
                hasCancellableBackgroundWork: try c.decodeIfPresent(Bool.self, forKey: .hasCancellableBackgroundWork) ?? false)
        case "transcriptDelta":
            self = .transcriptDelta(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                streamingState: try c.decode(String.self, forKey: .streamingState),
                canDrive: try c.decode(Bool.self, forKey: .canDrive),
                upserts: try c.decode([RemoteWireMessage].self, forKey: .upserts),
                epoch: try c.decode(Int.self, forKey: .epoch),
                revision: try c.decode(Int.self, forKey: .revision),
                hasCancellableBackgroundWork: try c.decodeIfPresent(Bool.self, forKey: .hasCancellableBackgroundWork) ?? false)
        case "transcriptPage":
            self = .transcriptPage(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                epoch: try c.decode(Int.self, forKey: .epoch),
                firstIndex: try c.decode(Int.self, forKey: .firstIndex),
                messages: try c.decode([RemoteWireMessage].self, forKey: .messages))
        case "stopPending":
            self = .stopPending(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "pong":
            self = .pong(requestId: try c.decode(String.self, forKey: .requestId))
        case "permissionRequest":
            self = .permissionRequest(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                payload: try c.decode(RemotePermissionPayload.self, forKey: .payload))
        case "permissionResolved":
            self = .permissionResolved(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(Int.self, forKey: .requestId))
        case "questionRequest":
            self = .questionRequest(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                payload: try c.decode(RemoteQuestionPayload.self, forKey: .payload))
        case "questionResolved":
            self = .questionResolved(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(Int.self, forKey: .requestId))
        case "planRequest":
            self = .planRequest(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                payload: try c.decode(RemotePlanPayload.self, forKey: .payload))
        case "planResolved":
            self = .planResolved(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(JSONRPCID.self, forKey: .requestId))
        case "elicitationRequest":
            self = .elicitationRequest(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                payload: try c.decode(RemoteElicitationPayload.self, forKey: .payload)
            )
        case "elicitationResolved":
            self = .elicitationResolved(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                requestId: try c.decode(String.self, forKey: .requestId)
            )
        case "sessionClosed": self = .sessionClosed(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "visualAidRejected":
            self = .visualAidRejected(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                visualId: try c.decode(String.self, forKey: .visualId),
                reason: try c.decode(String.self, forKey: .reason),
                requestId: try c.decodeIfPresent(String.self, forKey: .requestId))
        case "promptRejected":
            self = .promptRejected(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                reason: try? c.decodeIfPresent(String.self, forKey: .reason) ?? nil)
        case "sessionTabActionSucceeded":
            self = .sessionTabActionSucceeded(sessionId: try c.decode(String.self, forKey: .sessionId))
        case "sessionTabActionFailed":
            self = .sessionTabActionFailed(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                message: try c.decode(String.self, forKey: .message))
        case "sessionConfig":
            var config = RemoteSessionConfig(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                models: try c.decode([RemoteModelInfo].self, forKey: .models),
                modes: try c.decode([RemoteModelInfo].self, forKey: .modes),
                currentModel: try c.decodeIfPresent(String.self, forKey: .currentModel),
                currentMode: try c.decodeIfPresent(String.self, forKey: .currentMode),
                autoRunEnabled: try c.decode(Bool.self, forKey: .autoRunEnabled),
                acceptsImages: try c.decode(Bool.self, forKey: .acceptsImages))
            // Deliberately lenient: a malformed or future-shaped chips payload
            // degrades to the legacy model/mode UI instead of dropping the frame.
            config.chips = try? c.decodeIfPresent(RemoteChipState.self, forKey: .chips) ?? nil
            config.supportsSteering = try c.decodeIfPresent(Bool.self, forKey: .supportsSteering)
            config.availableCommands = try? c.decodeIfPresent([RemoteSlashCommand].self, forKey: .availableCommands) ?? nil
            config.usage = try? c.decodeIfPresent(RemoteUsage.self, forKey: .usage) ?? nil
            config.supportsQueueReorder = try? c.decodeIfPresent(Bool.self, forKey: .supportsQueueReorder) ?? nil
            config.supportsScheduledPrompts = try? c.decodeIfPresent(Bool.self, forKey: .supportsScheduledPrompts) ?? nil
            config.supportsMentions = try? c.decodeIfPresent(Bool.self, forKey: .supportsMentions) ?? nil
            config.agentIssue = try? c.decodeIfPresent(RemoteAgentIssue.self, forKey: .agentIssue) ?? nil
            config.goal = try? c.decodeIfPresent(RemoteSessionGoal.self, forKey: .goal) ?? nil
            config.codeHost = try? c.decodeIfPresent(RemoteCodeHost.self, forKey: .codeHost) ?? nil
            config.mcp = try? c.decodeIfPresent(RemoteMCPStatus.self, forKey: .mcp) ?? nil
            self = .sessionConfig(config)
        case "sessionRenamed":
            self = .sessionRenamed(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                title: try c.decode(String.self, forKey: .title))
        case "queueState":
            self = .queueState(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                items: try c.decode([RemoteQueuedPrompt].self, forKey: .items))
        case "queueEditRestored":
            self = .queueEditRestored(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                itemId: try c.decode(String.self, forKey: .itemId),
                text: try c.decode(String.self, forKey: .text))
        case "error":
            self = .error(
                message: try c.decode(String.self, forKey: .message),
                sessionId: try c.decodeIfPresent(String.self, forKey: .sessionId))
        case "changeList":
            self = .changeList(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                comparisonRef: try c.decodeIfPresent(String.self, forKey: .comparisonRef),
                metricsAvailable: try c.decode(Bool.self, forKey: .metricsAvailable),
                files: try c.decode([RemoteChangedFile].self, forKey: .files),
                staged: try c.decodeIfPresent([RemoteChangedFile].self, forKey: .staged) ?? [],
                unstaged: try c.decodeIfPresent([RemoteChangedFile].self, forKey: .unstaged) ?? [],
                commits: try c.decodeIfPresent([RemoteCommit].self, forKey: .commits) ?? [],
                truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false,
                commitsTruncated: try c.decodeIfPresent(Bool.self, forKey: .commitsTruncated) ?? false,
                workingTreeTruncated: try c.decodeIfPresent(Bool.self, forKey: .workingTreeTruncated),
                operation: (try? c.decodeIfPresent(MergeOperation.self, forKey: .operation)) ?? nil,
                headSHA: try c.decodeIfPresent(String.self, forKey: .headSHA))
        case "changeListFailed":
            self = .changeListFailed(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                reason: try c.decode(RemoteFileAccessReason.self, forKey: .reason),
                message: try c.decodeIfPresent(String.self, forKey: .message))
        case "fileDiffResult":
            self = .fileDiffResult(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                stage: try c.decodeIfPresent(String.self, forKey: .stage),
                hunks: try c.decode([RemoteDiffHunk].self, forKey: .hunks),
                truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false,
                metadataNote: try c.decodeIfPresent(String.self, forKey: .metadataNote))
        case "fileDiffFailed":
            self = .fileDiffFailed(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                stage: try c.decodeIfPresent(String.self, forKey: .stage),
                reason: try c.decode(RemoteFileAccessReason.self, forKey: .reason),
                message: try c.decodeIfPresent(String.self, forKey: .message))
        case "commitFiles":
            self = .commitFiles(sessionId: try c.decode(String.self, forKey: .sessionId),
                sha: try c.decode(String.self, forKey: .sha),
                files: try c.decode([RemoteChangedFile].self, forKey: .files),
                truncated: try c.decode(Bool.self, forKey: .truncated))
        case "commitFilesFailed":
            self = .commitFilesFailed(sessionId: try c.decode(String.self, forKey: .sessionId),
                sha: try c.decode(String.self, forKey: .sha),
                reason: try c.decode(RemoteFileAccessReason.self, forKey: .reason),
                message: try c.decodeIfPresent(String.self, forKey: .message))
        case "commitDiffResult":
            self = .commitDiffResult(sessionId: try c.decode(String.self, forKey: .sessionId),
                sha: try c.decode(String.self, forKey: .sha), path: try c.decode(String.self, forKey: .path),
                hunks: try c.decode([RemoteDiffHunk].self, forKey: .hunks),
                truncated: try c.decode(Bool.self, forKey: .truncated),
                metadataNote: try c.decodeIfPresent(String.self, forKey: .metadataNote))
        case "commitDiffFailed":
            self = .commitDiffFailed(sessionId: try c.decode(String.self, forKey: .sessionId),
                sha: try c.decode(String.self, forKey: .sha), path: try c.decode(String.self, forKey: .path),
                reason: try c.decode(RemoteFileAccessReason.self, forKey: .reason),
                message: try c.decodeIfPresent(String.self, forKey: .message))
        case "fileTree":
            self = .fileTree(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decodeIfPresent(String.self, forKey: .path),
                nodes: try c.decode([RemoteFileNode].self, forKey: .nodes),
                truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false)
        case "fileTreeFailed":
            self = .fileTreeFailed(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decodeIfPresent(String.self, forKey: .path),
                reason: try c.decode(RemoteFileAccessReason.self, forKey: .reason),
                message: try c.decodeIfPresent(String.self, forKey: .message))
        case "fileContents":
            self = .fileContents(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                text: try c.decode(String.self, forKey: .text),
                truncated: try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false,
                version: try? c.decodeIfPresent(WorktreeFileVersion.self, forKey: .version) ?? nil)
        case "mentionCandidates":
            self = .mentionCandidates(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                query: try c.decode(String.self, forKey: .query),
                candidates: try c.decode([RemoteMention].self, forKey: .candidates))
        case "referenceSummaries":
            self = .referenceSummaries(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                entries: try c.decode([RemoteReferenceEntry].self, forKey: .entries))
        case "fileUnavailable":
            self = .fileUnavailable(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                reason: try c.decode(RemoteFileAccessReason.self, forKey: .reason),
                byteSize: try c.decodeIfPresent(Int.self, forKey: .byteSize),
                message: try c.decodeIfPresent(String.self, forKey: .message))
        case "transcriptImage":
            self = .transcriptImage(sessionId: try c.decode(String.self, forKey: .sessionId),
                                    path: try c.decode(String.self, forKey: .path),
                                    data: try c.decodeIfPresent(Data.self, forKey: .data))
        case "artifactContents":
            self = .artifactContents(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                version: try c.decode(Int.self, forKey: .version),
                kind: try c.decode(ArtifactKind.self, forKey: .kind),
                data: try c.decode(Data.self, forKey: .data))
        case "artifactUnavailable":
            self = .artifactUnavailable(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                version: try c.decode(Int.self, forKey: .version),
                reason: try c.decode(RemoteArtifactUnavailableReason.self, forKey: .reason),
                byteSize: try c.decodeIfPresent(Int.self, forKey: .byteSize))
        case "toolTerminal":
            self = .toolTerminal(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                terminalId: try c.decode(String.self, forKey: .terminalId),
                text: try c.decode(String.self, forKey: .text),
                truncated: try c.decode(Bool.self, forKey: .truncated),
                exitCode: try c.decodeIfPresent(Int.self, forKey: .exitCode),
                signal: try c.decodeIfPresent(String.self, forKey: .signal),
                retained: try c.decode(Bool.self, forKey: .retained))
        case "nextPromptSuggestion":
            self = .nextPromptSuggestion(sessionId: try c.decode(String.self, forKey: .sessionId),
                                         text: try c.decodeIfPresent(String.self, forKey: .text))
        case "sideQuestionStarted":
            self = .sideQuestionStarted(sessionId: try c.decode(String.self, forKey: .sessionId),
                                        requestId: try c.decode(String.self, forKey: .requestId),
                                        sideSessionId: try c.decode(String.self, forKey: .sideSessionId),
                                        answerStart: try c.decodeIfPresent(Int.self, forKey: .answerStart))
        case "sideQuestionKept":
            self = .sideQuestionKept(sessionId: try c.decode(String.self, forKey: .sessionId),
                                     requestId: try c.decode(String.self, forKey: .requestId),
                                     sideSessionId: try c.decode(String.self, forKey: .sideSessionId))
        case "sideQuestionFailed":
            self = .sideQuestionFailed(sessionId: try c.decode(String.self, forKey: .sessionId),
                                       requestId: try c.decode(String.self, forKey: .requestId),
                                       message: try c.decode(String.self, forKey: .message))
        case "turnCaptions":
            self = .turnCaptions(sessionId: try c.decode(String.self, forKey: .sessionId),
                                 captions: try c.decode([RemoteTurnCaption].self, forKey: .captions))
        case "subagentTranscript":
            self = .subagentTranscript(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                subagentId: try c.decode(String.self, forKey: .subagentId),
                found: try c.decode(Bool.self, forKey: .found),
                state: try c.decodeIfPresent(String.self, forKey: .state),
                messages: try c.decode([RemoteWireMessage].self, forKey: .messages))
        case "fileBytes":
            self = .fileBytes(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                data: try c.decode(Data.self, forKey: .data),
                byteSize: try c.decode(Int.self, forKey: .byteSize))
        case "fileHistory":
            self = .fileHistory(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                entries: try c.decode([HostFileHistoryEntry].self, forKey: .entries),
                truncated: try c.decode(Bool.self, forKey: .truncated))
        case "fileHistoryFailed":
            self = .fileHistoryFailed(
                sessionId: try c.decode(String.self, forKey: .sessionId),
                path: try c.decode(String.self, forKey: .path),
                reason: try c.decode(RemoteFileAccessReason.self, forKey: .reason),
                message: try c.decodeIfPresent(String.self, forKey: .message))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown type \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let protocolVersion, let serverId, let name, let icon, let federationEnabled, let peers, let capabilities, let hostVersion):
            try c.encode("hello", forKey: .type)
            try c.encode(protocolVersion, forKey: .protocolVersion)
            try c.encode(serverId, forKey: .serverId)
            try c.encode(name, forKey: .name)
            try c.encodeIfPresent(icon, forKey: .icon)
            // Older remote web clients use this wire field to reveal the hub UI.
            try c.encode(true, forKey: .hubEnabled)
            try c.encode(federationEnabled, forKey: .federationEnabled)
            if !peers.isEmpty { try c.encode(peers, forKey: .peers) }
            if !capabilities.isEmpty { try c.encode(capabilities, forKey: .capabilities) }
            try c.encodeIfPresent(hostVersion, forKey: .hostVersion)
        case .console(let event):
            try c.encode("console", forKey: .type)
            try c.encode(event, forKey: .console)
        case .device(let event):
            try c.encode("device", forKey: .type)
            try c.encode(event, forKey: .device)
        case .portForward(let event):
            try c.encode("portForward", forKey: .type)
            try c.encode(event, forKey: .portForward)
        case .host(let message):
            try c.encode("host", forKey: .type)
            try c.encode(message, forKey: .host)
        case .peerHost(let message):
            try c.encode("peerHost", forKey: .type)
            try c.encode(message, forKey: .peerHost)
        case .identityProof(let challenge, let publicKey, let signature):
            try c.encode("identityProof", forKey: .type)
            try c.encode(challenge, forKey: .challenge)
            try c.encode(publicKey, forKey: .publicKey)
            try c.encode(signature, forKey: .signature)
        case .sessionList(let s): try c.encode("sessionList", forKey: .type)
        try c.encode(s, forKey: .sessions)
        case .worktreeList(let worktrees):
            try c.encode("worktreeList", forKey: .type)
            try c.encode(worktrees, forKey: .worktrees)
        case .agentList(let agents):
            try c.encode("agentList", forKey: .type)
            try c.encode(agents, forKey: .agents)
        case .projectList(let projects):
            try c.encode("projectList", forKey: .type)
            try c.encode(projects, forKey: .projects)
        case .branchList(let projectId, let branches, let preferredBase):
            try c.encode("branchList", forKey: .type)
            try c.encode(projectId, forKey: .projectId)
            try c.encode(branches, forKey: .branches)
            try c.encode(preferredBase, forKey: .preferredBase)
        case .branchListFailed(let projectId, let message):
            try c.encode("branchListFailed", forKey: .type)
            try c.encode(projectId, forKey: .projectId)
            try c.encode(message, forKey: .message)
        case .worktreeSessionCreated(let session):
            try c.encode("worktreeSessionCreated", forKey: .type)
            try c.encode(session, forKey: .session)
        case .worktreeSessionCreationFailed(let stage, let message, let worktreeId):
            try c.encode("worktreeSessionCreationFailed", forKey: .type)
            try c.encode(stage, forKey: .stage)
            try c.encode(message, forKey: .message)
            try c.encodeIfPresent(worktreeId, forKey: .worktreeId)
        case .worktreeSessionNeedsRepoHookApproval(let hook):
            try c.encode("worktreeSessionNeedsRepoHookApproval", forKey: .type)
            try c.encode(hook, forKey: .hook)
        case .sessionCreated(let session):
            try c.encode("sessionCreated", forKey: .type)
            try c.encode(session, forKey: .session)
        case .createSessionFailed(let message):
            try c.encode("createSessionFailed", forKey: .type)
            try c.encode(message, forKey: .message)
        case .transcriptSnapshot(let id, let st, let cd, let m, let firstIndex, let totalCount, let epoch, let revision, let backgroundWork):
            try c.encode("transcriptSnapshot", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(st, forKey: .streamingState)
            try c.encode(cd, forKey: .canDrive)
            try c.encode(backgroundWork, forKey: .hasCancellableBackgroundWork)
            try c.encode(m, forKey: .messages)
            try c.encode(firstIndex, forKey: .firstIndex)
            try c.encode(totalCount, forKey: .totalCount)
            try c.encode(epoch, forKey: .epoch)
            try c.encode(revision, forKey: .revision)
        case .transcriptDelta(let id, let st, let cd, let u, let epoch, let revision, let backgroundWork):
            try c.encode("transcriptDelta", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(st, forKey: .streamingState)
            try c.encode(cd, forKey: .canDrive)
            try c.encode(backgroundWork, forKey: .hasCancellableBackgroundWork)
            try c.encode(u, forKey: .upserts)
            try c.encode(epoch, forKey: .epoch)
            try c.encode(revision, forKey: .revision)
        case .transcriptPage(let id, let epoch, let firstIndex, let m):
            try c.encode("transcriptPage", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(epoch, forKey: .epoch)
            try c.encode(firstIndex, forKey: .firstIndex)
            try c.encode(m, forKey: .messages)
        case .pong(let requestId):
            try c.encode("pong", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
        case .stopPending(let id):
            try c.encode("stopPending", forKey: .type)
            try c.encode(id, forKey: .sessionId)
        case .permissionRequest(let id, let p):
            try c.encode("permissionRequest", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(p, forKey: .payload)
        case .permissionResolved(let id, let r):
            try c.encode("permissionResolved", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(r, forKey: .requestId)
        case .questionRequest(let id, let p):
            try c.encode("questionRequest", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(p, forKey: .payload)
        case .questionResolved(let id, let r):
            try c.encode("questionResolved", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(r, forKey: .requestId)
        case .planRequest(let id, let payload):
            try c.encode("planRequest", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(payload, forKey: .payload)
        case .planResolved(let id, let requestId):
            try c.encode("planResolved", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(requestId, forKey: .requestId)
        case .elicitationRequest(let id, let payload):
            try c.encode("elicitationRequest", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(payload, forKey: .payload)
        case .elicitationResolved(let id, let requestId):
            try c.encode("elicitationResolved", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(requestId, forKey: .requestId)
        case .sessionClosed(let id): try c.encode("sessionClosed", forKey: .type)
        try c.encode(id, forKey: .sessionId)
        case .promptRejected(let id, let reason): try c.encode("promptRejected", forKey: .type)
        try c.encode(id, forKey: .sessionId)
        try c.encodeIfPresent(reason, forKey: .reason)
        case .visualAidRejected(let s, let v, let r, let requestId):
            try c.encode("visualAidRejected", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(v, forKey: .visualId)
            try c.encode(r, forKey: .reason)
            try c.encodeIfPresent(requestId, forKey: .requestId)
        case .sessionTabActionSucceeded(let s):
            try c.encode("sessionTabActionSucceeded", forKey: .type)
            try c.encode(s, forKey: .sessionId)
        case .sessionTabActionFailed(let s, let message):
            try c.encode("sessionTabActionFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(message, forKey: .message)
        case .sessionConfig(let cfg):
            try c.encode("sessionConfig", forKey: .type)
            try c.encode(cfg.sessionId, forKey: .sessionId)
            try c.encode(cfg.models, forKey: .models)
            try c.encode(cfg.modes, forKey: .modes)
            try c.encodeIfPresent(cfg.currentModel, forKey: .currentModel)
            try c.encodeIfPresent(cfg.currentMode, forKey: .currentMode)
            try c.encode(cfg.autoRunEnabled, forKey: .autoRunEnabled)
            try c.encode(cfg.acceptsImages, forKey: .acceptsImages)
            try c.encodeIfPresent(cfg.chips, forKey: .chips)
            try c.encodeIfPresent(cfg.supportsSteering, forKey: .supportsSteering)
            try c.encodeIfPresent(cfg.availableCommands, forKey: .availableCommands)
            try c.encodeIfPresent(cfg.usage, forKey: .usage)
            try c.encodeIfPresent(cfg.supportsQueueReorder, forKey: .supportsQueueReorder)
            try c.encodeIfPresent(cfg.supportsScheduledPrompts, forKey: .supportsScheduledPrompts)
            try c.encodeIfPresent(cfg.supportsMentions, forKey: .supportsMentions)
            try c.encodeIfPresent(cfg.agentIssue, forKey: .agentIssue)
            try c.encodeIfPresent(cfg.goal, forKey: .goal)
            try c.encodeIfPresent(cfg.codeHost, forKey: .codeHost)
            try c.encodeIfPresent(cfg.mcp, forKey: .mcp)
        case .sessionRenamed(let id, let title):
            try c.encode("sessionRenamed", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(title, forKey: .title)
        case .queueState(let id, let items):
            try c.encode("queueState", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(items, forKey: .items)
        case .queueEditRestored(let id, let itemId, let text):
            try c.encode("queueEditRestored", forKey: .type)
            try c.encode(id, forKey: .sessionId)
            try c.encode(itemId, forKey: .itemId)
            try c.encode(text, forKey: .text)
        case .error(let m, let sessionId): try c.encode("error", forKey: .type)
        try c.encode(m, forKey: .message)
        try c.encodeIfPresent(sessionId, forKey: .sessionId)
        case .changeList(
            let s, let ref, let available, let files, let staged, let unstaged, let commits, let truncated, let commitsTruncated,
            let workingTreeTruncated, let operation, let headSHA
        ):
            try c.encode("changeList", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encodeIfPresent(ref, forKey: .comparisonRef)
            try c.encode(available, forKey: .metricsAvailable)
            try c.encode(files, forKey: .files)
            try c.encode(staged, forKey: .staged)
            try c.encode(unstaged, forKey: .unstaged)
            try c.encode(commits, forKey: .commits)
            try c.encode(truncated, forKey: .truncated)
            try c.encode(commitsTruncated, forKey: .commitsTruncated)
            try c.encodeIfPresent(workingTreeTruncated, forKey: .workingTreeTruncated)
            try c.encodeIfPresent(operation, forKey: .operation)
            try c.encodeIfPresent(headSHA, forKey: .headSHA)
        case .changeListFailed(let s, let reason, let message):
            try c.encode("changeListFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(reason.rawValue, forKey: .reason)
            try c.encodeIfPresent(message, forKey: .message)
        case .fileDiffResult(let s, let path, let stage, let hunks, let truncated, let metadataNote):
            try c.encode("fileDiffResult", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(stage, forKey: .stage)
            try c.encode(hunks, forKey: .hunks)
            try c.encode(truncated, forKey: .truncated)
            try c.encodeIfPresent(metadataNote, forKey: .metadataNote)
        case .fileDiffFailed(let s, let path, let stage, let reason, let message):
            try c.encode("fileDiffFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(stage, forKey: .stage)
            try c.encode(reason.rawValue, forKey: .reason)
            try c.encodeIfPresent(message, forKey: .message)
        case .commitFiles(let s, let sha, let files, let truncated):
            try c.encode("commitFiles", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(sha, forKey: .sha)
            try c.encode(files, forKey: .files)
            try c.encode(truncated, forKey: .truncated)
        case .commitFilesFailed(let s, let sha, let reason, let message):
            try c.encode("commitFilesFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(sha, forKey: .sha)
            try c.encode(reason, forKey: .reason)
            try c.encodeIfPresent(message, forKey: .message)
        case .commitDiffResult(let s, let sha, let path, let hunks, let truncated, let metadataNote):
            try c.encode("commitDiffResult", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(sha, forKey: .sha)
            try c.encode(path, forKey: .path)
            try c.encode(hunks, forKey: .hunks)
            try c.encode(truncated, forKey: .truncated)
            try c.encodeIfPresent(metadataNote, forKey: .metadataNote)
        case .commitDiffFailed(let s, let sha, let path, let reason, let message):
            try c.encode("commitDiffFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(sha, forKey: .sha)
            try c.encode(path, forKey: .path)
            try c.encode(reason, forKey: .reason)
            try c.encodeIfPresent(message, forKey: .message)
        case .fileTree(let s, let path, let nodes, let truncated):
            try c.encode("fileTree", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encodeIfPresent(path, forKey: .path)
            try c.encode(nodes, forKey: .nodes)
            try c.encode(truncated, forKey: .truncated)
        case .fileTreeFailed(let s, let path, let reason, let message):
            try c.encode("fileTreeFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encodeIfPresent(path, forKey: .path)
            try c.encode(reason.rawValue, forKey: .reason)
            try c.encodeIfPresent(message, forKey: .message)
        case .fileContents(let s, let path, let text, let truncated, let version):
            try c.encode("fileContents", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(text, forKey: .text)
            try c.encode(truncated, forKey: .truncated)
            try c.encodeIfPresent(version, forKey: .version)
        case .mentionCandidates(let s, let query, let candidates):
            try c.encode("mentionCandidates", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(query, forKey: .query)
            try c.encode(candidates, forKey: .candidates)
        case .referenceSummaries(let s, let entries):
            try c.encode("referenceSummaries", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(entries, forKey: .entries)
        case .fileUnavailable(let s, let path, let reason, let byteSize, let message):
            try c.encode("fileUnavailable", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(reason.rawValue, forKey: .reason)
            try c.encodeIfPresent(byteSize, forKey: .byteSize)
            try c.encodeIfPresent(message, forKey: .message)
        case .transcriptImage(let s, let path, let data):
            try c.encode("transcriptImage", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(data, forKey: .data)
        case .artifactContents(let s, let path, let version, let kind, let data):
            try c.encode("artifactContents", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(version, forKey: .version)
            try c.encode(kind, forKey: .kind)
            try c.encode(data, forKey: .data)
        case .artifactUnavailable(let s, let path, let version, let reason, let byteSize):
            try c.encode("artifactUnavailable", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(version, forKey: .version)
            try c.encode(reason, forKey: .reason)
            try c.encodeIfPresent(byteSize, forKey: .byteSize)
        case .toolTerminal(let s, let terminalId, let text, let truncated, let exitCode, let signal, let retained):
            try c.encode("toolTerminal", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(terminalId, forKey: .terminalId)
            try c.encode(text, forKey: .text)
            try c.encode(truncated, forKey: .truncated)
            try c.encodeIfPresent(exitCode, forKey: .exitCode)
            try c.encodeIfPresent(signal, forKey: .signal)
            try c.encode(retained, forKey: .retained)
        case .nextPromptSuggestion(let s, let text):
            try c.encode("nextPromptSuggestion", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encodeIfPresent(text, forKey: .text)
        case .sideQuestionStarted(let s, let requestId, let side, let start):
            try c.encode("sideQuestionStarted", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(side, forKey: .sideSessionId)
            try c.encodeIfPresent(start, forKey: .answerStart)
        case .sideQuestionKept(let s, let requestId, let side):
            try c.encode("sideQuestionKept", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(side, forKey: .sideSessionId)
        case .sideQuestionFailed(let s, let requestId, let message):
            try c.encode("sideQuestionFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(message, forKey: .message)
        case .turnCaptions(let s, let captions):
            try c.encode("turnCaptions", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(captions, forKey: .captions)
        case .subagentTranscript(let s, let subagentId, let found, let state, let messages):
            try c.encode("subagentTranscript", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(subagentId, forKey: .subagentId)
            try c.encode(found, forKey: .found)
            try c.encodeIfPresent(state, forKey: .state)
            try c.encode(messages, forKey: .messages)
        case .fileBytes(let s, let path, let data, let byteSize):
            try c.encode("fileBytes", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(data, forKey: .data)
            try c.encode(byteSize, forKey: .byteSize)
        case .fileHistory(let s, let path, let entries, let truncated):
            try c.encode("fileHistory", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(entries, forKey: .entries)
            try c.encode(truncated, forKey: .truncated)
        case .fileHistoryFailed(let s, let path, let reason, let message):
            try c.encode("fileHistoryFailed", forKey: .type)
            try c.encode(s, forKey: .sessionId)
            try c.encode(path, forKey: .path)
            try c.encode(reason.rawValue, forKey: .reason)
            try c.encodeIfPresent(message, forKey: .message)
        }
    }
}

/// The host protocol, served to paired devices as `host` messages.
public enum HostProtocolCapability: Sendable {
    /// Advertised in `hello` by hosts that answer `host` messages speaking
    /// `HostProtocolVersion` 1.
    public static let v1 = "host.v1"
    /// Advertised by hosts that also serve the session requests and events
    /// (`createSession` … `unfollowSession`). Older v1 hosts cannot decode
    /// them and answer nothing matched to the request, so clients gate
    /// session requests on this capability.
    public static let sessionsV1 = "host.sessions.v1"
    /// Hosts that serve `followWorktree` and `unfollowWorktree`.
    public static let worktreesFollowV1 = "host.worktrees.follow.v1"
    /// Hosts that serve `subscribeAccepting`, and send the event kinds a
    /// client accepts beyond those every version 1 client decodes.
    public static let eventsV1 = "host.events.v1"
    /// Hosts that serve `runOutput`.
    public static let runsOutputV1 = "host.runs.output.v1"
    /// Hosts whose `deleteWorktree` and `archiveWorktree` take
    /// `discardUnsavedEdits` and answer typed unsaved-edits and Workspace refusals.
    public static let worktreesLifecycleV1 = "host.worktrees.lifecycle.v1"
    /// Hosts that serve `retryCreateWorktree`, a failed creation's Retry Create.
    public static let worktreesRetryCreateV1 = "host.worktrees.retryCreate.v1"
    /// Hosts that serve `readWorktree`.
    public static let worktreesReadV1 = "host.worktrees.read.v1"
    /// Hosts that serve transcript image files, including paths outside the worktree.
    public static let transcriptImagesV1 = "host.transcriptImages.v1"
    /// Hosts that serve `readArtifact`.
    public static let artifacts = "host.artifacts.v1"
    /// Hosts that serve the `fileBytes` read of `readWorktree`.
    public static let worktreesFileBytesV1 = "host.worktrees.fileBytes.v1"
    /// Hosts whose `fileBytes` read also takes the stash, checkpoint and
    /// range revisions. Only a headless host.
    public static let worktreesFileBytesV2 = "host.worktrees.fileBytes.v2"
    /// Hosts whose `fileBytes` read also takes the pull and merge request
    /// review revisions. Only a headless host.
    public static let worktreesFileBytesV3 = "host.worktrees.fileBytes.v3"
    /// Hosts that serve the `fileHistory` read of `readWorktree`.
    public static let worktreesFileHistoryV1 = "host.worktrees.fileHistory.v1"
    /// Hosts that serve `listRunScripts` and `restartRun`.
    public static let runsScriptsV1 = "host.runs.scripts.v1"
    /// Hosts that serve `renameBranch`.
    public static let worktreesRenameBranchV1 = "host.worktrees.renameBranch.v1"
    /// Hosts that serve `mutateWorktree`, `commitMessageInput` and
    /// `reviewStatus`: only a headless host, whose Mac has no one at it to
    /// do them there.
    public static let worktreesGitV1 = "host.worktrees.git.v1"
    /// Hosts that serve those same verbs to a device paired as the native
    /// phone app, an app host included: the phone is its user.
    public static let worktreesGitPhoneV1 = "host.worktrees.git.phone.v1"
    /// Hosts that serve `HostWorktreeChange.hunk` to the native phone app, an
    /// app host included.
    public static let worktreesHunksPhoneV1 = "host.worktrees.hunks.phone.v1"
    /// Hosts that serve the verbs of `worktreesGitV1`, and
    /// `HostWorktreeChange.hunk`, to a browser paired with full scope, an
    /// app host included.
    public static let worktreesGitBrowserV1 = "host.worktrees.git.browser.v1"
    /// Hosts that answer `sessionRecap` for the user's own phone or a browser
    /// paired with full scope: an app host, whose on-device model writes it.
    public static let sessionsRecapV1 = "host.sessions.recap.v1"
    /// Hosts that serve `writeCommitMessage` to the native phone app, an app
    /// host included. A browser paired with full scope is served the same.
    public static let commitMessageAgentPhoneV1 = "host.commitMessage.agent.phone.v1"
    /// Hosts that serve `shepherdSession`, and list each session's shepherd,
    /// to a device paired as the native phone app, an app host included. A
    /// browser paired with full scope is served the same.
    public static let shepherdsPhoneV1 = "host.shepherds.phone.v1"
    /// Hosts that serve `attention` and `dismissAttention` to a device paired
    /// as the native phone app, an app host included.
    public static let attentionPhoneV1 = "host.attention.phone.v1"
    /// Hosts that serve `listReviews`, `readReview` and `mutateReview` to a
    /// device paired as the native phone app, an app host included.
    public static let reviewsPhoneV1 = "host.reviews.phone.v1"
    /// Hosts that serve `listReviews`, `readReview` and `mutateReview`:
    /// only a headless host.
    public static let reviewsV1 = "host.reviews.v1"
    /// Hosts that serve `listReviews`, `readReview` and `mutateReview`, and
    /// with `reviewsAgentPhoneV1` also `reviewAgentTargets` and
    /// `sendReviewToAgent`, to a browser paired with full scope, an app host
    /// included.
    public static let reviewsBrowserV1 = "host.reviews.browser.v1"
    /// Hosts that serve `reviewStatus` to a browser paired with full scope,
    /// an app host included.
    public static let reviewStatusBrowserV1 = "host.reviewStatus.browser.v1"
    /// Hosts that serve `readProviderReview`, `mutateReviewThread` and
    /// `publishReview` to a browser paired with full scope, an app host
    /// included.
    public static let reviewsProviderBrowserV1 = "host.reviews.provider.browser.v1"
    /// Hosts that serve `readProviderReview`, `mutateReviewThread` and
    /// `publishReview` to a device paired as the native phone app, an app
    /// host included.
    public static let reviewsProviderPhoneV1 = "host.reviews.provider.phone.v1"
    /// Hosts that serve `reviewAgentTargets` and `sendReviewToAgent` to a
    /// device paired as the native phone app: only an app host, whose agent
    /// chats the review goes to.
    public static let reviewsAgentPhoneV1 = "host.reviews.agent.phone.v1"
    /// Hosts whose `mentionCandidates` list the project's symbols for a
    /// plain query: only an app host, which links the grammars to parse them.
    /// Viewers offer a Symbols scope only with it.
    public static let mentionsSymbolsV1 = "host.mentions.symbols.v1"
    /// Hosts whose session list describes a Workspace checkout session's
    /// checkout and member worktrees, and that answer `readWorktree` for those
    /// members from a device paired as the native phone app. The list block
    /// goes to every client; the phone reads it only when this is advertised.
    public static let workspacesPhoneV1 = "host.workspaces.phone.v1"
    /// Hosts that serve `readProviderReview`, `openProviderReview`,
    /// `mutateReviewThread` and `publishReview`: only a headless host.
    public static let reviewsProviderV1 = "host.reviews.provider.v1"
    /// Hosts that serve `openCommitReview`, Review Commit… for a peer: only
    /// a headless host.
    public static let reviewsCommitV1 = "host.reviews.commit.v1"
    /// Hosts that serve `openReviewRequestDiff`, the Create PR editor's
    /// Review Branch Diff for a peer: only a headless host.
    public static let reviewsReviewRequestDiffV1 = "host.reviews.reviewRequestDiff.v1"
    /// Hosts that serve `listStashes`, `stashFiles`, `stashDiff` and the
    /// stash changes of `mutateWorktree`: only a headless host.
    public static let worktreesStashV1 = "host.worktrees.stash.v1"
    /// Hosts that serve `upstreamStatus`, which a peer's main worktree row
    /// shows as its ahead and behind counts. Only a headless host.
    public static let worktreesUpstreamV1 = "host.worktrees.upstream.v1"
    /// Hosts that serve `submitPrompt`, which answers once the host has
    /// taken a prompt rather than when its turn ends: a peer's Agents tab
    /// sends follow-ups with it.
    public static let sessionsSubmitV1 = "host.sessions.submit.v1"
    /// Hosts that list the files git ignores or excludes when a file listing
    /// asks for them (`includeIgnored`), marking each with its visibility, as
    /// the local Files tab shows them with "Show ignored or excluded files".
    public static let filesIgnoredV1 = "host.files.ignored.v1"
    /// Hosts that serve `searchFiles` and `searchContent`, which a peer's
    /// search dialog asks of the worktree it shows.
    public static let worktreesSearchV1 = "host.worktrees.search.v1"
    /// Changes, diffs and files compared against a base branch the client
    /// names (`base`), as the local Changes tab's base picker does.
    public static let changesBaseV1 = "host.changes.base.v1"
    /// Hosts that serve a worktree's Artifacts tab: `artifactRail` and
    /// `publishArtifact`.
    public static let worktreesArtifactsV1 = "host.worktrees.artifacts.v1"
    /// Hosts that serve `artifactVersion`: a published artifact's past
    /// Versions.
    public static let worktreesArtifactVersionsV1 = "host.worktrees.artifacts.versions.v1"
    /// Hosts that list a worktree's Kept artifacts of other owners, read
    /// their Versions and serve `removeKeptArtifact`.
    public static let worktreesArtifactsKeptV1 = "host.worktrees.artifacts.kept.v1"
    /// Hosts that serve `changeArtifact`: Keep, Unkeep and Delete in a
    /// worktree's Artifacts tab.
    public static let worktreesArtifactsEditV1 = "host.worktrees.artifacts.edit.v1"
    /// Hosts that serve `olderCommits`, the Commits section's "Load older"
    /// pages, and date their change list's commits.
    public static let worktreesHistoryV1 = "host.worktrees.history.v1"
    /// Hosts that serve the Create PR editor (`reviewRequestDraft`,
    /// `createReviewRequest`), through their own code host login.
    public static let worktreesReviewCreateV1 = "host.worktrees.reviewCreate.v1"
    /// Hosts that serve the commit editor's Commit & push, `publishCommit`.
    /// Only a headless host.
    public static let worktreesCommitPublishV1 = "host.worktrees.commitPublish.v1"
    /// Hosts that serve `writeReviewRequestMessage`: the Create PR editor's
    /// Generate, run by the host's own AI tool.
    public static let worktreesReviewCreateMessageV1 = "host.worktrees.reviewCreate.message.v1"
    /// Hosts that serve the review drawer's Merge and "Rerun failed checks"
    /// (`mergeReviewRequest`, `rerunFailedChecks`), through their own code host login.
    public static let worktreesReviewActionsV1 = "host.worktrees.reviewActions.v1"
    /// Hosts that serve the operation and conflict changes of
    /// `mutateWorktree`: continue, skip, abort, use ours, use theirs, keep
    /// deleted and mark resolved. Only a headless host.
    public static let worktreesOperationsV1 = "host.worktrees.operations.v1"
    /// Hosts that serve the merge editor's `conflictedFile` and
    /// `resolveConflict`. Only a headless host.
    public static let worktreesMergeEditorV1 = "host.worktrees.mergeEditor.v1"
    /// Hosts that serve the merge editor's `proposeConflictResolution`.
    /// Only a headless host.
    public static let worktreesMergeEditorAgentV1 = "host.worktrees.mergeEditor.agent.v1"
    /// Hosts that serve the Conflicts list's Resolve all with agent,
    /// `resolveAllConflicts` and `cancelResolveAllConflicts`. Only a headless host.
    public static let worktreesResolveAllV1 = "host.worktrees.resolveAll.v1"
    /// Hosts that serve `commitDetails` and the `editCommit` change of
    /// `mutateWorktree`. Only a headless host.
    public static let worktreesCommitEditV1 = "host.worktrees.commitEdit.v1"
    /// Hosts that serve `listCheckpoints`, `checkpointManifest`,
    /// `checkpointDiff`, `checkpointRestorePreview` and the checkpoint changes
    /// of `mutateWorktree`. Only a headless host.
    public static let worktreesCheckpointsV1 = "host.worktrees.checkpoints.v1"
    /// Hosts that report an interrupted checkpoint restore in `listCheckpoints`
    /// and serve the `recoverCheckpointRestore` change. Only a headless host.
    public static let worktreesCheckpointRecoveryV1 = "host.worktrees.checkpointRecovery.v1"
    /// Hosts that serve `writeFile`, `createFolder`, `followFile` and `unfollowFile`, and send the
    /// `fileChanged` event. Only a headless host.
    public static let worktreesFilesV1 = "host.worktrees.files.v1"
    /// Hosts that serve `moveFile`, Rename File for an open file. Only a
    /// headless host.
    public static let worktreesFilesMoveV1 = "host.worktrees.files.move.v1"
    /// Hosts that serve the merge and rebase changes of `mutateWorktree`.
    /// Only a headless host.
    public static let worktreesIntegrateV1 = "host.worktrees.integrate.v1"
    /// Hosts that serve the hunk change of `mutateWorktree`. Only a headless host.
    public static let worktreesHunksV1 = "host.worktrees.hunks.v1"
    /// Hosts whose `createWorktreeSession` takes `repoHook`, answering
    /// `worktreeSessionNeedsRepoHookApproval` for a hook the client's user
    /// must approve first.
    public static let repoHooksApprovalV1 = "host.repoHooks.approval.v1"
    /// Hosts whose `createWorktreeSession` takes an empty branch: the
    /// worktree starts on a temporary name and its first prompt names the
    /// branch. Only a Mac, which runs the naming.
    public static let worktreesAutoBranchNameV1 = "host.worktrees.autoBranchName.v1"
    /// Hosts that serve `suggestNextPrompt`. Only a Mac, which runs the
    /// suggestions.
    public static let sessionsNextPromptV1 = "host.sessions.nextPrompt.v1"
    /// Hosts that serve `delegation`, and send `delegationOutboxChanged`.
    public static let delegationV1 = "host.delegation.v1"
    /// Delegation over a link the other side opened. A headless host offers it
    /// in `hello`, meaning it may send `delegation` requests back as
    /// `RemoteServerMessage.peerHost`. A Mac acknowledges it in `helloAck` when
    /// it serves them on that link, and then serves `v1`, `eventsV1` and
    /// `delegationV1` there too: it never sends that host a `hello` to say so.
    public static let delegationReverseV1 = "host.delegation.reverse.v1"
    /// Advertised by a headless host that can upgrade itself, through
    /// Homebrew or from the Linux tarball's latest release: it serves `updateHost`.
    public static let updateV1 = "host.update.v1"
    /// Hosts that serve `shepherdSession`.
    public static let shepherdsV1 = "host.shepherds.v1"
    /// Hosts that take a pull request shepherd's switches in `shepherdSession`
    /// and send them, with its phase line, in `HostSessionShepherd`.
    public static let shepherdsTogglesV1 = "host.shepherds.toggles.v1"
    /// Hosts that list a session shipping several pull requests in
    /// `HostSessionShepherd.ships`, and take `shepherdSession`'s `requestNumber`.
    public static let shepherdsShipsV1 = "host.shepherds.ships.v1"
    /// Hosts that serve `setProjectGGMode` and list each project's `ggMode`.
    public static let projectsGGModeV1 = "host.projects.ggMode.v1"
    /// Hosts that serve `setWorktreeGGMode` and list each project's
    /// `ggWorktreeModes`: only a headless host.
    public static let worktreesGGModeV1 = "host.worktrees.ggMode.v1"
    /// Hosts that serve `ggStack`.
    public static let worktreesGGStackV1 = "host.worktrees.ggStack.v1"
    /// Hosts that serve `ggStackAction`.
    public static let worktreesGGStackActionsV1 = "host.worktrees.ggStackActions.v1"
    /// Hosts whose `ggStackAction` amends and absorbs staged changes.
    public static let worktreesGGStackStagedV1 = "host.worktrees.ggStackStaged.v1"
    /// Hosts that serve `ggStackLand` and `ggStackReorder`.
    public static let worktreesGGStackLandV1 = "host.worktrees.ggStackLand.v1"
}

/// Opening and closing host tabs from a peer. Older hosts drop unknown client
/// messages silently, so clients gate the controls on this capability.
public enum PeerAdapterInstallCapability: Sendable {
    /// Advertised in `hello` by hosts that serve `installAdapter`.
    public static let v1 = "peerAdapterInstall.v1"
}

public enum PeerToolTerminalCapability: Sendable {
    /// Advertised in `hello` by hosts that serve `readToolTerminal`. Older
    /// hosts cannot decode it, so clients check this before sending.
    public static let v1 = "peerToolTerminal.v1"
}

public enum PeerSubagentCapability: Sendable {
    /// Advertised in `hello` by hosts that serve `readSubagent`. Older hosts
    /// cannot decode it, so clients check this before sending.
    public static let v1 = "peerSubagent.v1"
}

public enum PeerSideQuestionCapability: Sendable {
    /// Advertised in `hello` by hosts that serve `askSideQuestion`,
    /// `dismissSideQuestion` and `keepSideQuestion`.
    public static let v1 = "peerSideQuestion.v1"

    /// The question of a `/btw` draft, as the Mac's composer reads it; nil
    /// for any other text. An empty question is still a `/btw`.
    public static func question(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/btw"), trimmed.dropFirst(4).first?.isWhitespace ?? true else { return nil }
        return trimmed.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum PeerSessionTabsCapability: Sendable {
    /// Advertised in `hello` by hosts that serve `openSessionTab` and `closeSessionTab`.
    public static let v1 = "peerSessionTabs.v1"
}
