import Crypto
import Foundation

/// One transcript message as sent to the web client. `text` carries the
/// human-visible body for simple kinds; `json` carries a structured blob
/// for tool calls / file edits / plans the web client renders specially.
public struct RemoteWireMessage: Codable, Equatable, Sendable {
    public let stableId: String
    public let kind: String          // "user" | "agent" | "thought" | "toolCall" | "fileEdit" | "plan" | "planDocument" | "visualAid" | "systemNotice" | "failureIncident" | "questionAnswer" | "outcomeCard"
    public let text: String?
    public let json: String?         // JSON string for structured kinds; nil otherwise
    public let index: Int            // transcript position; the client orders and windows by this
    public var isHidden: Bool? = nil
    /// A user row's automatic checkpoint; the key is left out when nil.
    public var checkpointId: String? = nil
    /// A user row's attached images, in the order of its `🖼` lines. Viewers
    /// read their bytes with `readTranscriptImage`; the key is left out when nil.
    public var images: [Image]? = nil
    /// A user row Alas injected (Ship, a shepherd, review feedback): its
    /// `ACPPromptCard` as JSON, shown in place of `text`, which stays the
    /// instruction the agent got. The key is left out when nil.
    public var card: String? = nil
    /// `"commentary"` on an agent row the agent marked as commentary; the key is left out otherwise.
    public var phase: String? = nil
    /// When the row was created, in epoch milliseconds; the key is left out when unknown.
    public var createdAt: Int64? = nil
    /// A visible tool call's facts for the activity fold; the key is left out on other rows.
    public var fold: Fold? = nil
    /// A subagent's row: the child it stands for, read with `readSubagent`.
    /// The key is left out on other rows.
    public var subagent: Subagent? = nil
    /// A user row's mentions, in the order of its `📎` lines; a viewer that
    /// shows them drops those lines. The key is left out when nil.
    public var mentions: [RemoteUserMention]? = nil
    /// Where a user row's collapsed pastes sit in `text`, in UTF-16 units.
    /// The key is left out when nil.
    public var pastedSpans: [ACPPastedTextSpan]? = nil

    public struct Subagent: Codable, Equatable, Sendable {
        public let id: String
        public let name: String?
        public let task: String?
        /// An `ACPSubagentState` raw value, such as "running" or "completed";
        /// a client treats one it does not know as still running.
        public let state: String
        public let lastError: String?

        public init(id: String, name: String?, task: String?, state: String, lastError: String?) {
            self.id = id
            self.name = name
            self.task = task
            self.state = state
            self.lastError = lastError
        }
    }

    public struct Fold: Codable, Equatable, Sendable {
        /// Whether the call may join a run of quiet tool calls.
        public let joins: Bool
        /// An `ACPToolCallGroupSummary.Verb` raw value.
        public let verb: String

        public init(joins: Bool, verb: String) {
            self.joins = joins
            self.verb = verb
        }
    }

    public struct Image: Codable, Equatable, Sendable {
        public let uri: String
        public let name: String?

        public init(uri: String, name: String?) {
            self.uri = uri
            self.name = name
        }
    }

    public init(
        stableId: String, kind: String, text: String?, json: String?, index: Int, isHidden: Bool? = nil,
        checkpointId: String? = nil, images: [Image]? = nil, card: String? = nil,
        phase: String? = nil, createdAt: Int64? = nil, fold: Fold? = nil, subagent: Subagent? = nil,
        mentions: [RemoteUserMention]? = nil, pastedSpans: [ACPPastedTextSpan]? = nil
    ) {
        self.stableId = stableId
        self.kind = kind
        self.text = text
        self.json = json
        self.index = index
        self.isHidden = isHidden
        self.checkpointId = checkpointId
        self.images = images
        self.card = card
        self.phase = phase
        self.createdAt = createdAt
        self.fold = fold
        self.subagent = subagent
        self.mentions = mentions
        self.pastedSpans = pastedSpans
    }
}

