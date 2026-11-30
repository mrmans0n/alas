import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasACP

public struct AlasCLIRequest: Equatable, Sendable {
    public enum Command: Equatable, Sendable {
        case open(paths: [String])
        case openAt(path: String, line: Int, endLine: Int?)
        case notify(body: String, title: String?, level: AlasCLINotifyLevel)
        case worktree(WorktreeCommand)
        case workspace(WorkspaceCommand)
        case preview(WebPreviewCommand)
        case computer(ComputerUseCommand)
        /// MCP-only: drive an iOS simulator or Android device the user also sees in the Devices tab.
        case device(DeviceCommand)
        case review(ReviewCommand)
        case agentList(worktree: String?, peer: String? = nil)
        case sessionList
        case sessionNew(
            prompt: String,
            agentID: String?,
            worktree: SessionWorktreeSelector,
            model: String? = nil,
            reasoning: String? = nil,
            role: String? = nil,
            peer: String? = nil,
            project: String? = nil
        )
        case sessionSend(sessionID: String, prompt: String)
        /// MCP-only: show a visual aid in the calling ACP session.
        case visualShow(
            title: String, html: String, question: ACPVisualAid.Question?, presentation: ACPVisualAid.Presentation?,
            toolCallId: String? = nil
        )
        /// Publish a file from the owner's artifacts folder as a new Version.
        case artifactPublish(path: String, title: String?, note: String?, toolCallId: String? = nil)
        /// `session_read`, `session_search`, `session_wait`, `session_interrupt`.
        case sessionAction(ACPDelegatedSessionAction)
        /// MCP-only: push this worktree's branch, open its PR/MR (or adopt the
        /// open one) and bind the PR shepherd to the calling session.
        case prCreate(PRCreateParams)
        /// MCP-only: fresh status of the calling session's PR/MR.
        case prStatus
        /// MCP-only: publish this worktree's gg stack with `gg sync` and bind
        /// the stack shepherd to the calling session.
        case stackShip
        /// MCP-only: run a shell command in the calling session's worktree VM.
        /// `vm` names the guest when the worktree has more than one VM.
        case vmRun(command: String, timeoutSeconds: Int, vm: VMGuestOS? = nil)
        /// MCP-only: the calling session's worktree VM, its guest helper, and transfer folder.
        case vmStatus(vm: VMGuestOS? = nil)
        case resolve
    }

    /// `vm_run`'s guest-side timeout bounds and default, in seconds.
    public static let vmRunTimeoutRange = 1...600
    public static let vmRunDefaultTimeout = 120
    /// The longest `vm_run` command accepted, matching the MCP bridge.
    public static let vmRunCommandMaxBytes = 64 * 1024

    /// A CLI run inside a remote terminal reports paths on the remote host;
    /// re-key absolute `open` paths and worktree targets onto the caller's virtual namespace. Local anchors
    /// leave the request unchanged.
    public func virtualizingPaths(like anchor: String) -> AlasCLIRequest {
        let mapped: Command
        switch command {
        case .open(let paths):
            mapped = .open(paths: paths.map { RemotePath.virtualizing($0, like: anchor) })
        case .openAt(let path, let line, let endLine):
            mapped = .openAt(path: RemotePath.virtualizing(path, like: anchor), line: line, endLine: endLine)
        case .worktree(.switch(let target)):
            mapped = .worktree(.switch(target: RemotePath.virtualizing(target, like: anchor)))
        case .worktree(.delete(let target, let force, let keepBranch)):
            mapped = .worktree(.delete(target: RemotePath.virtualizing(target, like: anchor), force: force, keepBranch: keepBranch))
        case .review(.localChanges(let worktree)):
            mapped = .review(.localChanges(worktree: worktree.map { RemotePath.virtualizing($0, like: anchor) }))
        case .review(.target(let target, let worktree)):
            mapped = .review(.target(target, worktree: worktree.map { RemotePath.virtualizing($0, like: anchor) }))
        case .review(.commentAdd(let path, let startLine, let endLine, let side, let body, let sessionID)):
            mapped = .review(.commentAdd(
                path: RemotePath.virtualizing(path, like: anchor), startLine: startLine, endLine: endLine,
                side: side, body: body, sessionID: sessionID
            ))
        case .agentList(let worktree, let peer):
            mapped = .agentList(worktree: worktree.map { RemotePath.virtualizing($0, like: anchor) }, peer: peer)
        case .sessionNew(let prompt, let agentID, .existing(let id), let model, let reasoning, let role, let peer, let project)
            where peer == nil:
            mapped = .sessionNew(
                prompt: prompt, agentID: agentID,
                worktree: .existing(worktreeID: RemotePath.virtualizing(id, like: anchor)),
                model: model, reasoning: reasoning, role: role, peer: peer, project: project
            )
        default:
            return self
        }
        return AlasCLIRequest(
            version: version, sessionId: sessionId, cwd: cwd, command: mapped,
            mcpServerTransport: mcpServerTransport
        )
    }

