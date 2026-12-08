import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents

/// Which session a wire message is about, and the same message re-addressed.
///
/// `FederatedSessionsProvider` is the only caller: it strips a peer prefix
/// from a client message before forwarding it to the peer, and adds it back
/// to whatever the peer answers. Both enums keep the session id as a plain
/// associated value, so this is a mechanical map with one case per message.
/// A message with no session id (lists, creation, handshake, errors) reports
/// nil and is returned untouched.
extension RemoteClientMessage {
    public var sessionId: String? {
        switch self {
        case .helloAck, .ping, .listSessions, .listWorktrees, .listAgents, .listProjects, .listBranches,
             .createWorktreeSession, .createSession, .console, .device, .portForward, .host, .peerHost, .pushRegistration:
            return nil
        case .subscribe(let id), .unsubscribe(let id), .takeOver(let id), .stop(let id), .queueClear(let id),
             .openSessionTab(let id), .closeSessionTab(let id), .installAdapter(let id),
             .dismissSideQuestion(let id, _), .keepSideQuestion(let id, _, _), .askSideQuestion(let id, _, _):
            return id
        case .permissionDecision(let id, _, _, _), .questionAnswer(let id, _, _), .planResponse(let id, _, _, _),
             .elicitationResponse(let id, _, _, _), .sendPrompt(let id, _, _, _, _, _, _), .searchMentions(let id, _), .setModel(let id, _),
             .setMode(let id, _), .setAutoRun(let id, _), .setConfigOption(let id, _, _), .renameSession(let id, _), .fetchOlder(let id, _, _),
             .queueForceSend(let id, _), .queueRemove(let id, _), .queueRetry(let id, _), .queueEdit(let id, _),
             .queueMove(let id, _, _), .queuePromote(let id, _),
             .listCommitFiles(let id, _), .commitFileDiff(let id, _, _), .listChanges(let id, _, _), .fileDiff(let id, _, _, _, _), .listFiles(let id, _, _, _, _), .readFile(let id, _), .readTranscriptImage(let id, _),
             .readArtifact(let id, _, _),
             .readSkill(let id, _), .resolveReferences(let id, _),
             .readToolTerminal(let id, _), .readSubagent(let id, _), .suggestNextPrompt(let id),
             .visualAidResponse(let id, _, _, _, _, _):
            return id
        }
    }