/// A visual aid as the phone receives it in `RemoteWireMessage.json`. The
/// answer timestamp stays on the Mac; the phone needs only what it shows.
public struct RemoteVisualAid: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public let id: String
        public let label: String

        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    public struct Question: Codable, Equatable, Sendable {
        public let prompt: String
        public let options: [Option]
        public let allowMultiple: Bool

        public init(prompt: String, options: [Option], allowMultiple: Bool) {
            self.prompt = prompt
            self.options = options
            self.allowMultiple = allowMultiple
        }
    }

    public struct Answer: Codable, Equatable, Sendable {
        public let kind: String
        public let selectedOptionIds: [String]?
        public let note: String?

        public init(kind: String, selectedOptionIds: [String]?, note: String?) {
            self.kind = kind
            self.selectedOptionIds = selectedOptionIds
            self.note = note
        }
    }

    public let id: String
    public let title: String
    public let html: String
    public let question: Question?
    public let answer: Answer?
    /// `"embedded"` or `"card"`, from `ACPVisualAid.Presentation`.
    public let presentation: String

    public init(id: String, title: String, html: String, question: Question?, answer: Answer?, presentation: String) {
        self.id = id
        self.title = title
        self.html = html
        self.question = question
        self.answer = answer
        self.presentation = presentation
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, html, question, answer, presentation
    }

    /// A row from a Mac that predates `presentation` reads as a card.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        html = try c.decode(String.self, forKey: .html)
        question = try c.decodeIfPresent(Question.self, forKey: .question)
        answer = try c.decodeIfPresent(Answer.self, forKey: .answer)
        presentation = try c.decodeIfPresent(String.self, forKey: .presentation) ?? "card"
    }
}

/// The caption of the turn changes card under the answer at transcript `index`, written by the host's
/// local model. A client shows it on the card it draws there.
public struct RemoteTurnCaption: Codable, Equatable, Sendable {
    public let index: Int
    public let caption: String

    public init(index: Int, caption: String) {
        self.index = index
        self.caption = caption
    }
}

/// One queued prompt as sent to the web client. Deliberately carries an image
/// COUNT, never image bytes or URIs — the web client has no authenticated way
/// to fetch attachment data, and a queued bubble only needs to say "there are
/// images here" to render its placeholder. `resourceCount` mirrors the same
/// idea for `.resourceLink`/`.resource` blocks (file mentions): the browser
/// never receives the underlying URI, only a count to render as a chip.
public struct RemoteQueuedPrompt: Codable, Equatable, Sendable {
    public let id: String          // QueuedPrompt.id, uuidString
    public let text: String        // .text blocks, joined
    public let imageCount: Int
    public let resourceCount: Int
    public let status: String      // "pending" | "sending"
    public let lastError: String?
    public let scheduledAt: Double? // Unix milliseconds for JavaScript Date
    public var canRemove: Bool? = nil // Absent from older peers, which allow generic queue actions.

    public init(id: String, text: String, imageCount: Int, resourceCount: Int, status: String, lastError: String?, scheduledAt: Double?, canRemove: Bool? = nil) {
        self.id = id
        self.text = text
        self.imageCount = imageCount
        self.resourceCount = resourceCount
        self.status = status
        self.lastError = lastError
        self.scheduledAt = scheduledAt
        self.canRemove = canRemove
    }
}

public struct RemoteWorktreeOption: Codable, Equatable, Sendable {
    public let id: String
    public let projectName: String
    public let worktreeName: String
    public let branch: String
    public let path: String
    public let metricsAvailable: Bool
    public let comparisonRef: String?
    public let commitCount: Int
    public let changedFileCount: Int
    public let addedLines: Int
    public let deletedLines: Int
    public let conflictCount: Int
    /// The peer's project id. Older peers omit it; clients then match by
    /// `projectName`.
    public var projectId: String? = nil
    /// The local project `projectId` is listed under, as in `RemoteWorktreeSummary`.
    public var linkedProjectId: String? = nil

    public init(id: String, projectName: String, worktreeName: String, branch: String, path: String, metricsAvailable: Bool, comparisonRef: String?, commitCount: Int, changedFileCount: Int, addedLines: Int, deletedLines: Int, conflictCount: Int, projectId: String? = nil, linkedProjectId: String? = nil) {
        self.id = id
        self.projectName = projectName
        self.worktreeName = worktreeName
        self.branch = branch
        self.path = path
        self.metricsAvailable = metricsAvailable
        self.comparisonRef = comparisonRef
        self.commitCount = commitCount
        self.changedFileCount = changedFileCount
        self.addedLines = addedLines
        self.deletedLines = deletedLines
        self.conflictCount = conflictCount
        self.projectId = projectId
        self.linkedProjectId = linkedProjectId
    }
}

