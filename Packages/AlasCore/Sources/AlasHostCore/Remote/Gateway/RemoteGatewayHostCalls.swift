import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents
import AlasACP
import AlasAgentKit
import AlasSessions

/// What a gateway asks of the host besides session verbs: the lists it
/// serves and the sessions it creates. `host(_:caller:)` asks the host; tests
/// substitute calls they can hold back to pin ordering.
@_spi(Testing) public struct RemoteGatewayHostCalls {
    /// The session list, given where the app shows each session's tab.
    public var sessionSummaries: @MainActor (_ tabIndex: @MainActor (_ sessionID: String, _ owner: SessionOwnerID) -> Int?) async
        -> [RemoteSessionSummary]
    public var worktrees: @MainActor () async -> [RemoteWorktreeOption]
    public var projects: @MainActor () async -> [RemoteProjectOption]
    public var branches: @MainActor (_ projectID: String) async -> RemoteBranchListResult
    public var agents: @MainActor () -> [RemoteAgentOption]
    public var createSession: @MainActor (_ request: RemoteSessionCreation, _ caller: HostCaller) async -> RemoteCreateSessionResult
    public var createWorktreeSession: @MainActor (_ request: RemoteWorktreeSessionCreation, _ caller: HostCaller) async -> RemoteCreateWorktreeSessionResult
    /// Reads of a session's worktree: changes, diffs, files and commits.
    public var inspection: any RemoteWorktreeInspecting
    /// What `@` offers for a query, given the sessions the last search listed.
    public var mentionCandidates: @MainActor (_ sessionID: String, _ query: String, _ cachedSessions: [ACPSessionMentionCandidate]?) async
        -> (mentions: [RemoteMention], sessions: [ACPSessionMentionCandidate])
    /// The prompt attachments for a client's mentions, or nil when one does
    /// not resolve inside the session's project.
    public var mentionAttachments: @MainActor (_ mentions: [RemoteMention], _ sessionID: String) async -> [ACPMessage.Attachment]?
    /// A tool call's full output, which a loaded transcript keeps only for
    /// its newest messages.
    public var fullToolCallContent: @MainActor (_ sessionID: String, _ toolCallID: String) async -> String?
    /// Writes an oversized inline tool image into the session's attachments folder, returning its
    /// absolute path for the phone to fetch, or nil when it could not be written.
    public var spillToolImage: @MainActor (_ sessionID: String, _ data: Data) async -> String?
    /// The tail of a tool call's terminal, or nil when the host has no such terminal.
    public var toolTerminal: @MainActor (_ sessionID: String, _ terminalID: String) -> ACPTerminalOutputResult?
    /// A live session's subagent, or nil when the session has no such child.
    public var subagentRun: @MainActor (_ sessionID: String, _ subagentID: String) -> ACPSubagentRun?
    /// A skill command's `SKILL.md`, or nil when the command is not a skill
    /// with a file in that session.
    public var skillFile: @MainActor (_ sessionID: String, _ command: String) async -> (text: String, truncated: Bool)?
    /// What references name in the session's worktree; only those that
    /// finished loading or failed get an entry.
    public var referenceSummaries: @MainActor (_ sessionID: String, _ spellings: [String]) async -> [RemoteReferenceEntry]
    /// A suggestion for the session's next prompt, or nil when there is none.
    public var nextPromptSuggestion: @MainActor (_ sessionID: String) async -> String?