    public enum WorktreeCommand: Equatable, Sendable {
        case list
        case `switch`(target: String)
        case new(branch: String, base: String?)
        case delete(target: String, force: Bool, keepBranch: Bool)
    }

    public enum WorkspaceCommand: Equatable, Sendable {
        case list
        case show(checkoutID: UUID)
        case `switch`(checkoutID: UUID)
        case focus(checkoutID: UUID, memberID: UUID)
    }

    public enum ReviewCommand: Equatable, Sendable {
        case localChanges(worktree: String?)
        case target(String, worktree: String?)
        case comments(sessionID: String?, state: ReviewCommentWireFilter)
        case reply(commentID: String, body: String)
        case resolve(commentID: String, reply: String?, reopen: Bool)
        case commentAdd(path: String, startLine: Int, endLine: Int?, side: String?, body: String, sessionID: String?)
        case finish(sessionID: String?, verdict: ReviewVerdict, summary: String)
    }

    public enum SessionWorktreeSelector: Equatable, Sendable {
        case current
        case existing(worktreeID: String)
        case new(branch: String, base: String?)
    }

    public let version: Int
    public let sessionId: String?
    public let cwd: String?
    public let command: Command
    /// Transport of the built-in `alas mcp` server that sent the request, or
    /// nil for a shell `alas`. A tagged request proves the server is up.
    public var mcpServerTransport: MCPTransportKind? = nil

    public var paths: [String] {
        switch command {
        case .open(let paths):
            return paths
        case .openAt(let path, _, _):
            return [path]
        default:
            return []
        }
    }

    /// A call whose work ends with the client that asked: a computer input still running after
    /// its `alas` or MCP server went away would drive the Mac for nobody, so it stops as a Stop
    /// would, and a `vm_run` stops its guest command (how an MCP server cancels one). A device
    /// call stops too, including one waiting for the user to hand the simulator back, which
    /// would otherwise run after the agent stopped. Other calls run to their end, as they always did.
    public var endsWithItsClient: Bool {
        switch command {
        case .computer(let command): command.action != .cancel
        case .vmRun: true
        case .device(let command): command != .list
        default: false
        }
    }

    private struct Raw: Decodable {
        var v: Int?
        var kind: String?
        var command: String?
        var subcommand: String?
        var session_id: String?
        var cwd: String?
        var paths: [String]?
        var target: String?
        var branch: String?
        var base: String?
        var force: Bool?
        var keep_branch: Bool?
        var checkout_id: String?
        var member_id: String?
        var mcp_transport: String?