/// A model an agent advertised on the sending Mac, remembered across
/// sessions. A hint for pickers, not a contract.
public struct RemoteModelOption: Codable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A thinking level an agent advertised on the sending Mac, remembered
/// across sessions. A hint for pickers, not a contract.
public struct RemoteEffortOption: Codable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct RemoteAgentOption: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let isDefault: Bool
    /// Nil when the sending Mac has never seen this agent's models, or is
    /// older than this field.
    public var models: [RemoteModelOption]? = nil
    /// Nil when the sending Mac has never seen this agent's thinking levels,
    /// cannot set them before a session exists, or is older than this field.
    public var efforts: [RemoteEffortOption]? = nil
    /// Projects whose host cannot launch this agent, such as SSH projects
    /// for an agent installed only on the sending Mac. Nil when it runs
    /// everywhere, or the sending Mac is older than this field.
    public var unavailableProjectIds: [String]? = nil

    /// Whether pickers should offer this agent for `projectId`; nil means
    /// the project is not known yet.
    public func isAvailable(inProjectId projectId: String?) -> Bool {
        guard let projectId else { return true }
        return unavailableProjectIds?.contains(projectId) != true
    }

    public init(id: String, name: String, isDefault: Bool, models: [RemoteModelOption]? = nil, efforts: [RemoteEffortOption]? = nil, unavailableProjectIds: [String]? = nil) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
        self.models = models
        self.efforts = efforts
        self.unavailableProjectIds = unavailableProjectIds
    }
}

public struct RemoteProjectOption: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// The local project this Machine checkout is listed under; clients fold
    /// it there. Nil for a project of its own, and from older hosts.
    public var linkedProjectId: String? = nil

    /// Nil on hosts that do not advertise their naming settings.
    public let branchNaming: RemoteWorktreeBranchNaming?

    public init(id: String, name: String, linkedProjectId: String? = nil, branchNaming: RemoteWorktreeBranchNaming? = nil) {
        self.id = id
        self.name = name
        self.linkedProjectId = linkedProjectId
        self.branchNaming = branchNaming
    }
}

public enum RemoteWorktreeSessionCreationStage: String, Codable, Equatable, Sendable {
    case worktree
    case session
}

public enum RemoteBranchListResult: Equatable, Sendable {
    case success(branches: [String], preferredBase: String)
    case failure(String)
}

public enum RemoteCreateWorktreeSessionResult: Equatable, Sendable {
    case success(RemoteSessionSummary)
    case failure(
        stage: RemoteWorktreeSessionCreationStage,
        message: String,
        worktreeId: String?
    )
    /// Nothing was created: the client's user must approve `hook` first.
    case needsRepoHookApproval(PeerRepoHook)
}

public enum RemoteCreateSessionResult: Equatable, Sendable {
    case success(RemoteSessionSummary)
    case failure(String)
}

public enum RemoteSessionTabActionResult: Equatable, Sendable {
    case success
    case failure(String)
}

/// What a peer's sidebar badge popover shows about a live session. Captured
/// when the session list is built, so the preview is a snapshot as of the last
/// state change, never per token.
public struct RemoteSessionDetail: Codable, Equatable, Sendable {
    public enum PreviewKind: String, Codable, Sendable { case permission, reply }

    public var model: String?
    public var contextPercent: Int?
    public var planCompleted: Int?
    public var planTotal: Int?
    public var planStep: String?
    /// At most 200 characters.
    public var preview: String?
    public var previewKind: PreviewKind?

    public init(
        model: String? = nil, contextPercent: Int? = nil, planCompleted: Int? = nil, planTotal: Int? = nil,
        planStep: String? = nil, preview: String? = nil, previewKind: PreviewKind? = nil
    ) {
        self.model = model
        self.contextPercent = contextPercent
        self.planCompleted = planCompleted
        self.planTotal = planTotal
        self.planStep = planStep
        self.preview = preview
        self.previewKind = previewKind
    }