    public func replacingSessionId(_ new: String) -> RemoteClientMessage {
        switch self {
        case .helloAck, .ping, .listSessions, .listWorktrees, .listAgents, .listProjects, .listBranches,
             .createWorktreeSession, .createSession, .console, .device, .portForward, .host, .peerHost, .pushRegistration:
            return self
        case .subscribe: return .subscribe(sessionId: new)
        case .unsubscribe: return .unsubscribe(sessionId: new)
        case .permissionDecision(_, let requestId, let optionId, let persistScope):
            return .permissionDecision(sessionId: new, requestId: requestId, optionId: optionId, persistScope: persistScope)
        case .questionAnswer(_, let requestId, let answers):
            return .questionAnswer(sessionId: new, requestId: requestId, answers: answers)
        case .visualAidResponse(_, let visualId, let action, let ids, let note, let requestId):
            return .visualAidResponse(sessionId: new, visualId: visualId, action: action, selectedOptionIds: ids, note: note, requestId: requestId)
        case .planResponse(_, let requestId, let action, let reason):
            return .planResponse(sessionId: new, requestId: requestId, action: action, reason: reason)
        case .elicitationResponse(_, let requestId, let action, let content):
            return .elicitationResponse(sessionId: new, requestId: requestId, action: action, content: content)
        case .takeOver: return .takeOver(sessionId: new)
        case .openSessionTab: return .openSessionTab(sessionId: new)
        case .closeSessionTab: return .closeSessionTab(sessionId: new)
        case .installAdapter: return .installAdapter(sessionId: new)
        case .sendPrompt(_, let text, let attachments, let intent, let mentions, let pastedSpans, let scheduledAt):
            return .sendPrompt(sessionId: new, text: text, attachments: attachments, intent: intent,
                               mentions: mentions, pastedSpans: pastedSpans, scheduledAt: scheduledAt)
        case .searchMentions(_, let query): return .searchMentions(sessionId: new, query: query)
        case .stop: return .stop(sessionId: new)
        case .setModel(_, let modelId): return .setModel(sessionId: new, modelId: modelId)
        case .setMode(_, let modeId): return .setMode(sessionId: new, modeId: modeId)
        case .setAutoRun(_, let enabled): return .setAutoRun(sessionId: new, enabled: enabled)
        case .setConfigOption(_, let configId, let value): return .setConfigOption(sessionId: new, configId: configId, value: value)
        case .renameSession(_, let title): return .renameSession(sessionId: new, title: title)
        case .fetchOlder(_, let beforeIndex, let limit):
            return .fetchOlder(sessionId: new, beforeIndex: beforeIndex, limit: limit)
        case .queueForceSend(_, let itemId): return .queueForceSend(sessionId: new, itemId: itemId)
        case .queueRemove(_, let itemId): return .queueRemove(sessionId: new, itemId: itemId)
        case .queueRetry(_, let itemId): return .queueRetry(sessionId: new, itemId: itemId)
        case .queueEdit(_, let itemId): return .queueEdit(sessionId: new, itemId: itemId)
        case .queueClear: return .queueClear(sessionId: new)
        case .queueMove(_, let itemId, let targetItemId):
            return .queueMove(sessionId: new, itemId: itemId, targetItemId: targetItemId)
        case .queuePromote(_, let itemId): return .queuePromote(sessionId: new, itemId: itemId)
        case .listChanges(_, let comparisonMode, let base):
            return .listChanges(sessionId: new, comparisonMode: comparisonMode, base: base)
        case .fileDiff(_, let path, let stage, let comparisonMode, let base):
            return .fileDiff(
                sessionId: new,
                path: path,
                stage: stage,
                comparisonMode: comparisonMode,
                base: base
            )
        case .listFiles(_, let path, let comparisonMode, let includeIgnored, let base):
            return .listFiles(
                sessionId: new, path: path, comparisonMode: comparisonMode, includeIgnored: includeIgnored, base: base)
        case .listCommitFiles(_, let sha): return .listCommitFiles(sessionId: new, sha: sha)
        case .commitFileDiff(_, let sha, let path): return .commitFileDiff(sessionId: new, sha: sha, path: path)
        case .readTranscriptImage(_, let path): return .readTranscriptImage(sessionId: new, path: path)
        case .readArtifact(_, let path, let version): return .readArtifact(sessionId: new, path: path, version: version)
        case .readFile(_, let path): return .readFile(sessionId: new, path: path)
        case .readSkill(_, let command): return .readSkill(sessionId: new, command: command)
        case .resolveReferences(_, let spellings): return .resolveReferences(sessionId: new, spellings: spellings)
        case .readToolTerminal(_, let terminalId): return .readToolTerminal(sessionId: new, terminalId: terminalId)
        case .readSubagent(_, let subagentId): return .readSubagent(sessionId: new, subagentId: subagentId)
        case .suggestNextPrompt: return .suggestNextPrompt(sessionId: new)
        case .askSideQuestion(_, let question, let requestId):
            return .askSideQuestion(sessionId: new, question: question, requestId: requestId)
        case .dismissSideQuestion(_, let requestId): return .dismissSideQuestion(sessionId: new, requestId: requestId)
        // The side session keeps its id: only the provider knows the peer's
        // namespace, and it re-addresses that one itself.
        case .keepSideQuestion(_, let requestId, let side):
            return .keepSideQuestion(sessionId: new, requestId: requestId, sideSessionId: side)
        }
    }
}

extension RemoteServerMessage {
    public var sessionId: String? {
        switch self {
        case .hello, .pong, .identityProof, .console, .device, .portForward, .host, .peerHost, .sessionList, .worktreeList, .agentList, .projectList, .branchList,
             .branchListFailed, .worktreeSessionCreated, .worktreeSessionCreationFailed, .worktreeSessionNeedsRepoHookApproval,
             .sessionCreated, .createSessionFailed:
            return nil
        case .error(_, let sessionId):
            // Conditionally scoped: nil when the error isn't about any one
            // session (most callers), the failing session's id otherwise.
            return sessionId
        case .transcriptSnapshot(let id, _, _, _, _, _, _, _, _), .transcriptDelta(let id, _, _, _, _, _, _),
             .transcriptPage(let id, _, _, _), .stopPending(let id), .permissionRequest(let id, _),
             .permissionResolved(let id, _), .questionRequest(let id, _), .questionResolved(let id, _),
             .planRequest(let id, _), .planResolved(let id, _), .elicitationRequest(let id, _),
             .elicitationResolved(let id, _), .sessionClosed(let id), .promptRejected(let id, _), .visualAidRejected(let id, _, _, _),
             .sessionTabActionSucceeded(let id), .sessionTabActionFailed(let id, _),
             .sessionRenamed(let id, _), .queueState(let id, _), .queueEditRestored(let id, _, _),
             .changeList(let id, _, _, _, _, _, _, _, _, _, _, _), .changeListFailed(let id, _, _),
             .fileDiffResult(let id, _, _, _, _, _), .fileDiffFailed(let id, _, _, _, _),
             .commitFiles(let id, _, _, _), .commitFilesFailed(let id, _, _, _),
             .commitDiffResult(let id, _, _, _, _, _), .commitDiffFailed(let id, _, _, _, _),
             .fileTree(let id, _, _, _), .fileTreeFailed(let id, _, _, _), .fileContents(let id, _, _, _, _),
             .fileUnavailable(let id, _, _, _, _), .fileBytes(let id, _, _, _), .transcriptImage(let id, _, _), .mentionCandidates(let id, _, _),
             .artifactContents(let id, _, _, _, _), .artifactUnavailable(let id, _, _, _, _),
             .referenceSummaries(let id, _),
             .toolTerminal(let id, _, _, _, _, _, _), .subagentTranscript(let id, _, _, _, _), .nextPromptSuggestion(let id, _),
             .turnCaptions(let id, _),
             .sideQuestionStarted(let id, _, _, _), .sideQuestionKept(let id, _, _), .sideQuestionFailed(let id, _, _),
             .fileHistory(let id, _, _, _), .fileHistoryFailed(let id, _, _, _):
            return id
        case .sessionConfig(let cfg):
            return cfg.sessionId
        }
    }