        public init(v: Int? = nil, kind: String? = nil, command: String? = nil, subcommand: String? = nil, session_id: String? = nil, cwd: String? = nil, paths: [String]? = nil, target: String? = nil, branch: String? = nil, base: String? = nil, force: Bool? = nil, keep_branch: Bool? = nil, checkout_id: String? = nil, member_id: String? = nil, mcp_transport: String? = nil) {
            self.v = v
            self.kind = kind
            self.command = command
            self.subcommand = subcommand
            self.session_id = session_id
            self.cwd = cwd
            self.paths = paths
            self.target = target
            self.branch = branch
            self.base = base
            self.force = force
            self.keep_branch = keep_branch
            self.checkout_id = checkout_id
            self.member_id = member_id
            self.mcp_transport = mcp_transport
        }
    }

    private struct ParamsEnvelope<P: Decodable>: Decodable {
        var params: P?

        public init(params: P? = nil) {
            self.params = params
        }
    }

    private struct OpenParams: Decodable {
        var line: Int?
        var end_line: Int?

        public init(line: Int? = nil, end_line: Int? = nil) {
            self.line = line
            self.end_line = end_line
        }
    }

    private struct ReviewParams: Decodable {
        var worktree: String?

        public init(worktree: String? = nil) {
            self.worktree = worktree
        }
    }

    private struct ReviewCommentsParams: Decodable {
        var session_id: String?
        var state: String?

        public init(session_id: String? = nil, state: String? = nil) {
            self.session_id = session_id
            self.state = state
        }
    }

    private struct ReviewReplyParams: Decodable {
        var comment_id: String
        var body: String

        public init(comment_id: String, body: String) {
            self.comment_id = comment_id
            self.body = body
        }
    }

    private struct ReviewResolveParams: Decodable {
        var comment_id: String
        var reply: String?
        var reopen: Bool?

        public init(comment_id: String, reply: String? = nil, reopen: Bool? = nil) {
            self.comment_id = comment_id
            self.reply = reply
            self.reopen = reopen
        }
    }

    private struct ReviewCommentAddParams: Decodable {
        var path: String
        var start_line: Int
        var end_line: Int?
        var side: String?
        var body: String
        var session_id: String?

        public init(path: String, start_line: Int, end_line: Int? = nil, side: String? = nil, body: String, session_id: String? = nil) {
            self.path = path
            self.start_line = start_line
            self.end_line = end_line
            self.side = side
            self.body = body
            self.session_id = session_id
        }
    }

    private struct ReviewFinishParams: Decodable {
        var session_id: String?
        var verdict: String?
        var summary: String?

        public init(session_id: String? = nil, verdict: String? = nil, summary: String? = nil) {
            self.session_id = session_id
            self.verdict = verdict
            self.summary = summary
        }
    }

    private struct NotifyParams: Decodable {
        var body: String
        var title: String?
        var level: String?

        public init(body: String, title: String? = nil, level: String? = nil) {
            self.body = body
            self.title = title
            self.level = level
        }
    }

    private struct PRCreateWireParams: Decodable {
        var title: String?
        var body: String?
        var draft: Bool?
        var base: String?
    }

    private struct AgentListParams: Decodable {
        var worktree: String?
        var peer: String?

        public init(worktree: String? = nil, peer: String? = nil) {
            self.worktree = worktree
            self.peer = peer
        }
    }

    private struct SessionListParams: Decodable {
        public init() {
        }}

    private struct SessionNewParams: Decodable {
        struct NewWorktree: Decodable {
            var branch: String
            var base: String?
        }

        var prompt: String
        var agent: String?
        var model: String?
        var reasoning: String?
        var role: String?
        var worktree: String?
        var new_worktree: NewWorktree?
        var peer: String?
        var project: String?

        public init(prompt: String, agent: String? = nil, model: String? = nil, reasoning: String? = nil, role: String? = nil, worktree: String? = nil, new_worktree: NewWorktree? = nil, peer: String? = nil, project: String? = nil) {
            self.peer = peer
            self.project = project
            self.prompt = prompt
            self.agent = agent
            self.model = model
            self.reasoning = reasoning
            self.role = role
            self.worktree = worktree
            self.new_worktree = new_worktree
        }
    }