    private enum CodingKeys: String, CodingKey {
        case model, contextPercent, planCompleted, planTotal, planStep, preview, previewKind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            model: try c.decodeIfPresent(String.self, forKey: .model),
            contextPercent: try c.decodeIfPresent(Int.self, forKey: .contextPercent),
            planCompleted: try c.decodeIfPresent(Int.self, forKey: .planCompleted),
            planTotal: try c.decodeIfPresent(Int.self, forKey: .planTotal),
            planStep: try c.decodeIfPresent(String.self, forKey: .planStep),
            preview: try c.decodeIfPresent(String.self, forKey: .preview),
            // A kind from a newer host is dropped, not a decode failure.
            previewKind: (try c.decodeIfPresent(String.self, forKey: .previewKind)).flatMap(PreviewKind.init(rawValue:))
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(contextPercent, forKey: .contextPercent)
        try c.encodeIfPresent(planCompleted, forKey: .planCompleted)
        try c.encodeIfPresent(planTotal, forKey: .planTotal)
        try c.encodeIfPresent(planStep, forKey: .planStep)
        try c.encodeIfPresent(preview, forKey: .preview)
        try c.encodeIfPresent(previewKind, forKey: .previewKind)
    }
}

public struct RemoteSessionSummary: Equatable, Sendable {
    public let id: String
    public let title: String
    public let agentId: String
    public let status: String       // "idle" | "streaming" | "awaitingPermission" | "awaitingInput"
    public let canDrive: Bool       // this remote-host instance currently holds the writer lease
    public let isActive: Bool       // still backed by an open Alas tab
    /// The tab's position in its worktree's tab strip on the host. Nil for
    /// history sessions and from hosts that predate tab ordering.
    public let tabIndex: Int?
    public let projectId: String?
    public let worktreeId: String?
    public let updatedAt: Int64
    public let worktree: RemoteWorktreeSummary?
    /// Set only on rows a gateway forwards from a peer: the peer's `serverId`
    /// and display name, so a client can group by Mac. Nil means the row is
    /// local to the Mac that sent it, exactly as before federation.
    public let serverId: String?
    public let serverName: String?
    /// The session that delegated this one, in the same id space as `id`.
    public let parentSessionId: String?
    /// Live-session detail for badge popovers. Nil for sessions without a
    /// runner and from hosts that predate it.
    public let detail: RemoteSessionDetail?
    /// The Workspace checkout the session works in. Nil for a worktree's
    /// session and from hosts that predate it.
    public let checkout: RemoteSessionCheckout?

    public init(
        id: String,
        title: String,
        agentId: String,
        status: String,
        canDrive: Bool,
        isActive: Bool = true,
        tabIndex: Int? = nil,
        projectId: String? = nil,
        worktreeId: String? = nil,
        updatedAt: Int64 = 0,
        worktree: RemoteWorktreeSummary? = nil,
        serverId: String? = nil,
        serverName: String? = nil,
        parentSessionId: String? = nil,
        detail: RemoteSessionDetail? = nil,
        checkout: RemoteSessionCheckout? = nil
    ) {
        self.id = id
        self.title = title
        self.agentId = agentId
        self.status = status
        self.canDrive = canDrive
        self.isActive = isActive
        self.tabIndex = tabIndex
        self.projectId = projectId
        self.worktreeId = worktreeId
        self.updatedAt = updatedAt
        self.worktree = worktree
        self.serverId = serverId
        self.serverName = serverName
        self.parentSessionId = parentSessionId
        self.detail = detail
        self.checkout = checkout
    }
}

extension RemoteSessionSummary: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, title, agentId, status, canDrive, isActive, tabIndex, projectId, worktreeId, updatedAt, worktree
        case serverId, serverName, parentSessionId, detail, checkout
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            title: try c.decode(String.self, forKey: .title),
            agentId: try c.decode(String.self, forKey: .agentId),
            status: try c.decode(String.self, forKey: .status),
            canDrive: try c.decode(Bool.self, forKey: .canDrive),
            isActive: try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? true,
            tabIndex: try c.decodeIfPresent(Int.self, forKey: .tabIndex),
            projectId: try c.decodeIfPresent(String.self, forKey: .projectId),
            worktreeId: try c.decodeIfPresent(String.self, forKey: .worktreeId),
            updatedAt: try c.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0,
            worktree: try c.decodeIfPresent(RemoteWorktreeSummary.self, forKey: .worktree),
            serverId: try c.decodeIfPresent(String.self, forKey: .serverId),
            serverName: try c.decodeIfPresent(String.self, forKey: .serverName),
            parentSessionId: try c.decodeIfPresent(String.self, forKey: .parentSessionId),
            detail: try c.decodeIfPresent(RemoteSessionDetail.self, forKey: .detail),
            checkout: try c.decodeIfPresent(RemoteSessionCheckout.self, forKey: .checkout)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(agentId, forKey: .agentId)
        try c.encode(status, forKey: .status)
        try c.encode(canDrive, forKey: .canDrive)
        try c.encode(isActive, forKey: .isActive)
        try c.encodeIfPresent(tabIndex, forKey: .tabIndex)
        try c.encodeIfPresent(projectId, forKey: .projectId)
        try c.encodeIfPresent(worktreeId, forKey: .worktreeId)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(worktree, forKey: .worktree)
        try c.encodeIfPresent(serverId, forKey: .serverId)
        try c.encodeIfPresent(serverName, forKey: .serverName)
        try c.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        try c.encodeIfPresent(detail, forKey: .detail)
        try c.encodeIfPresent(checkout, forKey: .checkout)
    }
}