    public func replacingSessionId(_ new: String) -> RemoteServerMessage {
        switch self {
        case .hello, .pong, .identityProof, .console, .device, .portForward, .host, .peerHost, .sessionList, .worktreeList, .agentList, .projectList, .branchList,
             .branchListFailed, .worktreeSessionCreated, .worktreeSessionCreationFailed, .worktreeSessionNeedsRepoHookApproval,
             .sessionCreated, .createSessionFailed:
            return self
        case .error(let message, let sessionId):
            // An error with no session id has nothing to rewrite; leaving it
            // unchanged (rather than adopting `new`) matches every other
            // unscoped case and keeps `replacingSessionId` a no-op on it.
            guard sessionId != nil else { return self }
            return .error(message: message, sessionId: new)
        case .transcriptSnapshot(_, let st, let cd, let m, let firstIndex, let totalCount, let epoch, let revision, let backgroundWork):
            return .transcriptSnapshot(sessionId: new, streamingState: st, canDrive: cd, messages: m,
                                       firstIndex: firstIndex, totalCount: totalCount, epoch: epoch, revision: revision,
                                       hasCancellableBackgroundWork: backgroundWork)
        case .transcriptDelta(_, let st, let cd, let u, let epoch, let revision, let backgroundWork):
            return .transcriptDelta(sessionId: new, streamingState: st, canDrive: cd, upserts: u, epoch: epoch, revision: revision,
                                    hasCancellableBackgroundWork: backgroundWork)
        case .transcriptPage(_, let epoch, let firstIndex, let m):
            return .transcriptPage(sessionId: new, epoch: epoch, firstIndex: firstIndex, messages: m)
        case .stopPending: return .stopPending(sessionId: new)
        case .permissionRequest(_, let p): return .permissionRequest(sessionId: new, payload: p)
        case .permissionResolved(_, let r): return .permissionResolved(sessionId: new, requestId: r)
        case .questionRequest(_, let p): return .questionRequest(sessionId: new, payload: p)
        case .questionResolved(_, let r): return .questionResolved(sessionId: new, requestId: r)
        case .planRequest(_, let p): return .planRequest(sessionId: new, payload: p)
        case .planResolved(_, let r): return .planResolved(sessionId: new, requestId: r)
        case .elicitationRequest(_, let p): return .elicitationRequest(sessionId: new, payload: p)
        case .elicitationResolved(_, let r): return .elicitationResolved(sessionId: new, requestId: r)
        case .sessionClosed: return .sessionClosed(sessionId: new)
        case .promptRejected(_, let reason): return .promptRejected(sessionId: new, reason: reason)
        case .sessionTabActionSucceeded: return .sessionTabActionSucceeded(sessionId: new)
        case .sessionTabActionFailed(_, let message): return .sessionTabActionFailed(sessionId: new, message: message)
        case .visualAidRejected(_, let visualId, let reason, let requestId):
            return .visualAidRejected(sessionId: new, visualId: visualId, reason: reason, requestId: requestId)
        case .sessionConfig(let cfg):
            var rescoped = cfg
            rescoped.sessionId = new
            return .sessionConfig(rescoped)
        case .sessionRenamed(_, let title): return .sessionRenamed(sessionId: new, title: title)
        case .queueState(_, let items): return .queueState(sessionId: new, items: items)
        case .queueEditRestored(_, let itemId, let text):
            return .queueEditRestored(sessionId: new, itemId: itemId, text: text)
        case .changeList(
            _, let ref, let available, let files, let staged, let unstaged, let commits, let truncated, let commitsTruncated,
            let workingTreeTruncated, let operation, let headSHA
        ):
            return .changeList(sessionId: new, comparisonRef: ref, metricsAvailable: available, files: files,
                               staged: staged, unstaged: unstaged, commits: commits, truncated: truncated,
                               commitsTruncated: commitsTruncated, workingTreeTruncated: workingTreeTruncated,
                               operation: operation, headSHA: headSHA)
        case .changeListFailed(_, let reason, let message):
            return .changeListFailed(sessionId: new, reason: reason, message: message)
        case .fileDiffResult(_, let path, let stage, let hunks, let truncated, let metadataNote):
            return .fileDiffResult(sessionId: new, path: path, stage: stage, hunks: hunks, truncated: truncated,
                                   metadataNote: metadataNote)
        case .fileDiffFailed(_, let path, let stage, let reason, let message):
            return .fileDiffFailed(sessionId: new, path: path, stage: stage, reason: reason, message: message)
        case .commitFiles(_, let sha, let files, let truncated):
            return .commitFiles(sessionId: new, sha: sha, files: files, truncated: truncated)
        case .commitFilesFailed(_, let sha, let reason, let message):
            return .commitFilesFailed(sessionId: new, sha: sha, reason: reason, message: message)
        case .commitDiffResult(_, let sha, let path, let hunks, let truncated, let metadataNote):
            return .commitDiffResult(sessionId: new, sha: sha, path: path, hunks: hunks,
                                     truncated: truncated, metadataNote: metadataNote)
        case .commitDiffFailed(_, let sha, let path, let reason, let message):
            return .commitDiffFailed(sessionId: new, sha: sha, path: path, reason: reason, message: message)
        case .fileTree(_, let path, let nodes, let truncated):
            return .fileTree(sessionId: new, path: path, nodes: nodes, truncated: truncated)
        case .fileTreeFailed(_, let path, let reason, let message):
            return .fileTreeFailed(sessionId: new, path: path, reason: reason, message: message)
        case .fileContents(_, let path, let text, let truncated, let version):
            return .fileContents(sessionId: new, path: path, text: text, truncated: truncated, version: version)
        case .fileUnavailable(_, let path, let reason, let byteSize, let message):
            return .fileUnavailable(sessionId: new, path: path, reason: reason, byteSize: byteSize, message: message)
        case .transcriptImage(_, let path, let data):
            return .transcriptImage(sessionId: new, path: path, data: data)
        case .artifactContents(_, let path, let version, let kind, let data):
            return .artifactContents(sessionId: new, path: path, version: version, kind: kind, data: data)
        case .artifactUnavailable(_, let path, let version, let reason, let byteSize):
            return .artifactUnavailable(sessionId: new, path: path, version: version, reason: reason, byteSize: byteSize)
        case .toolTerminal(_, let terminalId, let text, let truncated, let exitCode, let signal, let retained):
            return .toolTerminal(sessionId: new, terminalId: terminalId, text: text, truncated: truncated,
                                 exitCode: exitCode, signal: signal, retained: retained)
        case .subagentTranscript(_, let subagentId, let found, let state, let messages):
            return .subagentTranscript(sessionId: new, subagentId: subagentId, found: found, state: state, messages: messages)
        case .nextPromptSuggestion(_, let text):
            return .nextPromptSuggestion(sessionId: new, text: text)
        case .turnCaptions(_, let captions):
            return .turnCaptions(sessionId: new, captions: captions)
        // The side session keeps its id: only the provider knows the peer's
        // namespace, and it re-addresses that one itself.
        case .sideQuestionStarted(_, let requestId, let side, let start):
            return .sideQuestionStarted(sessionId: new, requestId: requestId, sideSessionId: side, answerStart: start)
        case .sideQuestionKept(_, let requestId, let side):
            return .sideQuestionKept(sessionId: new, requestId: requestId, sideSessionId: side)
        case .sideQuestionFailed(_, let requestId, let message):
            return .sideQuestionFailed(sessionId: new, requestId: requestId, message: message)
        case .fileBytes(_, let path, let data, let byteSize):
            return .fileBytes(sessionId: new, path: path, data: data, byteSize: byteSize)
        case .fileHistory(_, let path, let entries, let truncated):
            return .fileHistory(sessionId: new, path: path, entries: entries, truncated: truncated)
        case .fileHistoryFailed(_, let path, let reason, let message):
            return .fileHistoryFailed(sessionId: new, path: path, reason: reason, message: message)
        case .mentionCandidates(_, let query, let candidates):
            return .mentionCandidates(sessionId: new, query: query, candidates: candidates)
        case .referenceSummaries(_, let entries):
            return .referenceSummaries(sessionId: new, entries: entries)
        }
    }
}