    private struct SessionSendParams: Decodable {
        var session_id: String
        var prompt: String

        public init(session_id: String, prompt: String) {
            self.session_id = session_id
            self.prompt = prompt
        }
    }

    private struct ArtifactPublishParams: Decodable {
        var path: String
        var title: String?
        var note: String?
        var tool_call_id: String?
    }

    private struct VisualShowParams: Decodable {
        var presentation: String?
        var tool_call_id: String?
        struct Option: Decodable {
            var id: String
            var label: String
        }

        struct Question: Decodable {
            var prompt: String
            var options: [Option]
            var allow_multiple: Bool?
        }

        var title: String
        var html: String
        var question: Question?

        public init(title: String, html: String, question: Question? = nil) {
            self.title = title
            self.html = html
            self.question = question
        }
    }

    private struct SessionReadParams: Decodable {
        var session_id: String
        var offset: Int?
        var limit: Int?
        var max_chars: Int?

        public init(session_id: String, offset: Int? = nil, limit: Int? = nil, max_chars: Int? = nil) {
            self.session_id = session_id
            self.offset = offset
            self.limit = limit
            self.max_chars = max_chars
        }
    }

    private struct SessionSearchParams: Decodable {
        var query: String
        var limit: Int?

        public init(query: String, limit: Int? = nil) {
            self.query = query
            self.limit = limit
        }
    }

    private struct SessionWaitParams: Decodable {
        var session_ids: [String]
        var timeout_ms: Int?

        public init(session_ids: [String], timeout_ms: Int? = nil) {
            self.session_ids = session_ids
            self.timeout_ms = timeout_ms
        }
    }

    private struct VMRunParams: Decodable {
        var command: String?
        var timeout_seconds: Int?
        var vm: String?
    }

    private struct VMStatusParams: Decodable {
        var vm: String?
    }

    /// A tool's optional `vm` argument; a name that isn't a guest is malformed.
    static func targetVM(_ wireName: String?) throws -> VMGuestOS? {
        guard let wireName else { return nil }
        guard let guest = VMGuestOS(wireName: wireName) else { throw AlasCLIRequestError.malformed }
        return guest
    }

    private struct SessionReportParams: Decodable {
        var result: String
        var outcome: String?
    }

    private struct SessionInterruptParams: Decodable {
        var session_id: String

        public init(session_id: String) {
            self.session_id = session_id
        }
    }

    private struct WorkspaceParams: Decodable {
        var checkout_id: String?
        var member_id: String?

        public init(checkout_id: String? = nil, member_id: String? = nil) {
            self.checkout_id = checkout_id
            self.member_id = member_id
        }
    }

    /// Typed access to the `params` object new-style commands carry.
    /// Returns nil when `params` is absent or explicitly null (`Decodable`
    /// synthesis treats both the same way); throws `.malformed` when
    /// `params` is present with a non-null value that does not match `P`.
    public static func decodeParamsIfPresent<P: Decodable>(_ type: P.Type, from data: Data) throws -> P? {
        do {
            return try JSONDecoder().decode(ParamsEnvelope<P>.self, from: data).params
        } catch {
            throw AlasCLIRequestError.malformed
        }
    }

    /// Like `decodeParamsIfPresent`, but the command requires arguments.
    public static func decodeParams<P: Decodable>(_ type: P.Type, from data: Data) throws -> P {
        guard let params = try decodeParamsIfPresent(type, from: data) else {
            throw AlasCLIRequestError.malformed
        }
        return params
    }

    public static func decode(from data: Data) throws -> AlasCLIRequest {
        func requiredNonEmpty(_ value: String?) throws -> String {
            guard let value else { throw AlasCLIRequestError.malformed }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AlasCLIRequestError.malformed }
            return trimmed
        }