/// A permission request surfaced to the client.
public struct RemotePermissionPayload: Codable, Equatable, Sendable {
    public let requestId: Int
    public let toolName: String
    public let options: [RemotePermissionOption]
    /// `_meta.permission.title` (see `ACPPermissionPresentation`). Absent
    /// for adapters without the extension — the client falls back to the
    /// generic "Allow “<toolName>”?" prompt.
    public let title: String?
    /// `_meta.permission.description` — reason line under the prompt.
    public let reason: String?
    /// `_meta.permission.defaultToNo` — the client should give the reject
    /// option default-button styling instead of the allow option.
    public let defaultToNo: Bool
    /// `_meta.claudeCode.mcpServer.name` for `mcp__*` calls.
    public let mcpServerName: String?
    /// First text block from the permission's `toolCall.content`, commonly
    /// the command that is awaiting approval.
    public let commandSummary: String?
    /// The ACP tool call this permission is for. Unlike `requestId`, which each
    /// follow renumbers, it stays the same for one request and differs between
    /// two requests for the same command. Absent from older hosts.
    public let toolCallId: String?

    public init(
        requestId: Int, toolName: String, options: [RemotePermissionOption],
        title: String? = nil, reason: String? = nil, defaultToNo: Bool = false,
        mcpServerName: String? = nil, commandSummary: String? = nil, toolCallId: String? = nil
    ) {
        self.requestId = requestId
        self.toolName = toolName
        self.options = options
        self.title = title
        self.reason = reason
        self.defaultToNo = defaultToNo
        self.mcpServerName = mcpServerName
        self.commandSummary = commandSummary
        self.toolCallId = toolCallId
    }

    private enum CodingKeys: String, CodingKey {
        case requestId, toolName, options, title, reason, defaultToNo, mcpServerName, commandSummary, toolCallId
    }

    // `RemotePeerConnection` decodes this from other Alas instances, which
    // can run an older protocol version that predates defaultToNo entirely
    // — RemoteProtocolVersion treats additive fields like this one as
    // version-compatible, so a missing key must decode to `false`, not
    // fail the whole payload the way synthesized Decodable would for a
    // non-optional Bool.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(Int.self, forKey: .requestId)
        toolName = try c.decode(String.self, forKey: .toolName)
        options = try c.decode([RemotePermissionOption].self, forKey: .options)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        defaultToNo = try c.decodeIfPresent(Bool.self, forKey: .defaultToNo) ?? false
        mcpServerName = try c.decodeIfPresent(String.self, forKey: .mcpServerName)
        commandSummary = try c.decodeIfPresent(String.self, forKey: .commandSummary)
        toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
    }
}

public struct RemotePermissionOption: Codable, Equatable, Sendable {
    public let optionId: String
    public let name: String
    public let kind: String
    /// `_meta.permission.description` for this option.
    public let description: String?

    public init(optionId: String, name: String, kind: String, description: String? = nil) {
        self.optionId = optionId
        self.name = name
        self.kind = kind
        self.description = description
    }
}

/// A question option as sent to the client.
public struct RemoteQuestionOption: Codable, Equatable, Sendable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

/// A single question surfaced to the client.
public struct RemoteQuestion: Codable, Equatable, Sendable {
    public let id: String
    public let prompt: String
    public let options: [RemoteQuestionOption]
    public let allowMultiple: Bool