    public init(
        sessionSummaries: @escaping @MainActor (_ tabIndex: @MainActor (_ sessionID: String, _ owner: SessionOwnerID) -> Int?) async
            -> [RemoteSessionSummary] = { _ in [] },
        worktrees: @escaping @MainActor () async -> [RemoteWorktreeOption],
        projects: @escaping @MainActor () async -> [RemoteProjectOption],
        branches: @escaping @MainActor (_ projectID: String) async -> RemoteBranchListResult,
        agents: @escaping @MainActor () -> [RemoteAgentOption],
        createSession: @escaping @MainActor (_ request: RemoteSessionCreation, _ caller: HostCaller) async -> RemoteCreateSessionResult = { _, _ in
            .failure("Could not create session.")
        },
        createWorktreeSession: @escaping @MainActor (_ request: RemoteWorktreeSessionCreation, _ caller: HostCaller) async -> RemoteCreateWorktreeSessionResult = { _, _ in
            .failure(stage: .worktree, message: "Could not create worktree.", worktreeId: nil)
        },
        inspection: any RemoteWorktreeInspecting,
        mentionCandidates: @escaping @MainActor (_ sessionID: String, _ query: String, _ cachedSessions: [ACPSessionMentionCandidate]?) async
            -> (mentions: [RemoteMention], sessions: [ACPSessionMentionCandidate]) = { _, _, _ in ([], []) },
        mentionAttachments: @escaping @MainActor (_ mentions: [RemoteMention], _ sessionID: String) async -> [ACPMessage.Attachment]? = { mentions, _ in
            mentions.isEmpty ? [] : nil
        },
        fullToolCallContent: @escaping @MainActor (_ sessionID: String, _ toolCallID: String) async -> String? = { _, _ in nil },
        spillToolImage: @escaping @MainActor (_ sessionID: String, _ data: Data) async -> String? = { _, _ in nil },
        toolTerminal: @escaping @MainActor (_ sessionID: String, _ terminalID: String) -> ACPTerminalOutputResult? = { _, _ in nil },
        subagentRun: @escaping @MainActor (_ sessionID: String, _ subagentID: String) -> ACPSubagentRun? = { _, _ in nil },
        skillFile: @escaping @MainActor (_ sessionID: String, _ command: String) async -> (text: String, truncated: Bool)? = { _, _ in nil },
        referenceSummaries: @escaping @MainActor (_ sessionID: String, _ spellings: [String]) async -> [RemoteReferenceEntry] = { _, _ in [] },
        nextPromptSuggestion: @escaping @MainActor (_ sessionID: String) async -> String? = { _ in nil }
    ) {
        self.sessionSummaries = sessionSummaries
        self.worktrees = worktrees
        self.projects = projects
        self.branches = branches
        self.agents = agents
        self.createSession = createSession
        self.createWorktreeSession = createWorktreeSession
        self.inspection = inspection
        self.mentionCandidates = mentionCandidates
        self.mentionAttachments = mentionAttachments
        self.fullToolCallContent = fullToolCallContent
        self.spillToolImage = spillToolImage
        self.toolTerminal = toolTerminal
        self.subagentRun = subagentRun
        self.skillFile = skillFile
        self.referenceSummaries = referenceSummaries
        self.nextPromptSuggestion = nextPromptSuggestion
    }

    /// The host's lists and creations; empty and refused without a host.
    @MainActor public static func host(_ host: AlasHost?) -> RemoteGatewayHostCalls {
        guard let host else {
            return RemoteGatewayHostCalls(
                worktrees: { [] }, projects: { [] },
                branches: { _ in .failure("Repository is no longer available.") }, agents: { [] },
                inspection: NoRemoteWorktreeInspection()
            )
        }
        let core = host.core
        return RemoteGatewayHostCalls(
            sessionSummaries: { [weak core] tabIndex in await core?.remoteSessionSummaries(tabIndex: tabIndex) ?? [] },
            worktrees: { [weak core] in await core?.remoteWorktreeOptions() ?? [] },
            projects: { [weak core] in core?.remoteProjectOptions() ?? [] },
            branches: { [weak core] projectID in
                await core?.remoteBranches(projectID: projectID) ?? .failure("Repository is no longer available.")
            },
            agents: { [weak core] in core?.remoteAgentOptions() ?? [] },
            createSession: { [weak host] request, caller in
                await host?.remoteCreateSession(request, caller: caller) ?? .failure("Could not create session.")
            },
            createWorktreeSession: { [weak host] request, caller in
                await host?.remoteCreateWorktreeSession(request, caller: caller)
                    ?? .failure(stage: .worktree, message: "Could not create worktree.", worktreeId: nil)
            },
            inspection: core,
            mentionCandidates: { [weak core] sessionID, query, cached in
                await core?.remoteMentionCandidates(sessionId: sessionID, query: query, cachedSessions: cached) ?? ([], [])
            },
            mentionAttachments: { [weak core] mentions, sessionID in
                await core?.remoteMentionAttachments(mentions, sessionId: sessionID) ?? (mentions.isEmpty ? [] : nil)
            },
            fullToolCallContent: { [weak host] sessionID, toolCallID in
                await host?.sessions.fullToolCallContent(sessionID, toolCallID: toolCallID)
            },
            spillToolImage: { [weak host] sessionID, data in
                guard let worktreeId = host?.sessions.worktreeId(of: sessionID) else { return nil }
                let directory = Paths.acpAttachmentsDir(forWorktreeId: worktreeId)
                return await Task.detached { TranscriptImageFile.spill(data, into: directory) }.value
            },
            toolTerminal: { [weak host] sessionID, terminalID in
                host?.sessions.toolTerminalTail(sessionID, terminalID: terminalID)
            },
            subagentRun: { [weak host] sessionID, subagentID in
                host?.sessions.subagentRun(sessionID, subagentID: subagentID)
            },
            skillFile: { [weak host] sessionID, command in
                await host?.sessions.skillFile(sessionID, command: command)
            },
            referenceSummaries: { [weak host] sessionID, spellings in
                await host?.sessions.referenceSummaries(sessionID, spellings: spellings) ?? []
            },
            nextPromptSuggestion: { [weak host] sessionID in
                await host?.nextPromptSuggester?(sessionID)
            }
        )
    }
}