        func validatedAbsolutePaths(_ paths: [String]?) throws -> [String] {
            guard let paths,
                  !paths.isEmpty,
                  paths.allSatisfy({
                      let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                      return !trimmed.isEmpty && URL(fileURLWithPath: trimmed).path == trimmed && trimmed.hasPrefix("/")
                  }) else {
                throw AlasCLIRequestError.missingPaths
            }
            return paths
        }

        /// `value` when inside `range`, `fallback` when absent.
        func bounded(_ value: Int?, _ range: ClosedRange<Int>, default fallback: Int) throws -> Int {
            guard let value else { return fallback }
            guard range.contains(value) else { throw AlasCLIRequestError.malformed }
            return value
        }

        func requiredUUID(_ value: String?) throws -> UUID {
            guard let raw = value?.nilIfBlank, let id = UUID(uuidString: raw) else {
                throw AlasCLIRequestError.malformed
            }
            return id
        }

        let raw: Raw
        do {
            raw = try JSONDecoder().decode(Raw.self, from: data)
        } catch {
            throw AlasCLIRequestError.malformed
        }
        guard raw.kind == "cli" else { throw AlasCLIRequestError.unsupportedKind }
        guard raw.v == 1 else { throw AlasCLIRequestError.unsupportedVersion }
        let sessionId = raw.session_id?.nilIfBlank
        // Validate against the raw value and return it unchanged: trimming
        // would silently resolve a different directory than the one the CLI
        // sent for a path that legitimately ends in whitespace (the Rust
        // side already sends absolutized, non-trimmed paths). Whitespace is
        // checked only to reject an effectively-empty value.
        let cwd = try raw.cwd.map { rawCwd -> String in
            guard !rawCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  rawCwd.hasPrefix("/"),
                  URL(fileURLWithPath: rawCwd).path == rawCwd else {
                throw AlasCLIRequestError.malformed
            }
            return rawCwd
        }
        guard sessionId != nil || cwd != nil else {
            throw AlasCLIRequestError.missingSession
        }