    public init(id: String, prompt: String, options: [RemoteQuestionOption], allowMultiple: Bool) {
        self.id = id
        self.prompt = prompt
        self.options = options
        self.allowMultiple = allowMultiple
    }
}

/// A question request (one or more questions) surfaced to the client.
public struct RemoteQuestionPayload: Codable, Equatable, Sendable {
    public let requestId: Int
    public let title: String?
    public let questions: [RemoteQuestion]

    public init(requestId: Int, title: String?, questions: [RemoteQuestion]) {
        self.requestId = requestId
        self.title = title
        self.questions = questions
    }
}

/// The client's answer to one question.
public struct RemoteQuestionAnswer: Codable, Equatable, Sendable {
    public let questionId: String
    public let selectedOptionIds: [String]

    public init(questionId: String, selectedOptionIds: [String]) {
        self.questionId = questionId
        self.selectedOptionIds = selectedOptionIds
    }
}

public struct RemotePlanTodo: Codable, Equatable, Sendable {
    public let id: String
    public let content: String
    public let status: String

    public init(id: String, content: String, status: String) {
        self.id = id
        self.content = content
        self.status = status
    }
}

public struct RemotePlanPhase: Codable, Equatable, Sendable {
    public let name: String
    public let todos: [RemotePlanTodo]

    public init(name: String, todos: [RemotePlanTodo]) {
        self.name = name
        self.todos = todos
    }
}

public struct RemotePlanPayload: Codable, Equatable, Sendable {
    public let requestId: JSONRPCID
    public let toolCallId: String
    public let name: String
    public let overview: String
    public let plan: String
    public let todos: [RemotePlanTodo]
    public let isProject: Bool
    public let phases: [RemotePlanPhase]

    public init(requestId: JSONRPCID, toolCallId: String, name: String, overview: String, plan: String, todos: [RemotePlanTodo], isProject: Bool, phases: [RemotePlanPhase]) {
        self.requestId = requestId
        self.toolCallId = toolCallId
        self.name = name
        self.overview = overview
        self.plan = plan
        self.todos = todos
        self.isProject = isProject
        self.phases = phases
    }
}

public struct RemoteElicitationOption: Codable, Equatable, Sendable {
    public let value: String
    public let title: String?
    public let description: String?

    public init(value: String, title: String?, description: String?) {
        self.value = value
        self.title = title
        self.description = description
    }
}

public struct RemoteElicitationField: Codable, Equatable, Sendable {
    public let key: String
    public let type: String
    public let title: String
    public let description: String?
    public let required: Bool
    public let minLength: Int?
    public let maxLength: Int?
    public let minimum: Double?
    public let maximum: Double?
    public let minItems: Int?
    public let maxItems: Int?
    public let format: String?
    public let pattern: String?
    /// Whether free-form string input should be masked in native prompts.
    public let isSecret: Bool
    public let options: [RemoteElicitationOption]
    public let defaultValue: ACPElicitationValue?

    public init(
        key: String,
        type: String,
        title: String,
        description: String?,
        required: Bool,
        minLength: Int?,
        maxLength: Int?,
        minimum: Double?,
        maximum: Double?,
        minItems: Int?,
        maxItems: Int?,
        format: String?,
        pattern: String?,
        isSecret: Bool = false,
        options: [RemoteElicitationOption],
        defaultValue: ACPElicitationValue?
    ) {
        self.key = key
        self.type = type
        self.title = title
        self.description = description
        self.required = required
        self.minLength = minLength
        self.maxLength = maxLength
        self.minimum = minimum
        self.maximum = maximum
        self.minItems = minItems
        self.maxItems = maxItems
        self.format = format
        self.pattern = pattern
        self.isSecret = isSecret
        self.options = options
        self.defaultValue = defaultValue
    }