/// Reads of a session's worktree a Remote client asks for. The core reads
/// them; tests substitute reads they can hold back.
@_spi(Testing) @MainActor
public protocol RemoteWorktreeInspecting: AnyObject {
    /// `base`, on these three, is the branch to compare against in place of the configured one.
    func remoteChangeList(
        sessionId: String, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, base: String?
    ) async -> RemoteChangeListResult
    func remoteFileDiff(
        sessionId: String, path: String, stage: String?, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, base: String?
    ) async -> RemoteFileDiffResult
    func remoteFileTree(
        sessionId: String, path: String?, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, includeIgnored: Bool,
        base: String?
    ) async -> RemoteFileTreeResult
    func remoteCommitFiles(sessionId: String, sha: String) async -> RemoteCommitFilesResult
    func remoteCommitDiff(sessionId: String, sha: String, path: String) async -> RemoteFileDiffResult
    func remoteFileContents(sessionId: String, path: String) async -> RemoteFileContentsResult
    func remoteTranscriptImage(sessionId: String, path: String) async -> RemoteFileBytesResult
    func remoteFileBytes(sessionId: String, path: String, revision: HostFileRevision?) async -> RemoteFileBytesResult
    func remoteFileHistory(sessionId: String, path: String) async -> RemoteFileHistoryResult
    func remoteRangeFiles(sessionId: String, base: String, head: String, threeDot: Bool) async -> RemoteCommitFilesResult
    func remoteRangeDiff(
        sessionId: String, base: String, head: String, threeDot: Bool, path: String, originalPath: String?
    ) async -> RemoteFileDiffResult
}

/// A reader without range, byte or history reads answers them as it would an unknown session.
extension RemoteWorktreeInspecting {
    public func remoteTranscriptImage(sessionId: String, path: String) async -> RemoteFileBytesResult {
        .failure(reason: .sessionUnknown, byteSize: nil, message: nil)
    }
    public func remoteFileHistory(sessionId: String, path: String) async -> RemoteFileHistoryResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
    public func remoteFileBytes(sessionId: String, path: String, revision: HostFileRevision?) async -> RemoteFileBytesResult {
        .failure(reason: .sessionUnknown, byteSize: nil, message: nil)
    }
    public func remoteRangeFiles(sessionId: String, base: String, head: String, threeDot: Bool) async -> RemoteCommitFilesResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
    public func remoteRangeDiff(
        sessionId: String, base: String, head: String, threeDot: Bool, path: String, originalPath: String?
    ) async -> RemoteFileDiffResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
}

@_spi(Testing) extension AlasCoreContext: RemoteWorktreeInspecting {}