        let command: Command
        switch raw.command {
        case "open":
            let paths = try validatedAbsolutePaths(raw.paths)
            let params = try Self.decodeParamsIfPresent(OpenParams.self, from: data)
            if let line = params?.line {
                guard paths.count == 1,
                      line >= 1,
                      params?.end_line.map({ $0 >= line }) ?? true else {
                    throw AlasCLIRequestError.malformed
                }
                command = .openAt(path: paths[0], line: line, endLine: params?.end_line)
            } else {
                guard params?.end_line == nil else { throw AlasCLIRequestError.malformed }
                command = .open(paths: paths)
            }
        case "notify":
            let params = try Self.decodeParams(NotifyParams.self, from: data)
            let level: AlasCLINotifyLevel
            if let rawLevel = params.level?.nilIfBlank {
                guard let parsed = AlasCLINotifyLevel(rawValue: rawLevel) else {
                    throw AlasCLIRequestError.malformed
                }
                level = parsed
            } else {
                level = .attention
            }
            command = .notify(
                body: try requiredNonEmpty(params.body),
                title: params.title?.nilIfBlank,
                level: level
            )
        case "wt":
            switch raw.subcommand {
            case "list":
                command = .worktree(.list)
            case "switch":
                command = .worktree(.switch(target: try requiredNonEmpty(raw.target)))
            case "new":
                command = .worktree(.new(branch: try requiredNonEmpty(raw.branch), base: raw.base?.nilIfBlank))
            case "delete":
                command = .worktree(.delete(
                    target: try requiredNonEmpty(raw.target),
                    force: raw.force ?? false,
                    keepBranch: raw.keep_branch ?? false
                ))
            default:
                throw AlasCLIRequestError.unsupportedCommand
            }
        case "workspace":
            let params = try Self.decodeParamsIfPresent(WorkspaceParams.self, from: data)
            switch raw.subcommand {
            case "list":
                command = .workspace(.list)
            case "show":
                command = .workspace(.show(checkoutID: try requiredUUID(params?.checkout_id ?? raw.checkout_id)))
            case "switch":
                command = .workspace(.switch(checkoutID: try requiredUUID(params?.checkout_id ?? raw.checkout_id)))
            case "focus":
                command = .workspace(.focus(
                    checkoutID: try requiredUUID(params?.checkout_id ?? raw.checkout_id),
                    memberID: try requiredUUID(params?.member_id ?? raw.member_id)
                ))
            default:
                throw AlasCLIRequestError.unsupportedCommand
            }
        case "review":
            let params = try Self.decodeParamsIfPresent(ReviewParams.self, from: data)
            let worktree = params?.worktree?.nilIfBlank
            if let target = raw.target?.nilIfBlank {
                command = .review(.target(target, worktree: worktree))
            } else {
                command = .review(.localChanges(worktree: worktree))
            }
        case "review_comments":
            let params = try Self.decodeParamsIfPresent(ReviewCommentsParams.self, from: data)
            let filter: ReviewCommentWireFilter
            if let rawState = params?.state?.nilIfBlank {
                guard let parsed = ReviewCommentWireFilter(rawValue: rawState) else {
                    throw AlasCLIRequestError.malformed
                }
                filter = parsed
            } else {
                filter = .active
            }
            command = .review(.comments(sessionID: params?.session_id?.nilIfBlank, state: filter))
        case "review_reply":
            let params = try Self.decodeParams(ReviewReplyParams.self, from: data)
            command = .review(.reply(
                commentID: try requiredNonEmpty(params.comment_id),
                body: try requiredNonEmpty(params.body)
            ))
        case "review_resolve":
            let params = try Self.decodeParams(ReviewResolveParams.self, from: data)
            command = .review(.resolve(
                commentID: try requiredNonEmpty(params.comment_id),
                reply: params.reply?.nilIfBlank,
                reopen: params.reopen ?? false
            ))
        case "review_comment_add":
            let params = try Self.decodeParams(ReviewCommentAddParams.self, from: data)
            guard params.start_line >= 1,
                  params.end_line.map({ $0 >= params.start_line }) ?? true else {
                throw AlasCLIRequestError.malformed
            }
            let side = try params.side.map { raw -> String in
                guard raw == "old" || raw == "new" else { throw AlasCLIRequestError.malformed }
                return raw
            }
            command = .review(.commentAdd(
                path: try requiredNonEmpty(params.path),
                startLine: params.start_line,
                endLine: params.end_line,
                side: side,
                body: try requiredNonEmpty(params.body),
                sessionID: params.session_id?.nilIfBlank
            ))
        case "review_finish":
            let params = try Self.decodeParamsIfPresent(ReviewFinishParams.self, from: data)
            let verdict: ReviewVerdict
            if let rawVerdict = params?.verdict?.nilIfBlank {
                guard let parsed = ReviewVerdictWire(rawValue: rawVerdict) else {
                    throw AlasCLIRequestError.malformed
                }
                verdict = parsed.reviewVerdict
            } else {
                verdict = .comment
            }
            command = .review(.finish(
                sessionID: params?.session_id?.nilIfBlank,
                verdict: verdict,
                summary: params?.summary ?? ""
            ))
        case "pr_create":
            let params = try Self.decodeParams(PRCreateWireParams.self, from: data)
            command = .prCreate(PRCreateParams(
                title: try requiredNonEmpty(params.title),
                body: try requiredNonEmpty(params.body),
                draft: params.draft ?? false,
                base: params.base?.nilIfBlank
            ))
        case "pr_status":
            command = .prStatus
        case "stack_ship":
            command = .stackShip
        case "agent_list":
            let params = try Self.decodeParams(AgentListParams.self, from: data)
            command = .agentList(
                worktree: try params.worktree.map(requiredNonEmpty),
                peer: try params.peer.map(requiredNonEmpty)
            )
        case "session_list":
            _ = try Self.decodeParams(SessionListParams.self, from: data)
            command = .sessionList
        case "session_new":
            let params = try Self.decodeParams(SessionNewParams.self, from: data)
            let worktree: SessionWorktreeSelector
            let existingWorktree = try params.worktree.map(requiredNonEmpty)
            if let newWorktree = params.new_worktree {
                guard existingWorktree == nil else {
                    throw AlasCLIRequestError.malformed
                }
                worktree = .new(
                    branch: try requiredNonEmpty(newWorktree.branch),
                    base: newWorktree.base?.nilIfBlank
                )
            } else if let existingWorktree {
                worktree = .existing(worktreeID: existingWorktree)
            } else {
                worktree = .current
            }
            command = .sessionNew(
                prompt: try requiredNonEmpty(params.prompt),
                agentID: try params.agent.map(requiredNonEmpty),
                worktree: worktree,
                model: try params.model.map(requiredNonEmpty),
                reasoning: try params.reasoning.map(requiredNonEmpty),
                role: try params.role.map(requiredNonEmpty),
                peer: try params.peer.map(requiredNonEmpty),
                project: try params.project.map(requiredNonEmpty)
            )
        case "session_send":
            let params = try Self.decodeParams(SessionSendParams.self, from: data)
            command = .sessionSend(
                sessionID: try requiredNonEmpty(params.session_id),
                prompt: try requiredNonEmpty(params.prompt)
            )
        case "visual_show":
            let params = try Self.decodeParams(VisualShowParams.self, from: data)
            let title = params.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let question = params.question.map { question in
                ACPVisualAid.Question(
                    prompt: question.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                    options: question.options.map {
                        .init(id: $0.id, label: $0.label.trimmingCharacters(in: .whitespacesAndNewlines))
                    },
                    allowMultiple: question.allow_multiple ?? false
                )
            }
            guard ACPVisualAid.validationFailure(title: title, html: params.html, question: question) == nil else {
                throw AlasCLIRequestError.malformed
            }
            let presentation: ACPVisualAid.Presentation?
            if let raw = params.presentation {
                guard let parsed = ACPVisualAid.Presentation(rawValue: raw) else { throw AlasCLIRequestError.malformed }
                presentation = parsed
            } else {
                presentation = nil
            }
            command = .visualShow(
                title: title, html: params.html, question: question, presentation: presentation,
                toolCallId: params.tool_call_id.flatMap { $0.isEmpty || $0.utf8.count > 256 ? nil : $0 }
            )
        case "artifact_publish":
            let params = try Self.decodeParams(ArtifactPublishParams.self, from: data)
            let path = params.path.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = params.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let note = params.note?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty,
                  (title?.unicodeScalars.count ?? 0) <= ArtifactTitle.maxScalars,
                  (note?.unicodeScalars.count ?? 0) <= ArtifactLimits.maxNoteCharacters else {
                throw AlasCLIRequestError.malformed
            }
            command = .artifactPublish(
                path: path, title: title?.isEmpty == false ? title : nil, note: note?.isEmpty == false ? note : nil,
                toolCallId: params.tool_call_id.flatMap { $0.isEmpty || $0.utf8.count > 256 ? nil : $0 }
            )
        case "session_read":
            let params = try Self.decodeParams(SessionReadParams.self, from: data)
            if let offset = params.offset, offset < 0 { throw AlasCLIRequestError.malformed }
            command = .sessionAction(.read(ACPDelegatedSessionReadRequest(
                targetSessionId: try requiredNonEmpty(params.session_id),
                offset: params.offset,
                limit: try bounded(
                    params.limit, 1...ACPDelegatedSessionReadRequest.maxLimit,
                    default: ACPDelegatedSessionReadRequest.defaultLimit
                ),
                maxChars: try bounded(
                    params.max_chars, 1...ACPDelegatedSessionReadRequest.maxMaxChars,
                    default: ACPDelegatedSessionReadRequest.defaultMaxChars
                )
            )))
        case "session_search":
            let params = try Self.decodeParams(SessionSearchParams.self, from: data)
            command = .sessionAction(.search(ACPDelegatedSessionSearchRequest(
                query: try requiredNonEmpty(params.query),
                limit: try bounded(
                    params.limit, 1...ACPDelegatedSessionSearchRequest.maxLimit,
                    default: ACPDelegatedSessionSearchRequest.defaultLimit
                )
            )))
        case "session_wait":
            let params = try Self.decodeParams(SessionWaitParams.self, from: data)
            guard (1...ACPDelegatedSessionWaitRequest.maxSessions).contains(params.session_ids.count) else {
                throw AlasCLIRequestError.malformed
            }
            command = .sessionAction(.wait(ACPDelegatedSessionWaitRequest(
                targetSessionIds: try params.session_ids.map(requiredNonEmpty),
                timeoutMillis: try bounded(
                    params.timeout_ms, 1...ACPDelegatedSessionWaitRequest.maxTimeoutMillis,
                    default: ACPDelegatedSessionWaitRequest.maxTimeoutMillis
                )
            )))
        case "session_report":
            let params = try Self.decodeParams(SessionReportParams.self, from: data)
            guard let outcome = ACPDelegatedReportOutcome(rawValue: params.outcome ?? "done") else {
                throw AlasCLIRequestError.malformed
            }
            command = .sessionAction(.report(ACPDelegatedSessionReportRequest(
                result: try requiredNonEmpty(params.result), outcome: outcome)))
        case "session_interrupt":
            let params = try Self.decodeParams(SessionInterruptParams.self, from: data)
            command = .sessionAction(.interrupt(targetSessionId: try requiredNonEmpty(params.session_id)))
        case let name? where name.hasPrefix("preview_"):
            guard let action = WebPreviewCommand.Action(rawValue: String(name.dropFirst("preview_".count))) else {
                throw AlasCLIRequestError.unsupportedCommand
            }
            command = .preview(try WebPreviewCommand.decode(action: action, data: data))
        case let name? where name.hasPrefix("computer_"):
            guard let action = ComputerUseCommand.Action(rawValue: String(name.dropFirst("computer_".count))) else {
                throw AlasCLIRequestError.unsupportedCommand
            }
            command = .computer(try ComputerUseCommand.decode(action: action, data: data))
        case let name? where name.hasPrefix("device_"):
            command = .device(try DeviceCommand.decode(toolName: name, data: data))
        case "vm_run":
            let params = try Self.decodeParams(VMRunParams.self, from: data)
            // Sent to the shell as given; only a blank or oversized command is refused.
            guard let shell = params.command, !shell.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  shell.utf8.count <= Self.vmRunCommandMaxBytes else {
                throw AlasCLIRequestError.malformed
            }
            command = .vmRun(
                command: shell,
                timeoutSeconds: try bounded(params.timeout_seconds, Self.vmRunTimeoutRange, default: Self.vmRunDefaultTimeout),
                vm: try Self.targetVM(params.vm)
            )
        case "vm_status":
            let params = try Self.decodeParamsIfPresent(VMStatusParams.self, from: data)
            command = .vmStatus(vm: try Self.targetVM(params?.vm))
        case "resolve":
            command = .resolve
        default:
            throw AlasCLIRequestError.unsupportedCommand
        }

        // SSE is never a built-in transport; anything unknown is untagged.
        let mcpServerTransport = raw.mcp_transport
            .flatMap(MCPTransportKind.init(rawValue:))
            .flatMap { $0 == .sse ? nil : $0 }
        return AlasCLIRequest(
            version: 1, sessionId: sessionId, cwd: cwd, command: command,
            mcpServerTransport: mcpServerTransport
        )
    }

    public init(version: Int, sessionId: String?, cwd: String?, command: Command, mcpServerTransport: MCPTransportKind? = nil) {
        self.version = version
        self.sessionId = sessionId
        self.cwd = cwd
        self.command = command
        self.mcpServerTransport = mcpServerTransport
    }
}