    private enum CodingKeys: String, CodingKey {
        case key, type, title, description, required, minLength, maxLength, minimum, maximum
        case minItems, maxItems, format, pattern, isSecret, options, defaultValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            key: try container.decode(String.self, forKey: .key),
            type: try container.decode(String.self, forKey: .type),
            title: try container.decode(String.self, forKey: .title),
            description: try container.decodeIfPresent(String.self, forKey: .description),
            required: try container.decode(Bool.self, forKey: .required),
            minLength: try container.decodeIfPresent(Int.self, forKey: .minLength),
            maxLength: try container.decodeIfPresent(Int.self, forKey: .maxLength),
            minimum: try container.decodeIfPresent(Double.self, forKey: .minimum),
            maximum: try container.decodeIfPresent(Double.self, forKey: .maximum),
            minItems: try container.decodeIfPresent(Int.self, forKey: .minItems),
            maxItems: try container.decodeIfPresent(Int.self, forKey: .maxItems),
            format: try container.decodeIfPresent(String.self, forKey: .format),
            pattern: try container.decodeIfPresent(String.self, forKey: .pattern),
            isSecret: try container.decodeIfPresent(Bool.self, forKey: .isSecret) ?? false,
            options: try container.decode([RemoteElicitationOption].self, forKey: .options),
            defaultValue: try container.decodeIfPresent(ACPElicitationValue.self, forKey: .defaultValue)
        )
    }
}

public struct RemoteElicitationPayload: Codable, Equatable, Sendable {
    public let requestId: String
    public let title: String?
    public let message: String
    public let mode: String
    public let fields: [RemoteElicitationField]
    public let elicitationId: String?
    public let url: String?

    public init(requestId: String, title: String?, message: String, mode: String, fields: [RemoteElicitationField], elicitationId: String?, url: String?) {
        self.requestId = requestId
        self.title = title
        self.message = message
        self.mode = mode
        self.fields = fields
        self.elicitationId = elicitationId
        self.url = url
    }
}

/// Why a changes/files request could not be served. Decoded leniently so an
/// older client keeps working against a newer host that adds reasons.
public enum RemoteFileAccessReason: String, Codable, Equatable, Sendable {
    case sessionUnknown
    case worktreeUnavailable
    case pathRejected
    case notFound
    case binary
    case tooLarge
    case gitFailed
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteFileAccessReason(rawValue: raw) ?? .unknown
    }
}

/// Wire projection of `ChangedFile`. `conflict` carries `ConflictKind`'s raw
/// value so the client can mark conflicted files without knowing the enum.
public struct RemoteChangedFile: Codable, Equatable, Sendable {
    public let path: String
    public let status: String
    public let add: Int
    public let del: Int
    public let conflict: String?
    public let renameFrom: String?

    public init(path: String, status: String, add: Int, del: Int, conflict: String?, renameFrom: String?) {
        self.path = path
        self.status = status
        self.add = add
        self.del = del
        self.conflict = conflict
        self.renameFrom = renameFrom
    }
}

public struct RemoteCommit: Codable, Equatable, Sendable {
    /// Full identity on current peers; absent in older change-list replies.
    public var sha: String? = nil
    public var revision: String { sha ?? shortSha }
    public let shortSha: String
    public let subject: String
    public let author: String
    public let add: Int
    public let del: Int
    /// When it was authored, in seconds since 1970; absent from older hosts.
    public var authoredAt: Double? = nil
    /// How many files it changed; absent from older hosts.
    public var filesChanged: Int? = nil

    public init(
        sha: String? = nil, shortSha: String, subject: String, author: String, add: Int, del: Int,
        authoredAt: Double? = nil, filesChanged: Int? = nil
    ) {
        self.sha = sha
        self.shortSha = shortSha
        self.subject = subject
        self.author = author
        self.add = add
        self.del = del
        self.authoredAt = authoredAt
        self.filesChanged = filesChanged
    }
}

extension RemoteCommit {
    /// As a host sends `commit`: its subject as written, dated, with its file count.
    public init(_ commit: CommitInfo) {
        self.init(
            sha: commit.sha, shortSha: commit.shortSha, subject: commit.rawSubject, author: commit.author,
            add: commit.insertions, del: commit.deletions,
            authoredAt: commit.date.timeIntervalSince1970, filesChanged: commit.filesChanged)
    }
}

/// Wire projection of `ParsedDiff.Hunk.Line`. `kind` is "context", "add", or
/// "delete"; `text` has no leading +/-/space. `noTrailingNewline` mirrors
/// the source line's `\ No newline at end of file` sentinel, so a diff that
/// only adds/removes a trailing newline doesn't render as two
/// identical-looking lines with no visual distinction.
public struct RemoteDiffLine: Equatable, Sendable {
    public let kind: String
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?
    public let noTrailingNewline: Bool