extension RemoteWorktreeInspecting {
    /// The message a Remote client gets for `read` of session `id`: the one
    /// place a read's result becomes its reply, for sessions and worktrees.
    func remoteRead(_ read: HostWorktreeRead, sessionId id: String) async -> RemoteServerMessage {
        switch read {
        case .changes(let comparisonMode, let base):
            switch await remoteChangeList(sessionId: id, comparisonMode: comparisonMode, base: base) {
            case .success(
                let ref, let available, let files, let staged, let unstaged, let commits, let truncated, let commitsTruncated,
                let workingTreeTruncated, let operation, let headSHA
            ):
                return .changeList(
                    sessionId: id, comparisonRef: ref, metricsAvailable: available,
                    files: files, staged: staged, unstaged: unstaged, commits: commits,
                    truncated: truncated, commitsTruncated: commitsTruncated, workingTreeTruncated: workingTreeTruncated,
                    operation: operation, headSHA: headSHA)
            case .failure(let reason, let message):
                return .changeListFailed(sessionId: id, reason: reason, message: message)
            }
        case .fileDiff(let path, let stage, let comparisonMode, let base):
            switch await remoteFileDiff(sessionId: id, path: path, stage: stage, comparisonMode: comparisonMode, base: base) {
            case .success(let hunks, let truncated, let metadataNote):
                return .fileDiffResult(
                    sessionId: id, path: path, stage: stage, hunks: hunks, truncated: truncated,
                    metadataNote: metadataNote)
            case .failure(let reason, let message):
                return .fileDiffFailed(sessionId: id, path: path, stage: stage, reason: reason, message: message)
            }
        case .commitFiles(let sha):
            switch await remoteCommitFiles(sessionId: id, sha: sha) {
            case .success(let files, let truncated):
                return .commitFiles(sessionId: id, sha: sha, files: files, truncated: truncated)
            case .failure(let reason, let message):
                return .commitFilesFailed(sessionId: id, sha: sha, reason: reason, message: message)
            }
        case .commitDiff(let sha, let path):
            switch await remoteCommitDiff(sessionId: id, sha: sha, path: path) {
            case .success(let hunks, let truncated, let metadataNote):
                return .commitDiffResult(sessionId: id, sha: sha, path: path, hunks: hunks,
                                         truncated: truncated, metadataNote: metadataNote)
            case .failure(let reason, let message):
                return .commitDiffFailed(sessionId: id, sha: sha, path: path, reason: reason, message: message)
            }
        case .rangeFiles(let base, let head, let threeDot):
            let spec = HostWorktreeRead.rangeSpec(base: base, head: head, threeDot: threeDot)
            switch await remoteRangeFiles(sessionId: id, base: base, head: head, threeDot: threeDot) {
            case .success(let files, let truncated):
                return .commitFiles(sessionId: id, sha: spec, files: files, truncated: truncated)
            case .failure(let reason, let message):
                return .commitFilesFailed(sessionId: id, sha: spec, reason: reason, message: message)
            }
        case .rangeDiff(let base, let head, let threeDot, let path, let originalPath):
            let spec = HostWorktreeRead.rangeSpec(base: base, head: head, threeDot: threeDot)
            switch await remoteRangeDiff(
                sessionId: id, base: base, head: head, threeDot: threeDot, path: path, originalPath: originalPath
            ) {
            case .success(let hunks, let truncated, let metadataNote):
                return .commitDiffResult(sessionId: id, sha: spec, path: path, hunks: hunks,
                                         truncated: truncated, metadataNote: metadataNote)
            case .failure(let reason, let message):
                return .commitDiffFailed(sessionId: id, sha: spec, path: path, reason: reason, message: message)
            }
        case .files(let path, let comparisonMode, let includeIgnored, let base):
            switch await remoteFileTree(
                sessionId: id, path: path, comparisonMode: comparisonMode, includeIgnored: includeIgnored ?? false, base: base
            ) {
            case .success(let nodes, let truncated):
                return .fileTree(sessionId: id, path: path, nodes: nodes, truncated: truncated)
            case .failure(let reason, let message):
                return .fileTreeFailed(sessionId: id, path: path, reason: reason, message: message)
            }
        case .file(let path):
            switch await remoteFileContents(sessionId: id, path: path) {
            case .success(let text, let truncated, let version):
                return .fileContents(sessionId: id, path: path, text: text, truncated: truncated, version: version)
            case .failure(let reason, let byteSize, let message):
                return .fileUnavailable(sessionId: id, path: path, reason: reason, byteSize: byteSize, message: message)
            }
        case .transcriptImage(let path):
            switch await remoteTranscriptImage(sessionId: id, path: path) {
            case .success(let data):
                return .fileBytes(sessionId: id, path: path, data: data, byteSize: data.count)
            case .failure(let reason, let byteSize, let message):
                return .fileUnavailable(sessionId: id, path: path, reason: reason, byteSize: byteSize, message: message)
            }
        case .fileBytes(let path, let revision):
            switch await remoteFileBytes(sessionId: id, path: path, revision: revision) {
            case .success(let data):
                return .fileBytes(sessionId: id, path: path, data: data, byteSize: data.count)
            case .failure(let reason, let byteSize, let message):
                return .fileUnavailable(sessionId: id, path: path, reason: reason, byteSize: byteSize, message: message)
            }
        case .fileHistory(let path):
            switch await remoteFileHistory(sessionId: id, path: path) {
            case .success(let entries, let truncated):
                return .fileHistory(sessionId: id, path: path, entries: entries, truncated: truncated)
            case .failure(let reason, let message):
                return .fileHistoryFailed(sessionId: id, path: path, reason: reason, message: message)
            }
        }
    }
}

/// Without a host there is no session to read.
@_spi(Testing) @MainActor
public final class NoRemoteWorktreeInspection: RemoteWorktreeInspecting {
    public init() {}

    public func remoteChangeList(
        sessionId: String, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, base: String?
    ) async -> RemoteChangeListResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
    public func remoteFileDiff(
        sessionId: String, path: String, stage: String?, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, base: String?
    ) async -> RemoteFileDiffResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
    public func remoteFileTree(
        sessionId: String, path: String?, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, includeIgnored: Bool,
        base: String?
    ) async -> RemoteFileTreeResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
    public func remoteCommitFiles(sessionId: String, sha: String) async -> RemoteCommitFilesResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
    public func remoteCommitDiff(sessionId: String, sha: String, path: String) async -> RemoteFileDiffResult {
        .failure(reason: .sessionUnknown, message: nil)
    }
    public func remoteFileContents(sessionId: String, path: String) async -> RemoteFileContentsResult {
        .failure(reason: .sessionUnknown, byteSize: nil, message: nil)
    }
}