    public init(kind: String, text: String, oldNumber: Int?, newNumber: Int?, noTrailingNewline: Bool = false) {
        self.kind = kind
        self.text = text
        self.oldNumber = oldNumber
        self.newNumber = newNumber
        self.noTrailingNewline = noTrailingNewline
    }
}

extension RemoteDiffLine: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, text, oldNumber, newNumber, noTrailingNewline
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: try c.decode(String.self, forKey: .kind),
            text: try c.decode(String.self, forKey: .text),
            oldNumber: try c.decodeIfPresent(Int.self, forKey: .oldNumber),
            newNumber: try c.decodeIfPresent(Int.self, forKey: .newNumber),
            // Decoded leniently so an older host that hasn't sent this field
            // yet still decodes (a client ahead of a not-yet-updated host).
            noTrailingNewline: try c.decodeIfPresent(Bool.self, forKey: .noTrailingNewline) ?? false
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(oldNumber, forKey: .oldNumber)
        try c.encodeIfPresent(newNumber, forKey: .newNumber)
        try c.encode(noTrailingNewline, forKey: .noTrailingNewline)
    }
}

/// Wire projection of `ParsedDiff.Hunk`.
public struct RemoteDiffHunk: Codable, Equatable, Sendable {
    public let header: String
    public let oldStart: Int
    public let newStart: Int
    public let lines: [RemoteDiffLine]

    public init(header: String, oldStart: Int, newStart: Int, lines: [RemoteDiffLine]) {
        self.header = header
        self.oldStart = oldStart
        self.newStart = newStart
        self.lines = lines
    }

    /// SHA-256 of `lines` as the wire carries them, hex: a host and a Mac
    /// agree on a hunk's content without the Mac sending it back.
    public var linesHash: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Strings, integers and booleans always encode.
        let data = (try? encoder.encode(lines)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public enum RemoteChangeListResult: Equatable, Sendable {
    case success(
        comparisonRef: String?, metricsAvailable: Bool,
        files: [RemoteChangedFile], staged: [RemoteChangedFile], unstaged: [RemoteChangedFile],
        commits: [RemoteCommit], truncated: Bool, commitsTruncated: Bool = false, workingTreeTruncated: Bool? = nil,
        operation: MergeOperation? = nil, headSHA: String? = nil)
    case failure(reason: RemoteFileAccessReason, message: String?)
}

public enum RemoteCommitFilesResult: Equatable, Sendable {
    case success(files: [RemoteChangedFile], truncated: Bool)
    case failure(reason: RemoteFileAccessReason, message: String?)
}

public enum RemoteFileDiffResult: Equatable, Sendable {
    /// `metadataNote` is set when `hunks` is empty because the change was
    /// metadata-only (a pure rename/copy or executable-bit change with no
    /// content edits) — see `ParsedDiff.metadataSummary`. The client shows
    /// it in place of the hunk viewer instead of rendering a blank diff
    /// that looks indistinguishable from "nothing changed".
    case success(hunks: [RemoteDiffHunk], truncated: Bool, metadataNote: String? = nil)
    case failure(reason: RemoteFileAccessReason, message: String?)
}

public enum RemoteFileTreeResult: Equatable, Sendable {
    case success(nodes: [RemoteFileNode], truncated: Bool)
    case failure(reason: RemoteFileAccessReason, message: String?)
}

public enum RemoteFileContentsResult: Equatable, Sendable {
    case success(text: String, truncated: Bool, version: WorktreeFileVersion? = nil)
    case failure(reason: RemoteFileAccessReason, byteSize: Int?, message: String?)
}

public enum RemoteFileBytesResult: Equatable, Sendable {
    case success(data: Data)
    case failure(reason: RemoteFileAccessReason, byteSize: Int?, message: String?)
}

public enum RemoteFileHistoryResult: Equatable, Sendable {
    case success(entries: [HostFileHistoryEntry], truncated: Bool)
    case failure(reason: RemoteFileAccessReason, message: String?)
}

/// One commit of a file's history, with the file's path in it, which differs before a rename.
public struct HostFileHistoryEntry: Codable, Equatable, Sendable {
    public var commit: CommitInfo
    public var pathAtCommit: String

    public init(commit: CommitInfo, pathAtCommit: String) {
        self.commit = commit
        self.pathAtCommit = pathAtCommit
    }
}
