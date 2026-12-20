import Combine
import Foundation
import Observation

/// Native, app-scoped consumer of the existing federated session feed.
@MainActor @Observable
final class NativePeerSessions {
    @ObservationIgnored let visualChanges = PassthroughSubject<Void, Never>()
    @ObservationIgnored private var visualForms: [String: [UUID: ACPUserInputFormState]] = [:]
    @ObservationIgnored private var visualStatuses: [String: [UUID: ACPVisualAidSendStatus]] = [:]
    @ObservationIgnored private var visualSubmissions: [String: VisualSubmission] = [:]

    @ObservationIgnored private let visualRows: NativePeerRowCache

    private struct VisualSubmission {
        let sessionId: String
        let visualId: UUID
        var completion: CheckedContinuation<Bool, Never>?
    }

    var canAnswerVisuals: Bool {
        selectedPeer?.state.carriesSessions == true && transcript?.canDrive == true && transcript?.isClosed == false
    }

    func visualForm(for visual: ACPVisualAid, sessionId: String) -> ACPUserInputFormState? {
        if let form = visualForms[sessionId]?[visual.id] { return form }
        guard let request = ACPVisualAidQuestionForm.request(for: visual) else { return nil }
        let form = ACPUserInputFormState(request: request)
        visualForms[sessionId, default: [:]][visual.id] = form
        return form
    }

    func visualStatus(for id: UUID, sessionId: String) -> ACPVisualAidSendStatus {
        if let status = visualStatuses[sessionId]?[id] { return status }
        let status = ACPVisualAidSendStatus()
        visualStatuses[sessionId, default: [:]][id] = status
        return status
    }

    func answerVisualAid(_ id: UUID, answer: ACPVisualAid.Answer, sessionId: String) async -> Bool {
        guard selectedSessionId == sessionId, canAnswerVisuals,
              !visualSubmissions.values.contains(where: { $0.sessionId == sessionId && $0.visualId == id }),
              let row = transcript?.messages.first(where: {
                  guard $0.kind == "visualAid", case .visualAid(let visual) = visualRows.row(for: $0) else { return false }
                  return visual.id == id && visual.answer == nil
              }), case .visualAid(let visual) = visualRows.row(for: row), let question = visual.question
        else { return false }
        let action: String
        let ids: [String]
        let note: String?
        switch answer {
        case .answered(let selected, let text, _):
            action = "answer"
            ids = selected
            note = text
        case .dismissed:
            action = "dismiss"
            ids = []
            note = nil
        }
        guard RemoteVisualAidAnswer.answer(to: question, action: action, selectedOptionIds: ids, note: note) != nil else {
            return false
        }
        let requestId = UUID().uuidString
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.finishVisual(requestId, accepted: false)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            visualSubmissions[requestId] = VisualSubmission(sessionId: sessionId, visualId: id, completion: continuation)
            if !routeWhileOnline({ .visualAidResponse(sessionId: $0, visualId: id.uuidString, action: action,
                                                     selectedOptionIds: ids, note: note, requestId: requestId) }) {
                finishVisual(requestId, accepted: false)
            }
        }
    }

    // MARK: - Upstream references

    typealias ReferenceLookup = Result<CodeHostReferenceSummary, CodeHostReferenceFailure>

    /// Per session, the store its user messages read `#N`/`!N` from; replaced
    /// when the host names another repository.
    @ObservationIgnored private var referenceStores: [String: (codeHost: RemoteCodeHost, store: ACPUpstreamReferenceStore)] = [:]
    /// Lookups waiting for the host's `referenceSummaries`, by session and spelling.
    @ObservationIgnored private var referenceWaiters: [String: [String: [CheckedContinuation<ReferenceLookup, Never>]]] = [:]
    nonisolated static let referenceTimeoutMessage = "The host did not answer."

    /// The store the session's user messages read references from, or nil
    /// when its host can't look them up: an older host, or a worktree with no
    /// code host. The host runs `gh`/`glab`; nothing runs here.
    func upstreamReferences(for sessionId: String, codeHost: RemoteCodeHost?) -> ACPUpstreamReferenceStore? {
        guard let codeHost, let remote = CodeHostRemote(codeHost: codeHost) else { return nil }
        if let existing = referenceStores[sessionId], existing.codeHost == codeHost { return existing.store }
        let store = ACPUpstreamReferenceStore(
            worktreeRoot: URL(fileURLWithPath: "/peer/\(sessionId)"),
            environment: .peer(remote: remote) { [weak self] reference in
                await self?.lookUp(reference, sessionId: sessionId)
                    ?? .failure(.other(Self.referenceTimeoutMessage))
            })
        store.resolveRemote()
        referenceStores[sessionId] = (codeHost, store)
        return store
    }

    /// Asks the host and waits for its answer; one request per spelling in flight.
    private func lookUp(_ reference: CodeHostReference, sessionId: String) async -> ReferenceLookup {
        let spelling = reference.spelling
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.answerReferences(sessionId: sessionId, spellings: [spelling], with: .failure(.other(Self.referenceTimeoutMessage)))
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            let asked = referenceWaiters[sessionId]?[spelling] != nil
            referenceWaiters[sessionId, default: [:]][spelling, default: []].append(continuation)
            guard !asked else { return }
            let sent = selectedSessionId == sessionId
                && routeWhileOnline { .resolveReferences(sessionId: $0, spellings: [spelling]) }
            if !sent {
                answerReferences(sessionId: sessionId, spellings: [spelling], with: .failure(.other(Self.peerUnavailableMessage)))
            }
        }
    }

    private func receiveReferenceSummaries(sessionId: String, entries: [RemoteReferenceEntry]) {
        for entry in entries {
            let result: ReferenceLookup? = if let summary = entry.summary {
                .success(summary)
            } else {
                entry.failure.map { .failure($0) }
            }
            if let result { answerReferences(sessionId: sessionId, spellings: [entry.spelling], with: result) }
        }
    }

    private func answerReferences(sessionId: String, spellings: [String], with result: ReferenceLookup) {
        for spelling in spellings {
            guard let waiters = referenceWaiters[sessionId]?.removeValue(forKey: spelling) else { continue }
            for waiter in waiters { waiter.resume(returning: result) }
        }
    }

    private func finishVisual(_ requestId: String, accepted: Bool) {
        guard var submission = visualSubmissions[requestId] else { return }
        let completion = submission.completion
        if accepted {
            // The host can still roll this answer back if its generated prompt fails to send.
            submission.completion = nil
            visualSubmissions[requestId] = submission
        } else {
            visualSubmissions[requestId] = nil
            if completion == nil {
                visualStatus(for: submission.visualId, sessionId: submission.sessionId).error = ACPVisualAidSendStatus.failureMessage
            }
        }
        completion?.resume(returning: accepted)
    }

    private func reconcileVisualSubmissions() {
        for (requestId, submission) in visualSubmissions {
            guard selectedSessionId == submission.sessionId else {
                if submission.completion != nil { finishVisual(requestId, accepted: false) }
                continue
            }
            if submission.completion != nil && !canAnswerVisuals {
                finishVisual(requestId, accepted: false)
                continue
            }
            for row in transcript?.messages ?? [] where row.kind == "visualAid" {
                guard case .visualAid(let visual) = visualRows.row(for: row), visual.id == submission.visualId else { continue }
                if visual.answer != nil {
                    if submission.completion != nil { finishVisual(requestId, accepted: true) }
                } else if submission.completion == nil {
                    finishVisual(requestId, accepted: false)
                }
                break
            }
        }
        visualChanges.send()
    }

    private let federation: FederatedSessionsProvider
    private let peers: @MainActor () -> [RemoteHelloPeer]
    private let comparisonMode: @MainActor () -> AppConfig.Changes.ChangesComparisonMode?
    /// The local "Show ignored or excluded files" setting, which the Files tab follows on a peer too.
    private let showsIgnoredFiles: @MainActor () -> Bool
    /// Whether a peer holds a worktree create for its repo hook instead of
    /// deciding it there.
    private let supportsRepoHookApproval: @MainActor (_ serverId: String) -> Bool
    /// Asks this Mac's user about a hook a peer holds a create for.
    private let decideRepoHook: @MainActor (_ serverId: String, PeerRepoHook, RepoHookApprovalContext) async
        -> RepoHookApprovalDecision
    /// Peer consoles. Selecting one clears the selected session and vice
    /// versa, so the center pane shows exactly one peer surface.
    let consoles: NativePeerConsoles?
    /// Peers' worktrees over the host channel, for peers that serve it.
    let hosts: NativePeerHosts?
    @ObservationIgnored private var downstream: FederatedDownstream?
    @ObservationIgnored private var promptCompletion: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var pendingPromptExpectedIndex: Int?
    private(set) var isFetchingOlderMessages = false
    private(set) var pendingPrompt: PendingPrompt?
    /// Queue items matching the pending prompt at send time, so only a new
    /// item (not a re-pushed older duplicate) confirms the send.
    @ObservationIgnored private var pendingPromptPriorQueueIds: Set<String> = []

    @ObservationIgnored private var suspendedPrompts: [String: SuspendedPrompt] = [:]
    @ObservationIgnored private var composerErrors: [String: String] = [:]

    private struct SuspendedPrompt {
        let prompt: PendingPrompt
        let expectedIndex: Int?
        let priorQueueIds: Set<String>
        var replayEpoch: Int?
        var needsResubscribe = false
        let completion: (@MainActor (Bool) -> Void)?
        /// The session's latest agent issue, for the rejection's reason.
        var agentIssue: RemoteAgentIssue?

        func isConfirmed(by message: RemoteServerMessage) -> Bool {
            switch message {
            case .queueState(_, let items):
                return items.contains { prompt.matches($0) && !priorQueueIds.contains($0.id) }
            case .transcriptSnapshot(_, _, _, let rows, _, _, _, _, _),
                 .transcriptDelta(_, _, _, let rows, _, _, _):
                guard let expectedIndex else { return false }
                return rows.contains { prompt.matches($0) && $0.index >= expectedIndex }
            default: return false
            }
        }
    }

    /// A sent prompt awaiting the host's confirmation, as the host will
    /// echo it back in a queue item or a transcript user row.
    struct PendingPrompt: Equatable {
        let id = UUID()
        let text: String
        let attachments: [NativePeerAttachment]
        let composerDraft: ACPComposerDraft
        let composerRevision: Int
        let epoch: Int?
        var mentions: [RemoteMention] = []
        var pastedSpans: [ACPPastedTextSpan] = []
        /// Sent to an idle session, so the host runs it at once rather than queue it:
        /// the transcript shows it as a pending row until the host's row lands. Otherwise
        /// it shows as a pending queue row until the host lists it.
        var showsInTranscript = false

        /// The queue row it shows as until the host lists it.
        var queued: QueuedPrompt {
            let wire = RemoteQueuedPrompt(id: id.uuidString, text: text, imageCount: attachments.count,
                                          resourceCount: mentions.count, status: "pending", lastError: nil, scheduledAt: nil)
            return QueuedPrompt(id: id, blocks: [.text(RemoteQueueRules.displayText(for: wire))],
                                scheduledAt: nil, status: .pending, lastError: nil)
        }

        func matches(_ item: RemoteQueuedPrompt) -> Bool {
            item.text == text && item.imageCount == attachments.count && item.resourceCount == mentions.count
        }

        /// The host lists images, then mentions, under the user's text. It
        /// labels each image with the file it stored it as, not the name sent,
        /// so an image label matches whatever name follows it.
        func matches(_ row: RemoteWireMessage) -> Bool {
            guard row.kind == "user", let rowText = row.text else { return false }
            let imageLabel = "🖼 "
            let names: [String?] = attachments.map { _ in "" }
            let resources: [String?] = mentions.map { String($0.name.prefix(RemoteMentions.maxNameLength)) }
            let wanted: [String] = RemoteSessionGateway.userRowText(
                text: text, attachmentNames: names, resourceNames: resources
            ).components(separatedBy: "\n\n")
            let got: [String] = rowText.components(separatedBy: "\n\n")
            guard wanted.count == got.count else { return false }
            for (want, have) in zip(wanted, got) {
                if want == imageLabel ? !have.hasPrefix(imageLabel) : want != have { return false }
            }
            return true
        }
    }

    /// `snapshot.attentionRows`, published only when it changes: the sidebar's
    /// attention badge recomputes the whole aggregation when this moves, and most
    /// session pushes leave it alone.
    private(set) var attentionRows: [RemoteSessionSummary] = []
    private(set) var snapshot = NativePeerSidebarSnapshot(groups: [], attentionRows: []) {
        didSet {
            if hasGroups != !snapshot.groups.isEmpty { hasGroups.toggle() }
            if attentionRows != snapshot.attentionRows { attentionRows = snapshot.attentionRows }
            let pages = snapshot.groups.map(NativePeerPage.init)
            if peerPages != pages { peerPages = pages }
        }
    }
    /// Whether any peer is listed. Views that only need this read it instead
    /// of `snapshot`, which changes on every streamed session update.
    private(set) var hasGroups = false
    /// What the sidebar pager draws for each peer, in pairing order. Changes
    /// only when one of these fields does, unlike `snapshot`.
    private(set) var peerPages: [NativePeerPage] = []
    /// The peer worktree shown in the center pane. Set with no selected tab
    /// when the worktree has none open. Setting one makes its peer the
    /// active peer and remembers it as that peer's last worktree.
    private(set) var selectedWorktree: NativePeerWorktreeSelection? {
        didSet {
            guard let selectedWorktree else { return }
            if activePeerServerId != selectedWorktree.serverId { activePeerServerId = selectedWorktree.serverId }
            lastWorktrees[selectedWorktree.serverId] = selectedWorktree.worktreeId
        }
    }
    /// The peer whose sidebar page is on screen. It outlives the selection:
    /// an offline peer's page, or one with no worktrees, still owns the
    /// center pane. Only `leavePeer()` and the peer being forgotten end it.
    private(set) var activePeerServerId: String?
    /// The worktree last selected on each peer during this app run.
    @ObservationIgnored private var lastWorktrees: [String: String] = [:]
    /// The selected worktree's tabs as of the last snapshot, so a tab the
    /// host closes can be replaced by its neighbour.
    @ObservationIgnored private var selectedWorktreeTabs: [NativePeerTab] = []
    /// The tab last used in each worktree during this app run.
    @ObservationIgnored private var lastTabs: [NativePeerWorktreeSelection: NativePeerTab] = [:]
    /// The documents, histories and reviews opened as tabs in each worktree
    /// during this app run. They outlive switching tabs, which resets the workspace.
    private var localTabsByWorktree: [NativePeerWorktreeSelection: [NativePeerCenterTab]] = [:]
    /// The host's tabs in the order they were dragged to on this Mac, by
    /// worktree. The host keeps its own order.
    private var hostTabOrders: [NativePeerWorktreeSelection: [NativePeerTab]] = [:]
    /// A review tab, by the worktree whose strip holds it: two hosts with a
    /// checkout at the same path share their review session ids.
    private struct ReviewTabKey: Hashable {
        let worktree: NativePeerWorktreeSelection
        let sessionID: String
    }
    /// A review tab's title, as its opener named it.
    private var reviewTabTitles: [ReviewTabKey: String] = [:]
    /// What each review tab shows, so its view stays alive while another tab
    /// is selected.
    private var reviewTabSelections: [ReviewTabKey: NativePeerReviewSelection] = [:]
    /// A commit tab, by the worktree whose strip holds it.
    private struct CommitTabKey: Hashable {
        let worktree: NativePeerWorktreeSelection
        let sha: String
    }
    /// A commit tab's title, as its opener named it.
    private var commitTabTitles: [CommitTabKey: String] = [:]
    /// The attached tab: only this session is subscribed, only this console
    /// has a viewer.
    private(set) var selectedSessionId: String?
    private(set) var transcript: NativePeerTranscript? {
        didSet {
            if transcript?.sessionId != oldValue?.sessionId { resetNextPromptSuggestion() }
            guard transcript?.sessionId != toolTerminals?.sessionId else { return }
            toolTerminals?.stop()
            subagents?.stop()
            subagents = transcript.map { makeSubagents($0.sessionId) }
            toolTerminals = transcript.map { makeToolTerminals($0.sessionId) }
        }
    }
    /// The selected session's tool-call terminals, read while their cards are expanded.
    private(set) var toolTerminals: NativePeerToolTerminals?
    /// The selected session's subagent transcripts, read while their rows are expanded.
    private(set) var subagents: NativePeerSubagents?

    // MARK: - Next-prompt suggestion

    /// The host's guess at the selected session's next prompt, offered as the
    /// composer's ghost text as a local session offers its own.
    private(set) var nextPromptSuggestion: String?
    /// Whether this Mac's settings show next-prompt suggestions.
    @ObservationIgnored var suggestsNextPrompts: () -> Bool = { true }
    /// The finished turn a suggestion was asked for: one request per turn.
    @ObservationIgnored private var suggestionTurn: SuggestionTurn?

    /// A transcript's latest turn: its row count and newest row. Unlike the
    /// message generation, a page of older rows leaves it alone.
    private struct SuggestionTurn: Equatable {
        let totalCount: Int
        let lastIndex: Int?

        init(_ transcript: NativePeerTranscript) {
            totalCount = transcript.totalCount
            lastIndex = transcript.messages.last?.index
        }
    }

    /// The suggestion the composer shows, while this Mac's settings show them.
    var offeredNextPromptSuggestion: String? {
        suggestsNextPrompts() ? nextPromptSuggestion : nil
    }
    /// Set when the composer dismissed the asked generation's suggestion, so
    /// a reply still in flight does not bring it back.
    @ObservationIgnored private var suggestionDismissed = false

    /// Asks once per finished transcript for a suggestion, and drops one the
    /// transcript has moved past.
    private func refreshNextPromptSuggestion() {
        guard let transcript else { return }
        let turn = SuggestionTurn(transcript)
        if nextPromptSuggestion != nil, transcript.streamingState != "idle" || turn != suggestionTurn {
            nextPromptSuggestion = nil
        }
        guard turn != suggestionTurn, suggestsNextPrompts(), transcript.streamingState == "idle",
              transcript.canDrive, transcript.pendingPermission == nil, transcript.pendingQuestion == nil,
              transcript.pendingPlan == nil, transcript.pendingElicitation == nil,
              let peer = selectedPeer, peer.state.carriesSessions,
              // Only hosts that advertise the request get it: an older one fails to decode it.
              federation.peerSupports(HostProtocolCapability.sessionsNextPromptV1, serverId: peer.serverId),
              routeWhileOnline({ .suggestNextPrompt(sessionId: $0) })
        else { return }
        suggestionTurn = turn
        suggestionDismissed = false
    }

    /// Hands the suggestion to the composer accepting it, once.
    func takeNextPromptSuggestion() -> String? {
        defer { nextPromptSuggestion = nil }
        return offeredNextPromptSuggestion
    }

    func dismissNextPromptSuggestion() {
        nextPromptSuggestion = nil
        suggestionDismissed = true
    }

    private func resetNextPromptSuggestion() {
        nextPromptSuggestion = nil
        suggestionTurn = nil
        suggestionDismissed = false
    }

    private func makeSubagents(_ sessionId: String) -> NativePeerSubagents {
        NativePeerSubagents(
            sessionId: sessionId,
            parentStates: { [weak self] in
                guard let self, let transcript, transcript.sessionId == sessionId else { return [:] }
                return Dictionary(transcript.messages.compactMap(\.subagent).map { ($0.id, $0.state) },
                                  uniquingKeysWith: { _, newer in newer })
            },
            canRead: { [weak self] in
                guard let self, let peer = selectedPeer else { return false }
                return federation.peerSupports(PeerSubagentCapability.v1, serverId: peer.serverId)
            },
            read: { [weak self] subagentId in
                // Only hosts that advertise the request get it: an older one fails to decode it.
                guard let self, selectedSessionId == sessionId, let peer = selectedPeer, peer.state.carriesSessions,
                      federation.peerSupports(PeerSubagentCapability.v1, serverId: peer.serverId)
                else { return false }
                return routeWhileOnline { .readSubagent(sessionId: $0, subagentId: subagentId) }
            }
        )
    }

    private func makeToolTerminals(_ sessionId: String) -> NativePeerToolTerminals {
        NativePeerToolTerminals(
            sessionId: sessionId,
            calls: { [weak self] in
                guard let self, let transcript, transcript.sessionId == sessionId else { return [] }
                // An expanded child's calls run in the same host's terminals.
                return transcript.messages.compactMap { message in
                    guard message.kind == "toolCall", case .toolCall(let call) = visualRows.row(for: message) else { return nil }
                    return call
                } + (subagents?.toolCalls() ?? [])
            },
            read: { [weak self] terminalId in
                // Only hosts that advertise the request get it: an older one fails to decode it.
                guard let self, selectedSessionId == sessionId, let peer = selectedPeer, peer.state.carriesSessions,
                      federation.peerSupports(PeerToolTerminalCapability.v1, serverId: peer.serverId)
                else { return false }
                return routeWhileOnline { .readToolTerminal(sessionId: $0, terminalId: terminalId) }
            }
        )
    }
    @ObservationIgnored private var composerStates: [String: ACPComposerState] = [:]

    func composerState(for sessionId: String) -> ACPComposerState {
        // Federated session IDs already include their peer's identity.
        let key = sessionId
        if let state = composerStates[key] { return state }
        let state = ACPComposerState()
        composerStates[key] = state
        return state
    }

    var draft = "" {
        didSet {
            guard let selectedSessionId else { return }
            let composer = composerState(for: selectedSessionId)
            let current = composer.draft
            guard current.plainText != draft else { return }
            if !current.isEmpty, draft.hasPrefix(current.plainText) {
                let suffix = String(draft.dropFirst(current.plainText.count))
                composer.replaceDraft(.init(segments: current.segments + [.text(suffix)]))
            } else {
                composer.replaceDraft(.init(segments: draft.isEmpty ? [] : [.text(draft)]))
            }
        }
    }
    /// Images staged for the next prompt. Kept, like the draft, until the
    /// host confirms the send.
    private(set) var attachments: [NativePeerAttachment] = []
    /// Mentions picked for the next prompt. One whose `@name` the user
    /// deletes from the draft is left out of the send.
    private(set) var mentions: [RemoteMention] = []
    /// The host's answer to the latest `searchMentions`.
    private(set) var mentionCandidates: [RemoteMention] = []
    /// The query `mentionCandidates` answers. It trails the typed query
    /// until the host replies, and a pick must wait for it to catch up.
    private(set) var mentionCandidatesQuery: String?
    /// The query whose answer `mentionCandidates` waits for; older answers
    /// are dropped.
    @ObservationIgnored private var mentionQuery: String?
    /// Queue Edit text the host restored after the user left that session,
    /// put back into the draft when the session is selected again.
    @ObservationIgnored private var restoredDrafts: [String: String] = [:]
    private(set) var deliveryError: String?
    static let peerUnavailableMessage = FederatedSessionsProvider.peerUnavailableMessage
    private(set) var newSession: NativePeerNewSession?
    /// Session tabs the host was asked to close. Each stays in the strip
    /// until the host's session list drops it, or the host refuses.
    private(set) var closingSessionIds: Set<String> = []
    /// Why the host refused the last tab close, until dismissed. Separate
    /// from `sessionTabError`, which the Agent rail shows for opens.
    var tabCloseError: String?
    /// A session the peer just created or opened for us, selected once the
    /// peer's session list reports it as an open tab.
    @ObservationIgnored private var pendingSessionId: String?
    /// The prompt an Open in Agent handoff puts in the composer of the session its sheet creates.
    @ObservationIgnored private var newSessionPrompt: (sheet: UUID, text: String)?
    /// Why the peer refused to open a tab.
    private(set) var sessionTabError: String?
    /// Open requests awaiting the peer's reply, per session. Replies arrive
    /// in request order, so only the last one answers the current attempt.
    @ObservationIgnored private var tabOpensInFlight: [String: Int] = [:]
    private(set) var workspace = NativePeerWorkspace()
    /// Host files' editor buffers, created as their editor first shows.
    @ObservationIgnored private var hostFileBuffers: [NativePeerHostFile: EditorBuffer] = [:] {
        didSet { hostFileBufferRevision &+= 1 }
    }
    /// Observable stand-in for `hostFileBuffers`' membership, which changes while views render.
    private var hostFileBufferRevision = 0
    /// Why a host refused to follow a file it served: the file opens read-only.
    private var hostFileRefusals: [NativePeerHostFile: String] = [:]
    /// A host review opened over the center pane, as a document is.
    private(set) var openedReview: NativePeerReviewSelection?
    /// Bumped each time a review is opened or its tab selected, so a review
    /// kept mounted behind other tabs reads the host again when it returns.
    private(set) var reviewOpenings = 0
    /// Host run failures dismissed from the tab bar's activity pill; the host
    /// keeps its failed records, so the peer remembers what it put away.
    var dismissedRunFailureIDs: Set<String> = []
    /// The Agents tab's follow-up drafts, by federated session id.
    var railFollowUps: [String: AgentSidebarFollowUpDraft] = [:]
    /// A host commit opened in the commit editor over the center pane.
    private(set) var openedCommitEditor: NativePeerCommitEditorSelection?
    /// A host worktree's conflicted file opened in the merge editor over the center pane.
    private(set) var openedMergeConflict: NativePeerMergeConflictSelection?
    /// A host file's history opened over the center pane, its selected row's diff the open document.
    private(set) var openedFileHistory: NativePeerFileHistory?
    /// A host commit opened as a tab, its selected file's diff the open document.
    private(set) var openedCommit: NativePeerCommit?
    /// A host run's forwarded endpoint opened in the web preview over the
    /// center pane. Its browser closes when it stops showing.
    private(set) var openedWebPreview: NativePeerWebPreview? {
        didSet { if oldValue?.browser !== openedWebPreview?.browser { oldValue?.browser.close() } }
    }
    /// A checkpoint the transcript asked to restore, until the right pane takes it.
    private(set) var pendingCheckpointRestore: CheckpointID?
    /// The selected row's worktree summary when changes were last requested.
    /// Peers re-send it with every session list, so a change here is the
    /// cue that the agent touched the worktree.
    @ObservationIgnored private var workspaceSummary: RemoteWorktreeSummary?
    /// The selected group's host record when changes were last requested: a
    /// change to it is the cue to re-read an idle worktree.
    @ObservationIgnored private var workspaceHostSnapshot: WorktreeSnapshot?
    /// Bumped whenever the workspace is reset, so a host-channel answer to a
    /// read sent before then is dropped.
    @ObservationIgnored private var workspaceEpoch = 0
    /// Whether a root `listFiles` request is currently awaiting a reply.
    /// `workspace.beginRootLoad()` only distinguishes "never loaded" from
    /// "loaded"; once loaded it permits sending on every call, so this is
    /// the only thing that stops a second refresh from racing the first
    /// past the peer's in-flight request dedup, which would silently drop it.
    @ObservationIgnored private var fileTreeRequestInFlight = false
    /// Set when a summary change asks for the root file tree while one is
    /// already in flight — either blocked by `beginRootLoad()` returning
    /// false (never loaded yet) or by `fileTreeRequestInFlight` (already
    /// loaded, refreshing). Without this the reply that eventually lands
    /// would look current even though a later edit already invalidated it.
    /// Cleared once the retry it queues has been sent.
    @ObservationIgnored private var fileTreeRequestOutdated = false
    /// Same pair as `fileTreeRequestInFlight`/`fileTreeRequestOutdated`, for
    /// `listChanges`: `requestChanges()` has no equivalent to
    /// `beginRootLoad()`'s loaded/not-loaded gate, so without this every
    /// summary change would fire its own request and the peer's in-flight
    /// dedup would silently drop all but the first.
    @ObservationIgnored private var changesRequestInFlight = false
    @ObservationIgnored private var changesRequestOutdated = false
    /// "Load older"'s pages, and the one being read; see `olderCommits`.
    private var olderCommitPages: OlderCommitPages?
    private var olderCommitsLoad: (epoch: Int, cursor: String)?
    /// Each worktree's picked comparison base; see `comparisonBase`.
    private var comparisonBases: [NativePeerWorktreeSelection: String] = [:]
    @ObservationIgnored private var changesPollInFlight = false
    /// Documents (by their own identity, not just "the open one") with a
    /// `readFile`/`fileDiff` request currently outstanding. Keyed per
    /// document, not a single flag, because switching away from a document
    /// before its reply arrives and then back to it (A→B→A) leaves that
    /// original request outstanding on the peer under the same dedup key a
    /// fresh one would use — a single scalar can't tell "opening A is a
    /// brand-new request" from "opening A again means waiting on the one
    /// still out there."
    @ObservationIgnored private var documentRequestsInFlight: Set<NativePeerWorkspace.Document> = []
    /// Set when the *currently open* document's request is skipped because
    /// one is already in `documentRequestsInFlight`. Cleared once the retry
    /// it queues has been sent.
    @ObservationIgnored private var documentRequestOutdated = false
    /// The sides the open image diff was last read with, so a changes reply that moves them reads it again.
    @ObservationIgnored private var imageDiffRead: (document: NativePeerWorkspace.Document, plan: NativePeerWorkspace.ImageDiffPlan)?

    init(
        federation: FederatedSessionsProvider,
        peers: @escaping @MainActor () -> [RemoteHelloPeer],
        decodeVisualRow: @escaping (RemoteWireMessage) -> NativePeerRow = NativePeerRow.init(message:),
        comparisonMode: @escaping @MainActor () -> AppConfig.Changes.ChangesComparisonMode? = { nil },
        showsIgnoredFiles: @escaping @MainActor () -> Bool = { false },
        consoles: NativePeerConsoles? = nil,
        hosts: NativePeerHosts? = nil,
        supportsRepoHookApproval: @escaping @MainActor (_ serverId: String) -> Bool = { _ in false },
        decideRepoHook: @escaping @MainActor (_ serverId: String, PeerRepoHook, RepoHookApprovalContext) async
            -> RepoHookApprovalDecision = { _, _, _ in .skip }
    ) {
        self.federation = federation
        self.peers = peers
        self.visualRows = NativePeerRowCache(decodeRow: decodeVisualRow)
        self.comparisonMode = comparisonMode
        self.showsIgnoredFiles = showsIgnoredFiles
        self.supportsRepoHookApproval = supportsRepoHookApproval
        self.decideRepoHook = decideRepoHook
        self.consoles = consoles
        self.hosts = hosts
        consoles?.onListChanged = { [weak self] in self?.rebuildSnapshot() }
        consoles?.onOpened = { [weak self] in self?.selectConsole(serverId: $0, consoleId: $1) }
        hosts?.onChange = { [weak self] in self?.rebuildSnapshot() }
        hosts?.onRunsChanged = { [weak consoles] in consoles?.refresh(serverId: $0) }
        hosts?.onForwardStopped = { [weak self] key in
            guard let self, let preview = openedWebPreview,
                  preview.serverId == key.serverId, preview.runID == key.runID else { return }
            openedWebPreview = nil
        }
    }

    /// Each peer's git metrics of its worktrees, by worktree id, as its
    /// worktree list last carried them: an idle row's diff stats and commits.
    @ObservationIgnored private var worktreeMetrics: [String: [String: RemoteWorktreeOption]] = [:]

    /// Reads `serverId`'s worktree list again for its idle rows' metrics.
    /// A peer that does not answer keeps the metrics it sent before.
    func readWorktreeMetrics(serverId: String) {
        guard let downstream else { return }
        _ = federation.request(.listWorktrees, toPeer: serverId, from: downstream) { [weak self] reply in
            guard let self, case .worktreeList(let options) = reply else { return }
            let metrics = Dictionary(options.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard worktreeMetrics[serverId] != metrics else { return }
            worktreeMetrics[serverId] = metrics
            rebuildSnapshot()
        }
    }

    /// Only the sidebar model: console lists change nothing a selected
    /// session depends on, so the rest of `refresh()` is not needed.
    private func rebuildSnapshot() {
        guard downstream != nil else { return }
        snapshot = .build(
            peers: peers(), rows: federation.peerSessionSummaries,
            consoles: consoles?.consoles ?? [:], projects: federation.peerProjects,
            hostWorktrees: hosts?.worktrees ?? [:], worktreeMetrics: worktreeMetrics
        )
        let openSessionIds = Set(snapshot.groups.flatMap(\.sessions).filter(\.isActive).map(\.id))
        closingSessionIds.formIntersection(openSessionIds)
        reconcileSelectedTab()
        reconcileActivePeer()
        guard selectedTab == nil else { return }
        if !canReadWorkspace {
            // The host channel is not ready (yet, or any more): read the
            // worktree again once it is.
            workspaceHostSnapshot = nil
        } else if selectedWorktreeGroup?.host?.snapshot != workspaceHostSnapshot {
            // Ready again, or the host changed the worktree. `requestChanges`
            // records the snapshot, so this reloads once per change.
            reloadWorkspace()
        }
    }

    var selectedTab: NativePeerTab? {
        if let selectedSessionId { return .session(selectedSessionId) }
        return consoles?.viewer.map { .console($0.consoleId) }
    }

    /// Whether a peer covers the center pane: one of its worktrees or tabs,
    /// or its page with nothing selected. The local selection stays set
    /// underneath but is not what the user sees.
    var coversCenterPane: Bool { activePeerServerId != nil || selectedWorktree != nil || selectedTab != nil }

    /// The active peer's group, while it is still paired.
    var activePeer: NativePeerGroup? {
        activePeerServerId.flatMap { id in snapshot.groups.first { $0.serverId == id } }
    }

    /// Shows `serverId`'s page: the worktree last selected there during this
    /// run if the peer still lists it, else its first, else nothing selected.
    /// A worktree already selected on that peer stays as it is.
    func openPeer(serverId: String) {
        if activePeerServerId != serverId { activePeerServerId = serverId }
        if selectedWorktree?.serverId == serverId { return }
        if let target = restorableWorktree(on: serverId) {
            selectWorktree(target)
        } else {
            clearSelection()
        }
    }

    /// Hands the center pane back to the local selection.
    func leavePeer() {
        clearSelection()
        activePeerServerId = nil
    }

    private func restorableWorktree(on serverId: String) -> NativePeerWorktreeSelection? {
        let worktrees = worktrees(on: serverId)
        let id = lastWorktrees[serverId].flatMap { last in worktrees.first { $0.id == last }?.id } ?? worktrees.first?.id
        return id.map { NativePeerWorktreeSelection(serverId: serverId, worktreeId: $0) }
    }

    /// Keeps the active page honest as peers come and go: a forgotten peer
    /// gives the center pane back, and one that reconnects while its page
    /// shows nothing picks up its last worktree again. The roster lists a
    /// disconnected peer too, so only forgetting it removes it.
    private func reconcileActivePeer() {
        guard let serverId = activePeerServerId else { return }
        guard let group = snapshot.groups.first(where: { $0.serverId == serverId }) else {
            leavePeer()
            return
        }
        guard group.state.carriesSessions, selectedWorktree == nil, selectedTab == nil, pendingSessionId == nil,
              let last = lastWorktrees[serverId], worktrees(on: serverId).contains(where: { $0.id == last })
        else { return }
        selectWorktree(NativePeerWorktreeSelection(serverId: serverId, worktreeId: last))
    }

    private func worktrees(on serverId: String) -> [NativePeerWorktreeGroup] {
        snapshot.groups.first { $0.serverId == serverId }?.repos(ordering: .manual).flatMap(\.worktrees) ?? []
    }

    private func worktree(_ selection: NativePeerWorktreeSelection) -> NativePeerWorktreeGroup? {
        worktrees(on: selection.serverId).first { $0.id == selection.worktreeId }
    }

    /// Opens the tab last used in the worktree, else its first tab, else
    /// nothing: the center pane shows the worktree's empty state.
    func selectWorktree(_ selection: NativePeerWorktreeSelection) {
        guard let worktree = worktree(selection) else { return }
        openedReview = nil
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedFileHistory = nil
        openedCommit = nil
        openedWebPreview = nil
        let tabs = orderedHostTabs(worktree.tabs, in: selection)
        if let tab = lastTabs[selection].flatMap({ tabs.contains($0) ? $0 : nil }) ?? tabs.first {
            selectTab(tab, in: selection)
        } else {
            clearSelection()
            selectedWorktree = selection
            reloadWorkspace()
        }
    }

    /// Selects the worktree the host knows as `worktreeID`, as a worktree
    /// notice's click does. Nothing happens once the host no longer lists it,
    /// or while it is already selected: re-selecting its tab would toggle it.
    func selectHostWorktree(serverId: String, worktreeID: String) {
        guard let group = worktrees(on: serverId).first(where: { $0.peerWorktreeId == worktreeID }) else { return }
        let selection = NativePeerWorktreeSelection(serverId: serverId, worktreeId: group.id)
        guard selectedWorktree != selection else { return }
        selectWorktree(selection)
    }

    func selectTab(_ tab: NativePeerTab, in selection: NativePeerWorktreeSelection) {
        switch tab {
        case .session(let id): select(id)
        case .console(let id): selectConsole(serverId: selection.serverId, consoleId: id)
        }
    }

    /// The selected worktree's tabs opened on this Mac, after its host tabs.
    var localTabs: [NativePeerCenterTab] {
        selectedWorktree.flatMap { localTabsByWorktree[$0] } ?? []
    }

    var documentTabs: [NativePeerWorkspace.Document] {
        localTabs.compactMap { if case .document(let document) = $0 { document } else { nil } }
    }

    func reviewTabTitle(_ sessionID: String) -> String {
        selectedWorktree.flatMap { reviewTabTitles[ReviewTabKey(worktree: $0, sessionID: sessionID)] } ?? "Review"
    }

    /// Every open review tab, in any worktree. Their views stay mounted, so
    /// an unsent comment survives selecting another tab.
    var reviewTabs: [NativePeerReviewSelection] {
        localTabsByWorktree.flatMap { worktree, tabs in
            tabs.compactMap {
                if case .review(let sessionID) = $0 {
                    reviewTabSelections[ReviewTabKey(worktree: worktree, sessionID: sessionID)]
                } else { nil }
            }
        }
        .sorted { $0.tabKey < $1.tabKey }
    }

    /// The local tab on screen: the open review, history or document when it
    /// is one of the tabs, and no commit editor or preview covers it.
    var activeLocalTab: NativePeerCenterTab? {
        guard openedCommitEditor == nil, openedMergeConflict == nil, openedWebPreview == nil else { return nil }
        let shown: NativePeerCenterTab? = if let review = openedReview {
            .review(sessionID: review.sessionID)
        } else if let history = openedFileHistory {
            .fileHistory(path: history.path)
        } else if let commit = openedCommit {
            .commit(sha: commit.sha)
        } else {
            workspace.document.map(NativePeerCenterTab.document)
        }
        return shown.flatMap { localTabs.contains($0) ? $0 : nil }
    }

    /// The strip's tabs in order, and the one on screen.
    var centerTabs: [NativePeerCenterTab] {
        (selectedWorktree.map { orderedHostTabs(selectedWorktreeGroup?.tabs ?? [], in: $0) } ?? [])
            .map(NativePeerCenterTab.host) + localTabs
    }
    var activeCenterTab: NativePeerCenterTab? {
        activeLocalTab ?? selectedTab.map(NativePeerCenterTab.host)
    }

    private func noteLocalTab(_ tab: NativePeerCenterTab) {
        guard let selection = selectedWorktree else { return }
        localTabsByWorktree[selection] = NativePeerCenterTab.opening(tab, in: localTabsByWorktree[selection] ?? [])
    }

    /// Opens `document` as a tab of the selected worktree, or returns to its tab.
    @discardableResult
    func openDocumentTab(_ document: NativePeerWorkspace.Document) -> Bool {
        guard makeWorkspaceReadable() else { return false }
        // Opened without a position: the editor keeps its own.
        hostFileReveal = nil
        // Choosing a tab outranks a history or commit over it, even one on this document.
        openedFileHistory = nil
        openedCommit = nil
        // An open already in flight for it still leaves it the open document.
        guard open(document) || workspace.document == document else { return false }
        noteLocalTab(.document(document))
        return true
    }

    /// Whether the selected worktree's changes and files can be read, after
    /// leaving a console tab, which reads nothing, for the worktree's session,
    /// else for the host's own channel.
    private func makeWorkspaceReadable() -> Bool {
        guard let selection = selectedWorktree else { return false }
        guard !canReadWorkspace else { return true }
        if let session = selectedWorktreeGroup?.tabs.first(where: {
            if case .session = $0 { true } else { false }
        }) {
            selectTab(session, in: selection)
        } else if selectedWorktreeGroup?.host != nil, hosts?.canRead(serverId: selection.serverId) == true {
            clearSelection()
            selectedWorktree = selection
            reloadWorkspace()
        } else {
            return false
        }
        return true
    }

    func commitTabTitle(_ sha: String) -> String {
        selectedWorktree.flatMap { commitTabTitles[CommitTabKey(worktree: $0, sha: sha)] } ?? String(sha.prefix(7))
    }

    /// Opens host commit `sha` as a tab, or returns to its tab: its files
    /// beside the selected one's diff, the first file's until one is picked.
    func openCommitTab(sha: String, title: String? = nil) {
        guard makeWorkspaceReadable(), let selection = selectedWorktree else { return }
        openedReview = nil
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedFileHistory = nil
        openedWebPreview = nil
        if let title { commitTabTitles[CommitTabKey(worktree: selection, sha: sha)] = title }
        noteLocalTab(.commit(sha: sha))
        if openedCommit?.sha != sha {
            openedCommit = NativePeerCommit(sha: sha)
            closeDocument()
        }
        loadCommitFiles(sha: sha)
        showCommitFile(sha: sha)
    }

    /// Shows `path`'s diff in the open commit tab.
    func selectCommitFile(_ path: String) {
        guard let commit = openedCommit else { return }
        openedCommit?.selectedPath = path
        open(.commitDiff(path: path, sha: commit.sha))
    }

    /// Opens the open commit tab's file once its files are listed, unless it already shows.
    private func showCommitFile(sha: String) {
        guard let commit = openedCommit, commit.sha == sha,
              case .loaded(let loaded)? = workspace.commitFiles[sha],
              let path = commit.fileToShow(in: loaded.files),
              workspace.document != .commitDiff(path: path, sha: sha)
        else { return }
        selectCommitFile(path)
    }

    /// Opens `path`'s history as a tab, read again from the host.
    func openFileHistoryTab(path: String) {
        openFileHistory(path: path)
        guard openedFileHistory?.path == path else { return }
        noteLocalTab(.fileHistory(path: path))
    }

    /// Opens host review `sessionID` as a tab, read again from the host.
    /// Opens the selected host worktree's Review Changes tab, as the local
    /// Prepare card and prompt cards do; nothing when `worktreeID` names
    /// another worktree or the host reviews none.
    func openReviewChangesTab(worktreeID: String? = nil) {
        guard let target = hostGitTarget, hosts?.servesReviews(serverId: target.serverId) == true else { return }
        let worktree = target.worktree.snapshot.worktree
        guard worktreeID.map({ $0 == worktree.id }) ?? true else { return }
        let session = ReviewDraftSessionID.localChanges(
            worktreeID: worktree.id, worktreePath: worktree.path, scope: .all
        ).rawValue
        openReviewTab(session, title: "Review Changes", serverId: target.serverId, worktree: target.worktree)
    }

    func openReviewTab(_ sessionID: String, title: String? = nil, serverId: String, worktree: PeerHostWorktree) {
        openReview(sessionID, serverId: serverId, worktree: worktree)
        guard let selection = selectedWorktree else { return }
        let key = ReviewTabKey(worktree: selection, sessionID: sessionID)
        if let title { reviewTabTitles[key] = title }
        reviewTabSelections[key] = openedReview
        noteLocalTab(.review(sessionID: sessionID))
    }

    /// Closes `tab` in `selection`'s tabs: as `closeLocalTab` while it is
    /// selected, else only from its list.
    func closeLocalTab(_ tab: NativePeerCenterTab, in selection: NativePeerWorktreeSelection) {
        guard selection != selectedWorktree else { return closeLocalTab(tab) }
        let remaining = NativePeerCenterTab.closing(tab, in: localTabsByWorktree[selection] ?? []).remaining
        localTabsByWorktree[selection] = remaining.isEmpty ? nil : remaining
    }

    /// `tabs`, the host's tabs of `selection`, in the order dragged to here.
    func orderedHostTabs(_ tabs: [NativePeerTab], in selection: NativePeerWorktreeSelection) -> [NativePeerTab] {
        NativePeerCenterTab.ordered(tabs, by: hostTabOrders[selection])
    }

    /// Drops `moved` onto `target`'s place, as a local tab drag does: a host
    /// tab among the host's tabs, a tab opened here among those.
    func moveCenterTab(_ moved: NativePeerCenterTab, onto target: NativePeerCenterTab) {
        guard let selection = selectedWorktree else { return }
        switch (moved, target) {
        case (.host(let moved), .host(let target)):
            let tabs = orderedHostTabs(selectedWorktreeGroup?.tabs ?? [], in: selection)
            let reordered = NativePeerCenterTab.moving(moved, onto: target, in: tabs)
            hostTabOrders[selection] = reordered
            selectedWorktreeTabs = reordered
        case (.host, _), (_, .host):
            return
        default:
            localTabsByWorktree[selection] = NativePeerCenterTab.moving(moved, onto: target, in: localTabs)
        }
    }

    /// Closes a local tab. The one on screen hands over to its neighbour, or
    /// to the session underneath.
    func closeLocalTab(_ tab: NativePeerCenterTab) {
        guard let selection = selectedWorktree else { return }
        let wasActive = activeLocalTab == tab
        let (remaining, next) = NativePeerCenterTab.closing(tab, in: localTabsByWorktree[selection] ?? [])
        localTabsByWorktree[selection] = remaining.isEmpty ? nil : remaining
        if case .review(let sessionID) = tab {
            let key = ReviewTabKey(worktree: selection, sessionID: sessionID)
            reviewTabSelections[key] = nil
            reviewTabTitles[key] = nil
        }
        if case .commit(let sha) = tab {
            commitTabTitles[CommitTabKey(worktree: selection, sha: sha)] = nil
        }
        guard wasActive else { return }
        openedReview = nil
        openedFileHistory = nil
        openedCommit = nil
        if let next {
            selectCenterTab(next)
        } else {
            closeDocument()
        }
    }

    /// The history's own close: its tab when it has one.
    func closeFileHistoryTab() {
        guard let history = openedFileHistory else { return }
        if localTabs.contains(.fileHistory(path: history.path)) {
            closeLocalTab(.fileHistory(path: history.path))
        } else {
            closeFileHistory()
        }
    }

    /// The review's own close: its tab when it has one.
    func closeReviewTab() {
        guard let review = openedReview else { return }
        if localTabs.contains(.review(sessionID: review.sessionID)) {
            closeLocalTab(.review(sessionID: review.sessionID))
        } else {
            closeReview()
        }
    }

    /// Follows the host's stash list into the selected worktree's stash diff
    /// tabs and the open document, all at once, so a dropped stash hands over
    /// to a neighbour already on its new ref.
    func followStashes(_ listed: [GitStash]) {
        follow { NativePeerCenterTab.followingStashes($0, showing: $1, listed: listed) }
    }

    /// Closes the tabs and open document of checkpoints no longer `listed`.
    func followCheckpoints(_ listed: Set<CheckpointID>) {
        follow { NativePeerCenterTab.followingCheckpoints($0, showing: $1, listed: listed) }
    }

    private func follow(
        _ reconcile: ([NativePeerCenterTab], NativePeerCenterTab?)
            -> (tabs: [NativePeerCenterTab], shown: NativePeerCenterTab?)
    ) {
        let tabs = localTabs
        let shown = workspace.document.map(NativePeerCenterTab.document)
        let followed = reconcile(tabs, shown)
        if let selection = selectedWorktree, followed.tabs != tabs {
            localTabsByWorktree[selection] = followed.tabs.isEmpty ? nil : followed.tabs
        }
        guard followed.shown != shown else { return }
        if let next = followed.shown {
            selectCenterTab(next)
        } else {
            closeDocument()
        }
    }

    func selectCenterTab(_ tab: NativePeerCenterTab) {
        guard let selection = selectedWorktree else { return }
        switch tab {
        case .host(let host):
            // The selected session's tab reveals it again from under a local tab.
            selectTab(host, in: selection)
        case .document(let document):
            openDocumentTab(document)
        case .fileHistory(let path):
            openFileHistoryTab(path: path)
        case .review(let sessionID):
            guard let host = selectedWorktreeGroup?.host else { return }
            openReviewTab(sessionID, serverId: selection.serverId, worktree: host)
        case .commit(let sha):
            openCommitTab(sha: sha)
        }
    }

    /// Steps through the selected worktree's tabs, as the local tab shortcuts do.
    func selectAdjacentTab(_ direction: CenterTabNavigationDirection) {
        guard let tab = NativePeerWorktreeGroup.adjacentTab(to: activeCenterTab, in: centerTabs, direction: direction)
        else { return }
        selectCenterTab(tab)
    }

    /// Selects the selected worktree's `number`th tab, counting from 1.
    func selectTab(number: Int) {
        let tabs = centerTabs
        guard tabs.indices.contains(number - 1) else { return }
        selectCenterTab(tabs[number - 1])
    }

    /// Points the worktree selection at whichever worktree holds `tab`.
    private func noteSelected(_ tab: NativePeerTab, serverId: String) {
        let worktree = worktrees(on: serverId).first { group in
            switch tab {
            case .session(let id): group.sessions.contains { $0.id == id }
            case .console(let id): group.consoles.contains { $0.consoleId == id }
            }
        }
        guard let worktree else { return }
        let selection = NativePeerWorktreeSelection(serverId: serverId, worktreeId: worktree.id)
        selectedWorktree = selection
        // In the strip's order, so a closed tab hands over to its visible neighbour.
        selectedWorktreeTabs = orderedHostTabs(worktree.tabs, in: selection)
        if selectedWorktreeTabs.contains(tab) { lastTabs[selection] = tab }
    }

    /// Follows the host closing tabs in the selected worktree.
    private func reconcileSelectedTab() {
        guard let selection = selectedWorktree,
              snapshot.groups.first(where: { $0.serverId == selection.serverId })?.state.carriesSessions == true
        else { return }
        let selected = selectedTab
        // Until the peer's console list arrives, its consoles are unknown, not closed.
        if case .console = selected, consoles?.consoles[selection.serverId] == nil { return }
        let current: [NativePeerTab]
        if let worktree = worktree(selection) {
            current = orderedHostTabs(worktree.tabs, in: selection)
        } else if case .console = selected {
            // The console list is known (checked above), so its last console closed.
            current = []
        } else if selected == nil, hosts?.worktrees[selection.serverId] != nil {
            // The host lists every worktree: an idle one it no longer lists
            // was removed or archived.
            selectedWorktree = nil
            selectedWorktreeTabs = []
            return
        } else {
            // Missing session rows mean the peer's list dropped, not that its
            // tabs closed; `refresh()` marks the selection unavailable.
            return
        }
        let previous = selectedWorktreeTabs
        selectedWorktreeTabs = current
        let next = NativePeerWorktreeGroup.reconciledTab(selected, previous: previous, current: selectedWorktreeTabs)
        guard next != selected else { return }
        if let next {
            selectTab(next, in: selection)
        } else {
            clearSelection()
            selectedWorktree = selection
        }
    }

    var selectedWorktreeGroup: NativePeerWorktreeGroup? {
        selectedWorktree.flatMap(worktree)
    }

    /// Whether Changes and Files can load: a session is selected, or the
    /// selected worktree has no tab open and its host serves worktree reads.
    var canReadWorkspace: Bool { selectedSessionId != nil || hostReadTarget != nil }

    /// The worktree Changes and Files show.
    var workspaceWorktreePath: String? {
        (selectedRow?.worktree ?? selectedWorktreeGroup?.worktree)?.path
    }

    /// The selected worktree on a host that serves its git actions. A folder
    /// project or an archived worktree has none.
    var hostGitTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selectedWorktree, let group = selectedWorktreeGroup, !group.isFolder, let host = group.host,
              !host.snapshot.isArchived, hosts?.servesGit(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    /// The selected worktree on a host that edits its files: folder projects included, archived ones not.
    var hostFileTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selectedWorktree, let host = selectedWorktreeGroup?.host, !host.snapshot.isArchived,
              hosts?.servesFiles(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    /// Where the open host file's editor scrolls to, as a search result asks;
    /// each request gets a new revision, so the same spot is revealed again.
    private(set) var hostFileReveal: NativePeerFileReveal?
    /// Never reset, as opening a tab clears `hostFileReveal` and the editor
    /// drops a reveal whose revision it has already applied.
    private var hostFileRevealCount = 0

    /// Opens host file `path` as a tab, its editor at `line` and `character` (0-based).
    func openHostFile(_ path: String, revealLine line: Int, character: Int) {
        guard openDocumentTab(.file(path: path)) else { return }
        hostFileRevealCount += 1
        hostFileReveal = NativePeerFileReveal(path: path, line: line, character: character, revision: hostFileRevealCount)
    }

    /// The selected git worktree on a host that pages its older commits.
    var hostCommitHistoryTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selectedWorktree, let group = selectedWorktreeGroup, !group.isFolder, let host = group.host,
              hosts?.servesCommitHistory(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    static let olderCommitsPageSize = 20

    /// Where "Load older" pages from: the oldest commit ahead, or with none the commit checked out, so
    /// a pull or reset there starts the pages over. Nil before the changes are read, and without a
    /// full SHA, from an older host.
    private var olderCommitsAnchor: String? {
        guard case .loaded(let changes) = workspace.changes else { return nil }
        guard let last = changes.commits.last else { return changes.headSHA }
        return last.sha
    }

    /// The pages loaded, while they still follow the commits shown: another worktree, base or commit
    /// ahead starts them over, as a local refresh does.
    private var currentOlderCommitPages: OlderCommitPages? {
        guard let pages = olderCommitPages, pages.epoch == workspaceEpoch, pages.base == comparisonBase,
              pages.anchor == olderCommitsAnchor
        else { return nil }
        return pages
    }

    /// The Commits section's "Load older", for a host that pages them.
    var olderCommits: NativePeerOlderCommits? {
        guard hostCommitHistoryTarget != nil, olderCommitsAnchor != nil else { return nil }
        let pages = currentOlderCommitPages
        return NativePeerOlderCommits(
            commits: pages?.commits ?? [],
            aheadCount: pages?.aheadCount ?? 0,
            canLoadMore: pages?.exhausted != true,
            isLoading: olderCommitsLoad?.epoch == workspaceEpoch,
            load: { [weak self] in self?.loadOlderCommits() }
        )
    }

    /// Reads the next page of older commits from the host.
    func loadOlderCommits() {
        guard olderCommitsLoad?.epoch != workspaceEpoch, let target = hostCommitHistoryTarget, let hosts,
              let anchor = olderCommitsAnchor
        else { return }
        let loaded = currentOlderCommitPages
        guard loaded?.exhausted != true, let cursor = loaded?.commits.last?.sha ?? (loaded == nil ? anchor : nil) else { return }
        let epoch = workspaceEpoch
        let base = comparisonBase
        let load = (epoch: epoch, cursor: cursor)
        // A list cut short leaves commits ahead to page in, which the host lists on from the ones
        // shown, as the list does, while pages have only found such commits so far.
        var aheadRef: String?
        var skip: Int?
        if case .loaded(let changes) = workspace.changes, changes.commitsTruncated,
           loaded.map({ $0.aheadCount == $0.commits.count }) ?? true {
            aheadRef = changes.comparisonRef
            skip = changes.commits.count + (loaded?.aheadCount ?? 0)
        }
        olderCommitsLoad = load
        Task { [weak self] in
            let page = await hosts.olderCommits(
                before: cursor, count: Self.olderCommitsPageSize, comparisonRef: aheadRef, skip: skip,
                in: target.worktree, serverId: target.serverId)
            guard let self else { return }
            if olderCommitsLoad?.epoch == load.epoch, olderCommitsLoad?.cursor == load.cursor { olderCommitsLoad = nil }
            // Shown commits moved on since it was asked for: the page no longer follows them.
            let current = currentOlderCommitPages
            guard let page, workspaceEpoch == epoch, comparisonBase == base, olderCommitsAnchor == anchor,
                  (current?.commits.last?.sha ?? anchor) == cursor
            else { return }
            let previous = current?.commits ?? []
            let allAhead = (current?.aheadCount ?? 0) == previous.count
            olderCommitPages = OlderCommitPages(
                commits: previous + page.commits.map(RemoteCommit.init),
                aheadCount: (current?.aheadCount ?? 0) + (allAhead ? page.aheadCount : 0),
                exhausted: page.commits.count < Self.olderCommitsPageSize,
                anchor: anchor, epoch: epoch, base: base)
        }
    }

    /// The selected worktree's host listing, when the host searches it for the search dialog.
    var hostSearchTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selectedWorktree, let host = selectedWorktreeGroup?.host,
              hosts?.servesSearch(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    /// The open `.file` document on `hostFileTarget`, while documents show and no review or commit covers them.
    private var hostFileDocument: NativePeerHostFile? {
        guard canReadWorkspace, openedReview == nil, openedCommitEditor == nil, openedMergeConflict == nil, openedFileHistory == nil, openedWebPreview == nil,
              let target = hostFileTarget,
              case .file(let path)? = workspace.document
        else { return nil }
        return NativePeerHostFile(serverId: target.serverId, worktree: target.worktree, path: path)
    }

    /// The open `.file` document, once the host served it as text with a version, on `hostFileTarget`. A dirty
    /// buffer keeps it after the file is gone, so its deleted-on-disk banner and Keep mine stay reachable.
    var openedHostFile: NativePeerHostFile? {
        guard let file = hostFileDocument, hostFileRefusals[file] == nil,
              workspace.documentVersion != nil || hostFileBuffers[file]?.dirty == true
        else { return nil }
        return file
    }

    /// `file`'s editor buffer, while one is open.
    func hostFileBuffer(_ file: NativePeerHostFile) -> EditorBuffer? {
        hostFileBuffers[file]
    }

    /// Host files Rename File is moving; each keeps its locked buffer until the move answers.
    @ObservationIgnored private var renamingHostFiles: Set<NativePeerHostFile> = []

    /// Locks `file`'s editor for a rename: typing stops and its buffer is kept,
    /// so switching away and back can't open an editable copy. False when it can't lock now.
    func beginHostFileRename(_ file: NativePeerHostFile) -> Bool {
        if let buffer = hostFileBuffers[file] {
            guard (try? buffer.beginWorkspaceEditMutation()) != nil else { return false }
        }
        renamingHostFiles.insert(file)
        return true
    }

    func endHostFileRename(_ file: NativePeerHostFile) {
        renamingHostFiles.remove(file)
        hostFileBuffers[file]?.endWorkspaceEditMutation()
    }

    /// Whether the open host file has edits not saved to the host.
    var openedHostFileIsDirty: Bool {
        openedHostFile.flatMap { hostFileBuffers[$0]?.dirty } == true
    }

    /// Why the open `.file` document, loaded as text on a host that edits files, stays read-only.
    var hostFileReadOnlyNote: String? {
        guard let file = hostFileDocument, case .loaded(.text(_, _)) = workspace.documentContent else { return nil }
        if let refusal = hostFileRefusals[file] { return "Read-only: \(refusal)" }
        return workspace.documentVersion == nil ? "Read-only: the host doesn't save this file from a paired Mac." : nil
    }

    /// Created on first use, watching; kept while dirty after its view closes. Nil without a host channel.
    func hostFileBuffer(for file: NativePeerHostFile) -> EditorBuffer? {
        if let buffer = hostFileBuffers[file] { return buffer }
        guard let hosts else { return nil }
        let buffer = EditorBuffer(
            hostWorktreeRoot: URL(fileURLWithPath: file.worktree.snapshot.worktree.path.path),
            relativePath: file.path,
            backend: hosts.hostFileBackend(in: file.worktree, serverId: file.serverId) { [weak self] refusal in
                self?.hostFileRefusals[file] = refusal
            }
        )
        buffer.startWatching()
        hostFileBuffers[file] = buffer
        return buffer
    }

    /// Closes and forgets `file`'s buffer unless it is dirty.
    // ponytail: dirty host buffers live until the app quits (which asks about them), with no hot-exit.
    func releaseHostFileBuffer(_ file: NativePeerHostFile) {
        // A file being renamed keeps its locked buffer: a new one would take edits the rename leaves behind.
        guard let buffer = hostFileBuffers[file], !buffer.dirty, !renamingHostFiles.contains(file) else { return }
        hostFileBuffers[file] = nil
        buffer.close(persistDirtySnapshot: false)
    }

    /// Whether any host file has edits not saved yet; observes typing, for command enablement.
    var hasUnsavedHostFiles: Bool {
        _ = hostFileBufferRevision
        var result = false
        for buffer in hostFileBuffers.values {
            _ = buffer.editGeneration
            if buffer.dirty { result = true }
        }
        return result
    }

    /// Closes the buffers kept only for their unsaved edits once those are saved (Save All).
    func releaseSavedHiddenHostFileBuffers() {
        for file in hostFileBuffers.keys where file != hostFileDocument {
            releaseHostFileBuffer(file)
        }
    }

    /// Host files with edits not saved yet, with their host's name.
    var unsavedHostFiles: [(file: NativePeerHostFile, hostName: String, buffer: EditorBuffer)] {
        hostFileBuffers.filter { $0.value.dirty }.map { file, buffer in
            (file: file, hostName: snapshot.groups.first { $0.serverId == file.serverId }?.name ?? file.serverId, buffer: buffer)
        }
    }

    /// Whether `tab` is a host file of the selected worktree with edits not saved to the host, for its tab's dot.
    func hasUnsavedEdits(_ tab: NativePeerCenterTab) -> Bool {
        guard case .document(.file(let path)) = tab, let target = hostFileTarget else { return false }
        // As `hasUnsavedHostFiles`: `dirty` reads text storage, which nothing observes.
        _ = hostFileBufferRevision
        guard let buffer = hostFileBuffers.first(where: { file, _ in
            file.path == path && file.serverId == target.serverId
                && file.worktree.snapshot.worktree.id == target.worktree.snapshot.worktree.id
        })?.value else { return false }
        _ = buffer.editGeneration
        return buffer.dirty
    }

    /// Dirty host buffers of `worktreeID` on `serverId`, by path, sorted.
    func unsavedHostFilePaths(serverId: String, worktreeID: String) -> [String] {
        hostFileBuffers.filter { file, buffer in
            buffer.dirty && file.serverId == serverId && file.worktree.snapshot.worktree.id == worktreeID
        }.map(\.key.path).sorted()
    }

    /// "Save or discard unsaved edits to <paths> before restoring.", or nil when `paths` is empty.
    static func restoreRefusal(unsavedPaths paths: [String]) -> String? {
        paths.isEmpty ? nil : "Save or discard unsaved edits to \(paths.joined(separator: ", ")) before restoring."
    }

    func saveOpenedHostFile() {
        guard let file = openedHostFile, let buffer = hostFileBuffers[file] else { return }
        Task { try? await buffer.saveRecordingErrorAwaitingRemote() }
    }

    func revertOpenedHostFile() {
        guard let file = openedHostFile else { return }
        hostFileBuffers[file]?.revert()
    }

    /// Capture the owning peer so image paths never resolve on the viewing Mac.
    func transcriptImageReader() -> ACPTranscriptImageReader {
        guard let selectedWorktree, let host = selectedWorktreeGroup?.host, let hosts,
              hosts.supportsTranscriptImages(serverId: selectedWorktree.serverId) else {
            return ACPTranscriptImageReader(id: "unavailable") { _ in nil }
        }
        let serverId = selectedWorktree.serverId
        return ACPTranscriptImageReader(id: "\(serverId):\(host.snapshot.worktree.id)") { source in
            guard case .fileBytes(_, _, let data, _)? = await hosts.read(.transcriptImage(path: source), in: host, serverId: serverId)
            else { return nil }
            return data
        }
    }

    /// Artifact cards' reads awaiting their peer's answer. One answer settles
    /// every read of its Version: the peer drops a repeat of one in flight.
    @ObservationIgnored private var artifactReads: [UUID: PendingArtifactRead] = [:]
    static let artifactReadTimeout: Duration = .seconds(60)

    private struct PendingArtifactRead {
        let sessionId: String
        let path: String
        let version: Int
        let peerName: String
        let continuation: CheckedContinuation<NativePeerArtifactRead, Never>
        let timeout: Task<Void, Never>
    }

    /// Reads the selected session's artifact cards from its peer, or nil when
    /// that peer does not serve them: its cards then do not open.
    func artifactReader() -> NativePeerArtifactReader? {
        guard let selectedSessionId, let peer = selectedPeer, peer.state.carriesSessions,
              hosts?.servesArtifacts(serverId: peer.serverId) == true else { return nil }
        return NativePeerArtifactReader(id: selectedSessionId) { [weak self] reference in
            await self?.readArtifact(reference, sessionId: selectedSessionId)
                ?? .unavailable(Self.peerUnavailableMessage)
        }
    }

    /// Ends when the peer answers, the session is left, its peer goes away,
    /// `artifactReadTimeout` passes, or the asking task is cancelled (its
    /// sheet closed); each read is settled once.
    private func readArtifact(_ reference: ACPArtifactReference, sessionId: String) async -> NativePeerArtifactRead {
        guard let peerName = selectedPeer?.name else { return .unavailable(Self.peerUnavailableMessage) }
        let id = UUID()
        // Nobody shows a cancelled read's answer.
        let cancelled = NativePeerArtifactRead.unavailable(Self.peerUnavailableMessage)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: cancelled)
                    return
                }
                let timeout = Task { [weak self] in
                    try? await Task.sleep(for: Self.artifactReadTimeout)
                    guard !Task.isCancelled else { return }
                    self?.finishArtifactRead(id, with: .unavailable(NativePeerArtifactRead.unansweredMessage(peerName: peerName)))
                }
                artifactReads[id] = PendingArtifactRead(
                    sessionId: sessionId, path: reference.path, version: reference.version, peerName: peerName,
                    continuation: continuation, timeout: timeout)
                let sent = selectedSessionId == sessionId
                    && routeWhileOnline { .readArtifact(sessionId: $0, path: reference.path, version: reference.version) }
                if !sent { finishArtifactRead(id, with: .unavailable(Self.peerUnavailableMessage)) }
            }
        } onCancel: {
            // Runs on the cancelling thread; the read is settled on the main actor, once.
            Task { @MainActor [weak self] in self?.finishArtifactRead(id, with: cancelled) }
        }
    }

    private func receiveArtifactAnswer(_ message: RemoteServerMessage) {
        for (id, read) in artifactReads {
            guard let answer = NativePeerArtifactRead(
                message, sessionId: read.sessionId, path: read.path, version: read.version, peerName: read.peerName)
            else { continue }
            finishArtifactRead(id, with: answer)
        }
    }

    /// Ends every read waiting on an answer that will not come: the session
    /// was left or its peer went away.
    private func failArtifactReads() {
        for id in artifactReads.keys { finishArtifactRead(id, with: .unavailable(Self.peerUnavailableMessage)) }
    }

    private func finishArtifactRead(_ id: UUID, with result: NativePeerArtifactRead) {
        guard let read = artifactReads.removeValue(forKey: id) else { return }
        read.timeout.cancel()
        read.continuation.resume(returning: result)
    }

    /// The selected worktree on a host that serves file bytes, whether or not a tab is open: only the host
    /// channel carries them.
    var hostBytesTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selectedWorktree, let host = selectedWorktreeGroup?.host,
              hosts?.servesFileBytes(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    /// The selected git worktree on a host that serves file history, whether or not a tab is open: only the
    /// host channel carries it.
    var hostHistoryTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selectedWorktree, let group = selectedWorktreeGroup, !group.isFolder, let host = group.host,
              hosts?.servesFileHistory(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    /// The selected worktree on a host that reads it over its channel, with a
    /// session tab selected or not: Copy Diff reads its files' diffs there.
    var hostDiffTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selectedWorktree, let group = selectedWorktreeGroup, !group.isFolder, let host = group.host,
              hosts?.canRead(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    /// The selected tab-less worktree, read over its host's channel.
    private var hostReadTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard selectedTab == nil, let selectedWorktree, let host = selectedWorktreeGroup?.host,
              hosts?.canRead(serverId: selectedWorktree.serverId) == true
        else { return nil }
        return (selectedWorktree.serverId, host)
    }

    var selectedWorktreePeer: NativePeerGroup? {
        guard let selectedWorktree else { return nil }
        return snapshot.groups.first { $0.serverId == selectedWorktree.serverId }
    }

    /// Whether the peer serves `openSessionTab`, so a history session can be
    /// opened from here.
    func canOpenSessionTabs(serverId: String) -> Bool {
        federation.peerSupports(PeerSessionTabsCapability.v1, serverId: serverId)
    }

    /// Selects an open session's tab, or asks the peer to open a history
    /// session and selects it once the peer lists it as open.
    func openSession(_ sessionId: String) {
        guard let downstream,
              let row = snapshot.groups.lazy.flatMap(\.sessions).first(where: { $0.id == sessionId })
        else { return }
        sessionTabError = nil
        if row.isActive {
            // `select` skips `clearSelection` for the session already shown.
            pendingSessionId = nil
            select(sessionId)
            return
        }
        pendingSessionId = sessionId
        // Counted first: a peer without the capability is refused inside `route`.
        tabOpensInFlight[sessionId, default: 0] += 1
        if !federation.route(.openSessionTab(sessionId: sessionId), from: downstream) {
            tabOpensInFlight[sessionId, default: 1] -= 1
            pendingSessionId = nil
            sessionTabError = Self.peerUnavailableMessage
        }
    }

    /// Whether the selected session's agent misses an adapter its host can install.
    func offersAdapterInstall(for issue: RemoteAgentIssue?) -> Bool {
        guard let selectedSessionId, let row = selectedRow,
              let id = RemoteFederatedSessionID.parse(selectedSessionId, peers: Set(snapshot.groups.map(\.serverId)))
        else { return false }
        return Self.offersAdapterInstall(
            agentID: row.agentId, issue: issue,
            hostInstalls: federation.peerSupports(PeerAdapterInstallCapability.v1, serverId: id.serverId)
        )
    }

    /// Only a missing adapter Alas manages is installable, and only by a host
    /// that serves `installAdapter`.
    nonisolated static func offersAdapterInstall(agentID: String, issue: RemoteAgentIssue?, hostInstalls: Bool) -> Bool {
        hostInstalls && issue?.kind == "needsSetup" && ACPManagedAdapterDescriptor.descriptor(for: agentID) != nil
    }

    /// Asks the host to install the selected session's adapter; the outcome
    /// arrives as the session's agent issue.
    @discardableResult
    func installAdapter() -> Bool {
        routeWhileOnline { .installAdapter(sessionId: $0) }
    }

    var selectedRow: RemoteSessionSummary? {
        guard let selectedSessionId else { return nil }
        return row(for: selectedSessionId)
    }

    func row(for sessionId: String) -> RemoteSessionSummary? {
        snapshot.groups.flatMap(\.sessions).first { $0.id == sessionId }
    }

    var isPromptPending: Bool { pendingPrompt != nil }

    typealias PeerShepherdSession = (sessionID: String, summary: RemoteSessionSummary)

    /// A host worktree's shepherd for its open request `number` ("#7"):
    /// the session shepherding it and the sessions Ship could hand it to.
    struct PeerWorktreeShepherd {
        var owner: (session: PeerShepherdSession, shepherd: HostSessionShepherd)?
        var candidates: [PeerShepherdSession]
    }

    /// Nil when the host can't shepherd.
    func worktreeShepherd(serverId: String, worktreeID: String, number: String) -> PeerWorktreeShepherd? {
        guard hosts?.canShepherd(serverId: serverId) == true else { return nil }
        let peers = Set(snapshot.groups.map(\.serverId))
        let sessions = snapshot.groups.flatMap(\.sessions).compactMap { summary in
            RemoteFederatedSessionID.parse(summary.id, peers: peers)
                .flatMap { $0.serverId == serverId ? (sessionID: $0.sessionId, summary: summary) : nil }
        }
        return Self.worktreeShepherd(sessions, shepherds: hosts?.shepherds[serverId] ?? [:], worktreeID: worktreeID, number: number)
    }

    /// Candidates are the worktree's sessions its host drives and would Ship,
    /// newest first; Ship binds the open request to the one picked, taking it
    /// from its owner. A session holding any shepherd record, even a finished
    /// one, refuses Ship.
    static func worktreeShepherd(
        _ sessions: [PeerShepherdSession],
        shepherds: [String: HostSessionShepherd],
        worktreeID: String,
        number: String
    ) -> PeerWorktreeShepherd {
        let here = sessions.filter { $0.summary.worktreeId == worktreeID }
        let owner = here.lazy.compactMap { session in
            shepherds[session.sessionID].flatMap { $0.number == number ? (session: session, shepherd: $0) : nil }
        }.first
        let candidates = here.filter {
            $0.summary.canDrive && HostShepherdAction.offered(for: shepherds[$0.sessionID]).contains(.ship)
        }
        return PeerWorktreeShepherd(owner: owner, candidates: candidates.sorted { $0.summary.updatedAt > $1.summary.updatedAt })
    }

    /// The shepherd note a host worktree's row shows, as a local row's, keyed
    /// by the federated session id a click opens. Nil when the host can't shepherd.
    func shepherdNote(for worktree: NativePeerWorktreeGroup, serverId: String) -> WorktreeRowPresentation.ShepherdNote? {
        guard hosts?.canShepherd(serverId: serverId) == true, let shepherds = hosts?.shepherds[serverId], !shepherds.isEmpty
        else { return nil }
        let peers = Set(snapshot.groups.map(\.serverId))
        let held = worktree.sessions.compactMap { summary -> (sessionID: String, shepherd: HostSessionShepherd)? in
            guard let id = RemoteFederatedSessionID.parse(summary.id, peers: peers),
                  let shepherd = shepherds[id.sessionId] else { return nil }
            return (summary.id, shepherd)
        }
        return WorktreeRowPresentation.shepherdNote(host: held)
    }

    /// The selected session's shepherd pill on its host.
    var selectedShepherd: HostSessionShepherd? {
        guard let selectedSessionId,
              let id = RemoteFederatedSessionID.parse(selectedSessionId, peers: Set(snapshot.groups.map(\.serverId)))
        else { return nil }
        return hosts?.shepherds[id.serverId]?[id.sessionId]
    }

    /// What the selected session's host lets this Mac do with its shepherd.
    var selectedShepherdActions: [HostShepherdAction] {
        guard let selectedSessionId,
              let id = RemoteFederatedSessionID.parse(selectedSessionId, peers: Set(snapshot.groups.map(\.serverId))),
              hosts?.canShepherd(serverId: id.serverId) == true
        else { return [] }
        return HostShepherdAction.offered(for: selectedShepherd)
    }

    /// Whether the selected session's host runs its Ship, which `/ship` asks for.
    var selectedSessionShips: Bool {
        guard let selectedSessionId,
              let id = RemoteFederatedSessionID.parse(selectedSessionId, peers: Set(snapshot.groups.map(\.serverId)))
        else { return false }
        return hosts?.canShepherd(serverId: id.serverId) == true
    }

    /// Clears `text` from the selected session's composer once it was
    /// handled without reaching the agent, unless the draft changed since.
    func clearSentDraft(_ text: String) {
        guard let selectedSessionId else { return }
        let composer = composerState(for: selectedSessionId)
        let sent = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard composer.draft.plainText.trimmingCharacters(in: .whitespacesAndNewlines) == sent else { return }
        composer.replaceDraft(.empty)
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) == sent { draft = "" }
    }

    /// `/ship`: the host ships only for the session's driver, so a Mac that is
    /// watching takes over first and ships once the lease is its own. The
    /// take-over and Ship ride different connections, hence the wait. On a
    /// timeout Ship still goes out, and the host's refusal explains why.
    /// The accepted `/ship` targets the session it was sent from: navigating
    /// away mid-wait only hides the lease, so Ship goes out at the deadline.
    func shipSelected() {
        guard let sessionId = selectedSessionId,
              let id = RemoteFederatedSessionID.parse(sessionId, peers: Set(snapshot.groups.map(\.serverId)))
        else { return }
        guard transcript?.canDrive != true else { return shepherdSelected(.ship) }
        // Sent now, while the submitting session is still the selected one.
        takeOver()
        Task { @MainActor [weak self] in
            await RemoteDriveWait.asDriver(
                isDriving: { [weak self] in self?.selectedSessionId == sessionId && self?.transcript?.canDrive == true },
                takeOver: {}
            ) { [weak self] in
                self?.hosts?.shepherd(id.sessionId, action: .ship, serverId: id.serverId)
            }
        }
    }

    func shepherdSelected(_ action: HostShepherdAction) {
        guard let selectedSessionId,
              let id = RemoteFederatedSessionID.parse(selectedSessionId, peers: Set(snapshot.groups.map(\.serverId)))
        else { return }
        hosts?.shepherd(id.sessionId, action: action, serverId: id.serverId)
    }

    /// The selected session's checklist for the toolbar's task pill.
    var currentPlan: [ACPPlanItem]? {
        transcript.flatMap { Self.currentPlan(in: $0.messages, decode: visualRows.row(for:)) }
    }

    /// The plan a local transcript's task pill shows: the newest checklist,
    /// unless a prompt after it started another turn.
    static func currentPlan(in messages: [RemoteWireMessage], decode: (RemoteWireMessage) -> NativePeerRow) -> [ACPPlanItem]? {
        for message in messages.reversed() where message.isHidden != true {
            switch message.kind {
            case "user": return nil
            case "plan":
                guard case .plan(let items) = decode(message) else { return nil }
                return items
            default: continue
            }
        }
        return nil
    }

    /// The paired Mac that delegated the selected session, as its host names it.
    var selectedDelegatedFromName: String? {
        guard let selectedSessionId,
              let id = RemoteFederatedSessionID.parse(selectedSessionId, peers: Set(snapshot.groups.map(\.serverId)))
        else { return nil }
        return hosts?.delegatedFromNames[id.serverId]?[id.sessionId]
    }

    /// The listed sessions' delegating Macs, by session id as listed.
    func delegatedFromNames(of sessions: [RemoteSessionSummary]) -> [String: String] {
        let peers = Set(snapshot.groups.map(\.serverId))
        return Dictionary(sessions.compactMap { session in
            RemoteFederatedSessionID.parse(session.id, peers: peers)
                .flatMap { hosts?.delegatedFromNames[$0.serverId]?[$0.sessionId] }
                .map { (session.id, $0) }
        }) { first, _ in first }
    }

    var selectedPeer: NativePeerGroup? {
        guard let selectedSessionId else { return nil }
        return snapshot.groups.first { selectedSessionId.hasPrefix($0.serverId + ":") }
    }

    func start() {
        guard downstream == nil else { return }
        let client = FederatedDownstream(
            send: { [weak self] message in self?.receive(message) },
            sessionListChanged: { [weak self] in self?.refresh() }
        )
        downstream = client
        federation.attach(client)
        consoles?.start()
        refresh()
        _ = federation.route(.listSessions, from: client)
    }

    func stop() {
        defer { reconcileVisualSubmissions() }
        let submissions = visualSubmissions.values
        visualSubmissions = [:]
        for submission in submissions { submission.completion?.resume(returning: false) }
        visualForms = [:]
        visualStatuses = [:]
        visualRows.removeAll()
        dismissSideQuestion()
        if let downstream {
            if let selectedSessionId {
                _ = federation.route(.unsubscribe(sessionId: selectedSessionId), from: downstream)
            }
            federation.detach(downstream)
        }
        downstream = nil
        consoles?.stop()
        hosts?.stop()
        for buffer in hostFileBuffers.values { buffer.close(persistDirtySnapshot: false) }
        hostFileBuffers = [:]
        hostFileRefusals = [:]
        selectedWorktree = nil
        selectedWorktreeTabs = []
        openedReview = nil
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedFileHistory = nil
        openedCommit = nil
        openedWebPreview = nil
        selectedSessionId = nil
        failArtifactReads()
        transcript = nil
        snapshot = .init(groups: [], attentionRows: [])
        draft = ""
        attachments = []
        resetMentions()
        restoredDrafts = [:]
        composerStates = [:]
        suspendedPrompts = [:]
        composerErrors = [:]
        pendingPrompt = nil
        promptCompletion = nil
        pendingPromptExpectedIndex = nil
        isFetchingOlderMessages = false
        deliveryError = nil
        sessionTabError = nil
        tabOpensInFlight = [:]
        newSession = nil
        pendingSessionId = nil
        closingSessionIds = []
        tabCloseError = nil
        workspace = NativePeerWorkspace()
        workspaceSummary = nil
        workspaceHostSnapshot = nil
        workspaceEpoch += 1
        fileTreeRequestOutdated = false
        changesRequestInFlight = false
        changesRequestOutdated = false
        changesPollInFlight = false
        documentRequestsInFlight = []
        documentRequestOutdated = false
        fileTreeRequestInFlight = false
    }

    private func resubscribeSuspendedPrompts() {
        guard let downstream else { return }
        for sessionId in Array(suspendedPrompts.keys) {
            guard suspendedPrompts[sessionId]?.needsResubscribe == true,
                  snapshot.groups.contains(where: { group in
                      group.state.carriesSessions && group.sessions.contains { $0.id == sessionId && $0.isActive }
                  }) else { continue }
            suspendedPrompts[sessionId]?.needsResubscribe = false
            if !federation.route(.subscribe(sessionId: sessionId), from: downstream) {
                suspendedPrompts[sessionId]?.needsResubscribe = true
            }
        }
    }

    func refresh() {
        defer { reconcileVisualSubmissions() }
        guard downstream != nil else { return }
        rebuildSnapshot()
        resubscribeSuspendedPrompts()
        let online = Set(snapshot.groups.filter(\.state.carriesSessions).map(\.serverId))
        consoles?.peersChanged(online: online)
        hosts?.peersChanged(online: online)
        reconcileNewSession()
        if let pending = pendingSessionId,
           snapshot.groups.contains(where: { $0.sessions.contains { $0.id == pending && $0.isActive } }) {
            pendingSessionId = nil
            select(pending)
            return
        }
        guard selectedSessionId != nil else { return }
        guard let group = selectedPeer else {
            clearSelection()
            return
        }
        if !group.state.carriesSessions || selectedRow == nil {
            failArtifactReads()
            transcript?.markUnavailable()
            toolTerminals?.stop()
            subagents?.stop()
            sideTranscript?.markUnavailable()
            // No start or Keep answer is coming on the lost link: say so, and let Keep be tried again.
            if let entry = sideQuestion, !entry.question.isEmpty, entry.sideSessionId == nil, entry.error == nil {
                sideQuestion?.error = "\(group.name) disconnected before answering. Close and ask again."
            }
            sideQuestion?.isKeeping = false
            isFetchingOlderMessages = false
            workspace.markUnavailable()
        } else if transcript?.isClosed == true, let selectedSessionId, let downstream {
            // The provider discarded subscriptions when this peer went away.
            // Its new transcript may also have a lower epoch after a restart.
            transcript = NativePeerTranscript(sessionId: selectedSessionId)
            // The new transcript counts its generations afresh.
            resetNextPromptSuggestion()
            // Keep delivery markers: the re-subscription replays the host's
            // transcript and queue and can still confirm a routed prompt.
            isFetchingOlderMessages = false
            _ = federation.route(.subscribe(sessionId: selectedSessionId), from: downstream)
            if let side = sideTranscript?.sessionId { followSideTranscript(side) }
            toolTerminals?.reconnected()
            subagents?.reconnected()
            // Preserved across the reset below: losing it would silently
            // drop the center pane back to the transcript on every
            // reconnect, discarding whatever the user had open.
            let openDocument = workspace.document
            workspace = NativePeerWorkspace()
            // Whatever was in flight before the peer went away will never
            // get a reply now — without this, reloadWorkspace() below would
            // find both still "in flight" and gate its own fresh requests.
            changesRequestInFlight = false
            changesRequestOutdated = false
            changesPollInFlight = false
            fileTreeRequestInFlight = false
            fileTreeRequestOutdated = false
            documentRequestsInFlight = []
            documentRequestOutdated = false
            reloadWorkspace()
            // The reset dropped the open commit tab's file list; nothing else
            // reads it again unless its row is expanded in the rail.
            if let commit = openedCommit { loadCommitFiles(sha: commit.sha) }
            if let openDocument { open(openDocument) }
        } else if selectedRow?.worktree != workspaceSummary {
            // The summary only signals that the peer's worktree changed, not
            // which files — a rename or delete only shows up by re-listing.
            reloadWorkspace()
        }
    }

    /// Whether `serverId` is connected and carrying sessions, and whether it
    /// lists `sessionId` (a plain id on that Mac), as `select` needs to open it.
    func openability(serverId: String, sessionId: String) -> (connected: Bool, listed: Bool) {
        guard let group = snapshot.groups.first(where: { $0.serverId == serverId }),
              group.state.carriesSessions
        else { return (false, false) }
        let federated = RemoteFederatedSessionID.compose(serverId: serverId, sessionId: sessionId)
        return (true, group.sessions.contains { $0.id == federated })
    }

    func select(_ sessionId: String) {
        guard let downstream,
              let peer = snapshot.groups.first(where: { group in
                  group.state.carriesSessions && group.sessions.contains { $0.id == sessionId }
              }) else { return }
        if selectedSessionId == sessionId {
            workspace.closeDocument()
            openedReview = nil
            openedCommitEditor = nil
            openedMergeConflict = nil
            openedFileHistory = nil
            openedCommit = nil
            openedWebPreview = nil
            refresh()
            return
        }
        clearSelection()
        noteSelected(.session(sessionId), serverId: peer.serverId)
        if activePeerServerId != peer.serverId { activePeerServerId = peer.serverId }
        selectedSessionId = sessionId
        let saved = composerState(for: sessionId).draft.plainText
        draft = restoredDrafts.removeValue(forKey: sessionId).map { Self.appending($0, to: saved) } ?? saved
        let suspended = suspendedPrompts.removeValue(forKey: sessionId)
        pendingPrompt = suspended?.prompt
        pendingPromptExpectedIndex = suspended?.expectedIndex
        pendingPromptPriorQueueIds = suspended?.priorQueueIds ?? []
        promptCompletion = suspended?.completion
        deliveryError = composerErrors.removeValue(forKey: sessionId)
        attachments = suspended?.prompt.attachments ?? []
        resetMentions()
        mentions = suspended?.prompt.mentions ?? []
        transcript = NativePeerTranscript(sessionId: sessionId)
        _ = federation.route(.subscribe(sessionId: sessionId), from: downstream)
        reloadWorkspace()
    }

    func selectConsole(serverId: String, consoleId: String) {
        if let viewer = consoles?.viewer, viewer.serverId == serverId, viewer.consoleId == consoleId,
           !viewer.isEnded {
            // Already live: only reveal it again from under a preview.
            openedWebPreview = nil
            return
        }
        clearSelection()
        noteSelected(.console(consoleId), serverId: serverId)
        if activePeerServerId != serverId { activePeerServerId = serverId }
        consoles?.select(serverId: serverId, consoleId: consoleId)
    }

    func clearSelection() {
        defer { reconcileVisualSubmissions() }
        selectedWorktree = nil
        openedReview = nil
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedFileHistory = nil
        openedCommit = nil
        openedWebPreview = nil
        pendingCheckpointRestore = nil
        selectedWorktreeTabs = []
        consoles?.clearSelection()
        // The card belongs to the session it was asked of.
        dismissSideQuestion()
        if let selectedSessionId, let pendingPrompt {
            suspendedPrompts[selectedSessionId] = SuspendedPrompt(
                prompt: pendingPrompt, expectedIndex: pendingPromptExpectedIndex,
                priorQueueIds: pendingPromptPriorQueueIds, replayEpoch: transcript?.epoch ?? pendingPrompt.epoch,
                needsResubscribe: transcript?.isClosed != false,
                completion: promptCompletion, agentIssue: transcript?.config?.agentIssue)
        }
        if let selectedSessionId, let downstream, pendingPrompt == nil {
            _ = federation.route(.unsubscribe(sessionId: selectedSessionId), from: downstream)
        }
        selectedSessionId = nil
        failArtifactReads()
        // Any explicit navigation away (another peer session, a local
        // worktree) outranks auto-selecting a session created earlier.
        pendingSessionId = nil
        transcript = nil
        draft = ""
        attachments = []
        resetMentions()
        pendingPrompt = nil
        promptCompletion = nil
        pendingPromptExpectedIndex = nil
        isFetchingOlderMessages = false
        deliveryError = nil
        sessionTabError = nil
        workspace = NativePeerWorkspace()
        workspaceSummary = nil
        workspaceHostSnapshot = nil
        workspaceEpoch += 1
        fileTreeRequestOutdated = false
        changesRequestInFlight = false
        changesRequestOutdated = false
        changesPollInFlight = false
        documentRequestsInFlight = []
        documentRequestOutdated = false
        fileTreeRequestInFlight = false
    }

    /// The shared rich editor stages chips locally; only their wire payloads
    /// are installed here after the whole prompt has passed validation.
    func sendComposerPrompt(
        images: [NativePeerAttachment], mentions: [RemoteMention], intent: ACPSubmitIntent,
        completion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) -> Bool {
        guard !isPromptPending else { return false }
        attachments = images
        self.mentions = mentions
        promptCompletion = completion
        sendPrompt(intent: intent)
        if !isPromptPending { promptCompletion = nil }
        return isPromptPending
    }

    func sendPrompt(intent: ACPSubmitIntent = .auto) {
        guard pendingPrompt == nil else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let mentions = RemoteComposerText.liveMentions(mentions, in: text)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        let composerDraft = selectedSessionId.map { composerState(for: $0).draft } ?? .empty
        let pastedSpans = Self.pastedSpans(of: composerDraft, draft: draft, sent: text)
        let pending = PendingPrompt(
            text: text, attachments: attachments, composerDraft: composerDraft,
            composerRevision: selectedSessionId.map { composerState(for: $0).revision } ?? 0,
            epoch: transcript?.epoch, mentions: mentions, pastedSpans: pastedSpans,
            // A scheduled prompt waits in the queue, which shows it.
            showsInTranscript: transcript?.streamingState == "idle" && intent.scheduledAt == nil)
        pendingPrompt = pending
        pendingPromptExpectedIndex = transcript?.totalCount ?? 0
        pendingPromptPriorQueueIds = Set((transcript?.queue ?? []).filter(pending.matches).map(\.id))
        let wireIntent = intent == .steer ? "steer" : "auto"
        let wireAttachments = attachments.map(\.wire)
        if drive({
            .sendPrompt(sessionId: $0, text: text, attachments: wireAttachments, intent: wireIntent, mentions: mentions,
                        pastedSpans: pastedSpans, scheduledAt: intent.scheduledAt)
        }) {
            deliveryError = nil
        } else {
            pendingPrompt = nil
            promptCompletion = nil
            pendingPromptExpectedIndex = nil
            deliveryError = Self.peerUnavailableMessage + " Your draft was kept."
        }
    }

    /// The collapsed pastes' spans in `sent`, which is `draft` with its ends
    /// trimmed: each cut to what the trim kept, so a paste ending in a newline
    /// keeps its chip. None when the composer's draft doesn't line up with `draft`.
    nonisolated static func pastedSpans(of composerDraft: ACPComposerDraft, draft: String, sent: String) -> [ACPPastedTextSpan] {
        let spans = composerDraft.pastedTextSpans(matching: draft)
        guard !spans.isEmpty, let range = draft.range(of: sent) else { return [] }
        let retained = NSRange(location: range.lowerBound.utf16Offset(in: draft), length: sent.utf16.count)
        return spans.compactMap { span in
            let clipped = NSIntersectionRange(span.utf16Range, retained)
            guard clipped.length > 0 else { return nil }
            return ACPPastedTextSpan(ordinal: span.ordinal, utf16Offset: clipped.location - retained.location,
                                     utf16Length: clipped.length)
        }
    }

    /// Whether `serverId` closes session tabs on request. Older hosts drop
    /// the request, so their tabs get no close button.
    func canCloseSessionTabs(on serverId: String) -> Bool {
        snapshot.groups.first { $0.serverId == serverId }?.state.carriesSessions == true
            && canOpenSessionTabs(serverId: serverId)
    }

    /// Asks the host to close a session tab. The tab is marked closing until
    /// the host's next session list drops it; selection then moves on as
    /// for any tab the host closes.
    func closeSessionTab(_ sessionId: String) {
        guard let downstream, !closingSessionIds.contains(sessionId) else { return }
        closingSessionIds.insert(sessionId)
        if !federation.route(.closeSessionTab(sessionId: sessionId), from: downstream) {
            closingSessionIds.remove(sessionId)
            tabCloseError = Self.peerUnavailableMessage
        }
    }

    /// Renames a session on the host; its next session list carries the
    /// title. No lease is needed, as for a close.
    func renameSession(_ sessionId: String, title: String) {
        guard let downstream else { return }
        // ponytail: a route failure (the peer went offline) is dropped and the
        // tab keeps its title; surface an error if that ever confuses anyone.
        _ = federation.route(.renameSession(sessionId: sessionId, title: title), from: downstream)
    }

    // MARK: - Side questions

    /// A `/btw` question asked of the selected session and what became of it.
    /// The host keeps one per session: asking again replaces it there.
    struct SideQuestion: Equatable {
        let parentSessionId: String
        /// Tells a replaced question apart, for the card's state.
        let id = UUID()
        /// Empty while the card waits for the question to be typed.
        let question: String
        /// The host's id for the question, echoed by its replies, so a reply
        /// to an earlier question never lands on this one.
        let requestId = UUID().uuidString
        /// The hidden session that answers, once the host started it.
        var sideSessionId: String?
        /// The side session's rows from here on are its own; the ones before
        /// are the parent's, copied in. Nil from older hosts.
        var answerStart: Int?
        var error: String?
        var isKeeping = false
    }

    private(set) var sideQuestion: SideQuestion?
    /// The side session's transcript, followed while its card shows.
    private(set) var sideTranscript: NativePeerTranscript?
    /// The older page of the side answer being fetched, by the index it ends before.
    @ObservationIgnored private var sideFetchBefore: Int?

    /// The selected session's host serves `/btw`.
    var offersSideQuestions: Bool {
        guard let peer = selectedPeer, peer.state.carriesSessions, transcript?.isClosed == false else { return false }
        return federation.peerSupports(PeerSideQuestionCapability.v1, serverId: peer.serverId)
    }

    /// Opens the card for the selected session and asks `question`, replacing
    /// any open one; an empty question opens it to type one. False when
    /// nothing was sent.
    @discardableResult
    func askSideQuestion(_ question: String) -> Bool {
        guard let parent = selectedSessionId, offersSideQuestions else { return false }
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if question.isEmpty {
            dismissSideQuestion()
            sideQuestion = SideQuestion(parentSessionId: parent, question: "")
            return true
        }
        let entry = SideQuestion(parentSessionId: parent, question: question)
        guard drive({ .askSideQuestion(sessionId: $0, question: question, requestId: entry.requestId) }) else {
            return false
        }
        // The host replaced the open question; stop following its answer.
        unfollowSideTranscript()
        sideQuestion = entry
        return true
    }

    /// Closes the card and deletes the side session on the host.
    func dismissSideQuestion() {
        guard let entry = sideQuestion else { return }
        if !entry.question.isEmpty, let downstream {
            _ = federation.route(
                .dismissSideQuestion(sessionId: entry.parentSessionId, requestId: entry.requestId), from: downstream)
        }
        unfollowSideTranscript()
        sideQuestion = nil
    }

    /// Keeps the answer as a regular session, which opens once the host keeps it.
    func keepSideQuestion() {
        guard let entry = sideQuestion, let side = entry.sideSessionId, !entry.isKeeping, entry.error == nil,
              drive({ .keepSideQuestion(sessionId: $0, requestId: entry.requestId, sideSessionId: side) })
        else { return }
        sideQuestion?.isKeeping = true
    }

    /// Ends the side agent's turn, as the card's Cancel turn does locally.
    func stopSideQuestion() {
        guard let side = sideQuestion?.sideSessionId, let downstream else { return }
        _ = federation.route(.stop(sessionId: side), from: downstream)
    }

    /// Adds the answer to the selected session's draft, after what is there.
    func insertSideAnswer(_ answer: String) {
        draft = Self.appending(answer, to: draft.isEmpty ? "" : draft + "\n")
    }

    private func followSideTranscript(_ side: String) {
        guard let downstream else { return }
        sideTranscript = NativePeerTranscript(sessionId: side)
        sideFetchBefore = nil
        _ = federation.route(.subscribe(sessionId: side), from: downstream)
    }

    /// The host sends only the transcript's tail; fetches older pages until
    /// the card has the whole answer, from its question on.
    private func fetchMissingSideAnswer() {
        guard let side = sideTranscript, side.epoch != nil, !side.isClosed, sideFetchBefore == nil,
              side.firstIndex > (sideQuestion?.answerStart ?? 0), let downstream
        else { return }
        sideFetchBefore = side.firstIndex
        if !federation.route(
            .fetchOlder(sessionId: side.sessionId, beforeIndex: side.firstIndex, limit: RemoteTranscriptSync.tailWindow),
            from: downstream) {
            sideFetchBefore = nil
        }
    }

    private func unfollowSideTranscript() {
        if let side = sideTranscript?.sessionId, let downstream {
            _ = federation.route(.unsubscribe(sessionId: side), from: downstream)
        }
        sideTranscript = nil
        sideFetchBefore = nil
    }

    /// Applies the host's answers about the side question. False for every
    /// other message.
    private func receiveSideQuestion(_ message: RemoteServerMessage) -> Bool {
        switch message {
        case .sideQuestionStarted(let parent, let requestId, let side, let start):
            if let entry = sideQuestion, entry.parentSessionId == parent, entry.requestId == requestId,
               entry.error == nil, entry.sideSessionId == nil {
                sideQuestion?.sideSessionId = side
                sideQuestion?.answerStart = start
                followSideTranscript(side)
            }
        case .sideQuestionKept(let parent, let requestId, let side):
            guard let entry = sideQuestion, entry.parentSessionId == parent, entry.requestId == requestId,
                  entry.sideSessionId == side else { return true }
            // A regular session now: it stays on the host, and opens here.
            unfollowSideTranscript()
            sideQuestion = nil
            pendingSessionId = side
            refresh()
        case .sideQuestionFailed(let parent, let requestId, let text):
            guard sideQuestion?.parentSessionId == parent, sideQuestion?.requestId == requestId else { return true }
            sideQuestion?.isKeeping = false
            sideQuestion?.error = text
        default:
            guard let side = sideTranscript?.sessionId, message.sessionId == side else { return false }
            if sideTranscript?.apply(message) == true, let downstream,
               !federation.route(.subscribe(sessionId: side), from: downstream) {
                sideTranscript?.resetResubscribeRequest()
            }
            switch message {
            // A page, or a snapshot that replaced the transcript, settles the fetch.
            case .transcriptPage, .transcriptSnapshot: sideFetchBefore = nil
            default: break
            }
            fetchMissingSideAnswer()
        }
        return true
    }

    /// Whether `sessionId`'s whole conversation is here to export: only the
    /// selected session's transcript is, once no older page is left to fetch.
    func canExportTranscript(of sessionId: String) -> Bool {
        guard let transcript, transcript.sessionId == sessionId else { return false }
        return transcript.epoch != nil && transcript.olderPageBeforeIndex == nil
    }

    /// The conversation as the local Copy and Save Session as Markdown write it.
    func transcriptMarkdown(of sessionId: String, title: String, agentName: String?) -> String? {
        guard canExportTranscript(of: sessionId), let transcript else { return nil }
        let userNotice = RemoteWireMessage.oversizedNotice(kind: "user")
        let agentNotice = RemoteWireMessage.oversizedNotice(kind: "agent")
        let messages = transcript.messages.compactMap { message -> ACPMessage? in
            let text = message.text ?? ""
            switch message.kind {
            case "user": return ACPMessage.user(id: UUID(), messageId: nil, text: text, attachments: [])
            case "agent": return ACPMessage.agent(id: UUID(), messageId: nil, StreamingText(text))
            // A turn too large to forward keeps its place, with the notice
            // that replaced it as its body.
            case "systemNotice" where text == userNotice:
                return ACPMessage.user(id: UUID(), messageId: nil, text: text, attachments: [])
            case "systemNotice" where text == agentNotice:
                return ACPMessage.agent(id: UUID(), messageId: nil, StreamingText(text))
            default: return nil
            }
        }
        return ACPTranscriptMarkdown.document(title: title, agentName: agentName, messages: messages)
    }

    func selectChip(_ spec: ChipSpec, itemId: String) {
        let sent = drive { id in
            switch spec.source {
            case .model: .setModel(sessionId: id, modelId: itemId)
            case .mode: .setMode(sessionId: id, modeId: itemId)
            case .configOption(let configId):
                .setConfigOption(sessionId: id, configId: configId, value: .string(itemId))
            }
        }
        if sent {
            transcript?.applyOptimistic(spec, itemId: itemId)
        } else {
            deliveryError = Self.peerUnavailableMessage
        }
    }

    func setConfigValue(configId: String, value: ACPConfigValue) {
        let sent = drive { .setConfigOption(sessionId: $0, configId: configId, value: value) }
        if sent {
            if case .boolean(let flag) = value { transcript?.applyOptimistic(configId: configId, value: flag) }
        } else {
            deliveryError = Self.peerUnavailableMessage
        }
    }

    func toggleAutoRun() {
        let enabled = !(transcript?.config?.autoRunEnabled ?? false)
        if drive({ .setAutoRun(sessionId: $0, enabled: enabled) }) {
            transcript?.applyOptimisticAutoRun(enabled)
        } else {
            deliveryError = Self.peerUnavailableMessage
        }
    }

    func queueForceSend(_ itemId: String) { drive { .queueForceSend(sessionId: $0, itemId: itemId) } }
    func queueRemove(_ itemId: String) { drive { .queueRemove(sessionId: $0, itemId: itemId) } }
    func queueRetry(_ itemId: String) { drive { .queueRetry(sessionId: $0, itemId: itemId) } }
    func queueEdit(_ itemId: String) { drive { .queueEdit(sessionId: $0, itemId: itemId) } }
    func queueClear() { drive { .queueClear(sessionId: $0) } }
    func queueMove(_ itemId: String, to targetItemId: String) {
        drive { .queueMove(sessionId: $0, itemId: itemId, targetItemId: targetItemId) }
    }
    func queuePromote(_ itemId: String) { drive { .queuePromote(sessionId: $0, itemId: itemId) } }

    /// Stages an image for the next prompt. Returns why it was refused, or
    /// nil once it is staged.
    @discardableResult
    func addAttachment(_ data: Data, name: String?) -> String? {
        if let refusal = NativePeerComposerState.attachmentRefusal(data, staged: attachments.map(\.data)) {
            return refusal
        }
        guard let mimeType = ACPImageStaging.sniffMIME(data) else { return nil }
        attachments.append(NativePeerAttachment(name: name, mimeType: mimeType, data: data))
        return nil
    }

    func removeAttachment(_ id: UUID) {
        attachments.removeAll { $0.id == id }
    }

    /// Asks the host for `@` candidates; nil closes the picker.
    func searchMentions(_ query: String?) {
        guard query != mentionQuery else { return }
        mentionQuery = query
        // The shown candidates stay until the answer replaces them, so the
        // list doesn't flicker empty on every keystroke.
        let asked = query.map { query in
            transcript?.config?.supportsMentions == true
                && routeWhileOnline { .searchMentions(sessionId: $0, query: query) }
        } ?? false
        if !asked {
            mentionCandidates = []
            mentionCandidatesQuery = nil
        }
    }

    /// Stages a picked mention. `text` is the draft without the token being
    /// completed: staged mentions whose markers it lacks are dropped first,
    /// so a deleted pick can't claim the new marker. Returns why the pick
    /// was refused, or nil once it is staged.
    @discardableResult
    func addMention(_ mention: RemoteMention, in text: String) -> String? {
        mentions = RemoteComposerText.liveMentions(mentions, in: text)
        guard !mentions.contains(where: { $0.kind == mention.kind && $0.value == mention.value }) else { return nil }
        // The host refuses a prompt over its cap; say so before the send.
        guard mentions.count < RemoteAttachmentLimits.maxMentionCount else {
            return NativePeerComposerState.tooManyMentions
        }
        mentions.append(mention)
        return nil
    }

    private func resetMentions() {
        mentions = []
        mentionCandidates = []
        mentionCandidatesQuery = nil
        mentionQuery = nil
    }

    func stopSelected() { routeWhileOnline { .stop(sessionId: $0) } }

    /// Stops `sessionId`'s turn on its host, whether or not it is selected.
    /// Whether the Agents tab offers Follow up on `serverId`'s sessions.
    func canSendFollowUps(serverId: String) -> Bool {
        hosts?.canSubmitPrompts(serverId: serverId) == true
    }

    /// Sends the Agents tab's follow-up to a host session, as the local rail
    /// does: the draft clears once the host takes it, and is marked failed
    /// when it doesn't.
    func sendFollowUp(_ text: String, to sessionId: String) {
        guard let hosts,
              let id = RemoteFederatedSessionID.parse(sessionId, peers: Set(snapshot.groups.map(\.serverId))),
              railFollowUps[sessionId]?.delivery != .sending,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        railFollowUps[sessionId] = .init(text: text, delivery: .sending)
        Task {
            let delivered = await hosts.submitPrompt(text, to: id.sessionId, serverId: id.serverId)
            railFollowUps[sessionId]?.delivery = delivered ? .sent : .failed
            if delivered, railFollowUps[sessionId]?.text == text { railFollowUps[sessionId]?.text = "" }
        }
    }

    func stop(sessionId: String) {
        guard let downstream,
              snapshot.groups.first(where: { sessionId.hasPrefix($0.serverId + ":") })?.state.carriesSessions == true
        else { return }
        _ = federation.route(.stop(sessionId: sessionId), from: downstream)
    }
    func takeOver() { routeWhileOnline { .takeOver(sessionId: $0) } }

    func beginNewSession(
        peer: NativePeerGroup, repo: NativePeerRepoGroup, fixedWorktree: (id: String, projectId: String)? = nil,
        preferredMode: NativePeerNewSession.WorktreeMode = .existing
    ) {
        guard downstream != nil, peer.state.carriesSessions else { return }
        pendingSessionId = nil
        newSessionPrompt = nil
        newSession = NativePeerNewSession(
            serverId: peer.serverId, peerName: peer.name, projectId: fixedWorktree?.projectId ?? repo.projectId,
            repoName: repo.name, fixedWorktreeId: fixedWorktree?.id, preferredMode: preferredMode
        )
        requestNewSessionOptions()
    }

    /// A worktree's launch target, with the sidebar group kept for its display name.
    func newSessionTarget(
        in selection: NativePeerWorktreeSelection
    ) -> (peer: NativePeerGroup, repo: NativePeerRepoGroup, worktree: (id: String, projectId: String))? {
        guard let peer = snapshot.groups.first(where: { $0.serverId == selection.serverId }),
              peer.state.carriesSessions
        else { return nil }
        for repo in peer.repos(ordering: .manual) {
            guard let repoProjectId = repo.projectId,
                  let worktree = repo.worktrees.first(where: { $0.id == selection.worktreeId }),
                  let worktreeId = worktree.peerWorktreeId
            else { continue }
            return (peer, repo, (worktreeId, worktree.owningProjectId ?? repoProjectId))
        }
        return nil
    }

    /// The New Session sheet on `selection`; an `initialPrompt` waits in the
    /// created session's composer, as a local agent handoff's does.
    func beginNewSession(in selection: NativePeerWorktreeSelection, initialPrompt: String? = nil) {
        guard let target = newSessionTarget(in: selection) else { return }
        beginNewSession(peer: target.peer, repo: target.repo, fixedWorktree: target.worktree)
        if let initialPrompt, let sheet = newSession?.id { newSessionPrompt = (sheet, initialPrompt) }
    }

    /// Whether the selected worktree's host takes a new session, as Launch Agent and New Worktree ask.
    var canBeginNewSession: Bool { selectedWorktree.flatMap(newSessionTarget(in:)) != nil }

    /// New Worktree on the selected worktree's repo: the New Session sheet, starting in a new worktree.
    func beginNewWorktreeSession() {
        guard let selection = selectedWorktree, let target = newSessionTarget(in: selection) else { return }
        beginNewSession(peer: target.peer, repo: target.repo, preferredMode: .new)
    }

    func createNewSession(worktreeId: String?, agentId: String, modelId: String?, effortId: String?) {
        guard let request = newSession, request.phase != .creating, let downstream,
              let worktreeId = request.fixedWorktreeId ?? worktreeId else { return }
        newSession?.phase = .creating
        let token = request.id
        let sent = federation.request(
            .createSession(worktreeId: worktreeId, agentId: agentId, modelId: modelId, effortId: effortId),
            toPeer: request.serverId, from: downstream
        ) { [weak self] reply in self?.applyNewSessionReply(reply, token: token) }
        if !sent { newSession?.phase = .failed(Self.peerUnavailableMessage) }
    }

    /// Asks the peer to create a worktree from `base` and start the session
    /// in it, as one request.
    func createNewWorktreeSession(base: String, branch: String, agentId: String, modelId: String?, effortId: String?) {
        guard let request = newSession, request.phase != .creating, request.fixedWorktreeId == nil,
              let projectId = request.projectId, downstream != nil else { return }
        newSession?.phase = .creating
        requestWorktreeSession(
            consent: supportsRepoHookApproval(request.serverId) ? .ask : nil, token: request.id
        ) { consent in
            .createWorktreeSession(
                projectId: projectId, base: base, branch: branch, agentId: agentId,
                modelId: modelId, effortId: effortId, repoHook: consent)
        }
    }

    /// Sends `create` with `consent`. A hook the peer holds it for is put to
    /// this Mac's user, and the same create sent again with the answer.
    private func requestWorktreeSession(
        consent: RepoHookConsent?, token: UUID,
        _ create: @escaping @Sendable (RepoHookConsent?) -> RemoteClientMessage
    ) {
        guard let request = newSession, request.id == token else { return }
        guard let downstream else {
            newSession?.phase = .failed(Self.peerUnavailableMessage)
            return
        }
        let sent = federation.request(create(consent), toPeer: request.serverId, from: downstream) { [weak self] reply in
            guard case .worktreeSessionNeedsRepoHookApproval(let hook) = reply else {
                self?.applyNewSessionReply(reply, token: token)
                return
            }
            self?.answerRepoHook(hook, token: token, create)
        }
        if !sent { newSession?.phase = .failed(Self.peerUnavailableMessage) }
    }

    private func answerRepoHook(
        _ hook: PeerRepoHook, token: UUID,
        _ create: @escaping @Sendable (RepoHookConsent?) -> RemoteClientMessage
    ) {
        guard let serverId = newSession?.serverId, newSession?.id == token else { return }
        Task { [weak self] in
            guard let decision = await self?.decideRepoHook(serverId, hook, .peerWorktreeCreate),
                  let self, newSession?.id == token, newSession?.phase == .creating else { return }
            switch decision {
            case .approve: requestWorktreeSession(consent: .approve(hash: hook.hash), token: token, create)
            case .skip: requestWorktreeSession(consent: .skip, token: token, create)
            case .retry, .cancel: newSession?.phase = .editing
            }
        }
    }

    func cancelNewSession() {
        newSession = nil
    }

    /// Asks `serverId` for a project's branches, as the new-session sheet does.
    /// No reply comes if the peer drops before answering.
    func requestBranches(
        projectId: String, serverId: String, reply: @escaping @MainActor (NativePeerNewSession.Branches) -> Void
    ) {
        let sent = downstream.map { downstream in
            federation.request(.listBranches(projectId: projectId), toPeer: serverId, from: downstream) { message in
                switch message {
                case .branchList(let id, let names, let preferredBase) where id == projectId:
                    reply(.loaded(names: names, preferredBase: preferredBase))
                case .branchListFailed(let id, let failure) where id == projectId:
                    reply(.failed(failure))
                default:
                    break
                }
            }
        } ?? false
        if !sent { reply(.failed(Self.peerUnavailableMessage)) }
    }

    /// The selected worktree, when it belongs to the sheet's peer.
    var newSessionDefaultWorktreeId: String? {
        guard let request = newSession, let selectedWorktree, selectedWorktree.serverId == request.serverId
        else { return nil }
        return worktree(selectedWorktree)?.peerWorktreeId
    }

    private func requestNewSessionOptions() {
        guard let request = newSession, let downstream else { return }
        let token = request.id
        func send(_ message: RemoteClientMessage) -> Bool {
            federation.request(message, toPeer: request.serverId, from: downstream) { [weak self] reply in
                self?.applyNewSessionReply(reply, token: token)
            }
        }
        let sent: Bool
        if request.fixedWorktreeId != nil {
            sent = send(.listAgents)
        } else {
            sent = send(.listWorktrees) && send(.listAgents)
                && (request.projectId.map { send(.listBranches(projectId: $0)) } ?? true)
        }
        if !sent { newSession?.phase = .failed(Self.peerUnavailableMessage) }
    }

    private func applyNewSessionReply(_ reply: RemoteServerMessage, token: UUID) {
        guard let request = newSession, request.id == token else { return }
        switch reply {
        case .worktreeList(let all):
            newSession?.worktrees = NativePeerNewSession.worktrees(
                all, projectId: request.projectId, repoName: request.repoName
            )
        case .agentList(let agents):
            newSession?.agents = agents
        case .branchList(let projectId, let names, let preferredBase) where projectId == request.projectId:
            newSession?.branches = .loaded(names: names, preferredBase: preferredBase)
        case .branchListFailed(let projectId, let message) where projectId == request.projectId:
            newSession?.branches = .failed(message)
        case .createSessionFailed(let message):
            newSession?.phase = .failed(message)
        case .worktreeSessionCreationFailed(_, let message, let worktreeId):
            newSession?.phase = .failed(message)
            // The worktree exists without its session: list it, so the sheet
            // can offer it instead of creating a second one.
            guard let worktreeId, let downstream else { return }
            newSession?.recoveredWorktreeId = worktreeId
            _ = federation.request(.listWorktrees, toPeer: request.serverId, from: downstream) { [weak self] reply in
                self?.applyNewSessionReply(reply, token: token)
            }
        case .sessionCreated(let summary), .worktreeSessionCreated(let summary):
            newSession = nil
            if let prompt = newSessionPrompt, prompt.sheet == token {
                composerState(for: summary.id).replaceDraft(ACPComposerDraft(segments: [.text(prompt.text)]))
            }
            newSessionPrompt = nil
            pendingSessionId = summary.id
            refresh()
        default:
            break
        }
    }

    /// Fails the open sheet while its peer is away, and reloads its options
    /// when the peer is back.
    private func reconcileNewSession() {
        guard let request = newSession else { return }
        let online = snapshot.groups.first { $0.serverId == request.serverId }?.state.carriesSessions == true
        let unavailable = NativePeerNewSession.Phase.failed(Self.peerUnavailableMessage)
        if !online, request.phase != unavailable {
            newSession?.phase = unavailable
        } else if online, request.phase == unavailable {
            newSession?.phase = .editing
            requestNewSessionOptions()
        }
    }

    /// Re-asks the peer for the selected session's changes and file tree.
    /// Replies land through `receive`.
    func reloadWorkspace() {
        // Nothing to read yet: no retry to queue either.
        guard canReadWorkspace else { return }
        // A request already in flight (e.g. the user hit refresh while the
        // initial load was still out) skips its send; queue a retry so the
        // eventual reply doesn't stand in as current.
        if !requestChanges() { changesRequestOutdated = true }
        reloadFileTreeAndDocument()
    }

    /// Reads the changes again, as the pane does while it shows them. Only
    /// a reply that differs goes on to read the file tree and open document.
    // ponytail: polled, as hosts push no working-tree events; a host-side watcher would replace it.
    func pollChanges() {
        if requestChanges() {
            changesPollInFlight = true
        } else if workspaceSummary?.isFolder == true {
            // A folder has no changes to compare: its tree is the poll.
            loadFileTree()
        }
        // Equal stats can hide an edit, so an open working-tree diff, or an
        // image preview (no editor buffer watches it), is read again without
        // showing it loading; an unchanged reply keeps it as is.
        if let document = workspace.document, Self.pollsDocument(document),
           !documentRequestsInFlight.contains(document) {
            documentRequestsInFlight.insert(document)
            if !sendDocumentRead(document) { documentRequestsInFlight.remove(document) }
        }
    }

    nonisolated static func pollsDocument(_ document: NativePeerWorkspace.Document) -> Bool {
        switch document {
        // A checkpoint's diff compares against the working file.
        case .diff, .checkpointDiff: true
        case .file(let path): ImageFileType.isSupported(relativePath: path)
        case .commitDiff, .stashDiff, .skill: false
        }
    }

    private func reloadFileTreeAndDocument() {
        if !loadFileTree() { fileTreeRequestOutdated = true }
        // An open diff or file is otherwise left showing its old snapshot —
        // neither a summary change nor the toolbar's manual refresh touches
        // it, since both only route through this method.
        if let document = workspace.document, !open(document) {
            documentRequestOutdated = true
        }
    }

    @discardableResult
    func requestChanges() -> Bool {
        guard canReadWorkspace else { return false }
        // A session's own summary, as `refresh()` compares it; the group's
        // only for an idle worktree.
        workspaceSummary = selectedSessionId != nil ? selectedRow?.worktree : selectedWorktreeGroup?.worktree
        workspaceHostSnapshot = selectedWorktreeGroup?.host?.snapshot
        // A folder project has no git, so there are no changes to ask for.
        guard workspaceSummary?.isFolder != true, !changesRequestInFlight else { return false }
        changesRequestInFlight = true
        workspace.beginChangesLoad()
        let mode = comparisonMode()
        let base = comparisonBase
        if !routeWorkspaceRead(.changes(comparisonMode: mode, base: base), session: {
            .listChanges(sessionId: $0, comparisonMode: mode, base: base)
        }) {
            changesRequestInFlight = false
            workspace.markUnavailable()
            return false
        }
        return true
    }

    /// Whether the selected worktree's host compares its changes against a branch picked here.
    var canPickComparisonBase: Bool {
        guard let serverId = selectedPeer?.serverId ?? selectedWorktree?.serverId else { return false }
        return hosts?.servesComparisonBase(serverId: serverId) == true
    }

    /// The branch the selected worktree's changes, diffs and file badges
    /// compare against, as picked in the Commits header; nil leaves the
    /// host's base branch. Kept per worktree for the app's run, as a local
    /// worktree keeps its pick.
    var comparisonBase: String? {
        guard canPickComparisonBase, let selectedWorktree else { return nil }
        return comparisonBases[selectedWorktree]
    }

    /// Compares the selected worktree against `branch`, and reads it again.
    func selectComparisonBase(_ branch: String) {
        guard canPickComparisonBase, let selectedWorktree, comparisonBases[selectedWorktree] != branch else { return }
        comparisonBases[selectedWorktree] = branch
        reloadWorkspace()
    }

    /// Whether the selected worktree's host lists the files git ignores or excludes.
    var canShowIgnoredFiles: Bool {
        guard let serverId = selectedPeer?.serverId ?? selectedWorktree?.serverId else { return false }
        return hosts?.servesIgnoredFiles(serverId: serverId) == true
    }

    /// Whether file listings ask the host for ignored and excluded files too.
    private var includesIgnoredFiles: Bool { showsIgnoredFiles() && canShowIgnoredFiles }

    /// Lists the files again after "Show ignored or excluded files" changed.
    func showIgnoredFilesChanged() {
        guard canShowIgnoredFiles else { return }
        if !loadFileTree() { fileTreeRequestOutdated = true }
    }

    @discardableResult
    func loadFileTree() -> Bool {
        guard canReadWorkspace, workspace.beginRootLoad() else { return false }
        guard !fileTreeRequestInFlight else { return false }
        fileTreeRequestInFlight = true
        let mode = comparisonMode()
        let ignored = includesIgnoredFiles
        let base = comparisonBase
        if !routeWorkspaceRead(.files(path: nil, comparisonMode: mode, includeIgnored: ignored ? true : nil, base: base), session: {
            .listFiles(sessionId: $0, path: nil, comparisonMode: mode, includeIgnored: ignored, base: base)
        }) {
            fileTreeRequestInFlight = false
            workspace.markUnavailable()
            return false
        }
        return true
    }

    func loadFileTreeChildren(path: String) {
        guard canReadWorkspace, workspace.beginChildrenLoad(path: path) else { return }
        let mode = comparisonMode()
        let ignored = includesIgnoredFiles
        let base = comparisonBase
        if !routeWorkspaceRead(.files(path: path, comparisonMode: mode, includeIgnored: ignored ? true : nil, base: base), session: {
            .listFiles(sessionId: $0, path: path, comparisonMode: mode, includeIgnored: ignored, base: base)
        }) {
            workspace.markUnavailable()
        }
    }

    func loadCommitFiles(sha: String) {
        guard canReadWorkspace, workspace.beginCommitFilesLoad(sha: sha) else { return }
        if !routeWorkspaceRead(.commitFiles(sha: sha), session: { .listCommitFiles(sessionId: $0, sha: sha) }) {
            workspace.markUnavailable()
        }
    }

    /// Opens a skill command's `SKILL.md`, which the session's host reads.
    @discardableResult
    func openSkill(_ suggestion: ACPPromptSuggestion) -> Bool {
        open(.skill(command: suggestion.command))
    }

    /// Opens `document`, or — when it's already the open one — refreshes it.
    /// A refresh is gated the same way changes/file-tree refreshes are: a
    /// request already in flight for this same document skips the send, and
    /// `reloadWorkspace()` queues a retry. Opening a genuinely different
    /// document always proceeds; whatever was in flight for the previous one
    /// no longer matters.
    @discardableResult
    func open(_ document: NativePeerWorkspace.Document) -> Bool {
        guard canReadWorkspace else { return false }
        openedReview = nil
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedWebPreview = nil
        // A refresh, or the history's own row, keeps the history open; any other document replaces it.
        if let history = openedFileHistory, document != workspace.document, document != history.selectedDocument {
            openedFileHistory = nil
        }
        // Likewise the commit's own file keeps its tab open.
        if let commit = openedCommit, document != workspace.document, document != commit.selectedDocument {
            openedCommit = nil
        }
        if document != workspace.document {
            documentRequestOutdated = false
            hostFileRefusals = [:]
        }
        workspace.beginDocument(document)
        guard !documentRequestsInFlight.contains(document) else {
            // A request for this exact document is already outstanding —
            // whether it's the one already open (a refresh) or one just
            // returned to (A→B→A, sharing the peer's still-outstanding
            // request key) — so don't resend a duplicate the peer would
            // drop; queue a retry for when that reply lands instead.
            documentRequestOutdated = true
            return false
        }
        documentRequestsInFlight.insert(document)
        let sent = sendDocumentRead(document)
        if !sent {
            documentRequestsInFlight.remove(document)
            workspace.markUnavailable()
            return false
        }
        return true
    }

    /// Sends `document`'s read: an image diff's two sides when its host serves file bytes, else its text read.
    private func sendDocumentRead(_ document: NativePeerWorkspace.Document) -> Bool {
        imageDiffRead = nil
        // A stash's or checkpoint's sides are revisions only a newer host reads.
        let newerRevisions = switch document {
        case .stashDiff, .checkpointDiff: true
        case .diff, .commitDiff, .file, .skill: false
        }
        if let target = hostBytesTarget,
           !newerRevisions || hosts?.servesImageRevisions(serverId: target.serverId) == true,
           let plan = workspace.imageDiffPlan(for: document, comparisonMode: comparisonMode(), base: comparisonBase) {
            imageDiffRead = (document, plan)
            return readImageDiff(document, plan: plan, target: target)
        }
        return switch document {
        case .diff(let path, let stage):
            routeWorkspaceRead(.fileDiff(
                path: path, stage: stage?.rawValue, comparisonMode: comparisonMode(), base: comparisonBase
            )) {
                .fileDiff(
                    sessionId: $0,
                    path: path,
                    stage: stage?.rawValue,
                    comparisonMode: comparisonMode(),
                    base: comparisonBase
                )
            }
        case .commitDiff(let path, let sha):
            routeWorkspaceRead(.commitDiff(sha: sha, path: path)) { .commitFileDiff(sessionId: $0, sha: sha, path: path) }
        case .file(let path):
            if ImageFileType.isSupported(relativePath: path), let target = hostBytesTarget {
                routeHostRead(.fileBytes(path: path, revision: nil), to: target)
            } else {
                routeWorkspaceRead(.file(path: path)) { .readFile(sessionId: $0, path: path) }
            }
        case .stashDiff, .checkpointDiff:
            readHostDiff(document)
        case .skill(let command):
            routeWhileOnline { .readSkill(sessionId: $0, command: command) }
        }
    }

    func closeDocument() {
        workspace.closeDocument()
        hostFileRefusals = [:]
    }

    /// Reads a stash or checkpoint file's diff over the selected worktree's
    /// host channel, whether or not a session is selected: only the host
    /// serves stashes and checkpoints.
    private func readHostDiff(_ document: NativePeerWorkspace.Document) -> Bool {
        guard let hosts, let selection = selectedWorktree, let host = selectedWorktreeGroup?.host else { return false }
        let serverId = selection.serverId
        let read: @MainActor () async -> Result<HostDiff, NativePeerReviewGitClientError>
        switch document {
        case .stashDiff(let file, let stash) where hosts.servesStash(serverId: serverId):
            read = { await hosts.stashDiff(stash, path: file.path, in: host, serverId: serverId) }
        case .checkpointDiff(let path, let id) where hosts.servesCheckpoints(serverId: serverId):
            read = { await hosts.checkpointDiff(id, path: path, in: host, serverId: serverId) }
        default:
            return false
        }
        let epoch = workspaceEpoch
        Task { [weak self] in
            let result = await read()
            guard let self, workspaceEpoch == epoch else { return }
            workspace.finishDocument(document, with: result)
            hostDocumentReadLanded(document)
        }
        return true
    }

    /// Reads both sides of an image diff over `target`'s host channel.
    private func readImageDiff(
        _ document: NativePeerWorkspace.Document, plan: NativePeerWorkspace.ImageDiffPlan,
        target: (serverId: String, worktree: PeerHostWorktree)
    ) -> Bool {
        guard let hosts else { return false }
        func read(_ side: NativePeerWorkspace.ImageDiffPlan.Side?) async -> NativePeerWorkspace.ImageSide {
            guard let side else { return .missing }
            return NativePeerWorkspace.imageSide(await hosts.read(
                .fileBytes(path: side.path, revision: side.revision), in: target.worktree, serverId: target.serverId))
        }
        let epoch = workspaceEpoch
        Task { [weak self] in
            // ponytail: the sides are read one after the other; read them together if the wait shows.
            let before = await read(plan.before)
            let after = await read(plan.after)
            guard let self, workspaceEpoch == epoch else { return }
            workspace.finishImageDiff(document, plan: plan, before: before, after: after)
            hostDocumentReadLanded(document)
        }
        return true
    }

    /// Clears a landed host read's in-flight marker and sends a retry queued while it was out.
    private func hostDocumentReadLanded(_ document: NativePeerWorkspace.Document) {
        documentRequestsInFlight.remove(document)
        if documentRequestOutdated, workspace.document == document {
            documentRequestOutdated = false
            open(document)
        }
    }

    func openReview(_ sessionID: String, serverId: String, worktree: PeerHostWorktree) {
        workspace.closeDocument()
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedFileHistory = nil
        openedCommit = nil
        openedWebPreview = nil
        openedReview = NativePeerReviewSelection(serverId: serverId, worktree: worktree, sessionID: sessionID)
        reviewOpenings += 1
    }

    /// Selects the host worktree, then opens its review `sessionID`, as a
    /// review notice's click does. Nothing opens once the host no longer lists the worktree.
    func openHostReview(serverId: String, worktreeID: String, sessionID: String) {
        selectHostWorktree(serverId: serverId, worktreeID: worktreeID)
        guard let host = worktrees(on: serverId).first(where: { $0.peerWorktreeId == worktreeID })?.host else { return }
        openReviewTab(sessionID, serverId: serverId, worktree: host)
    }

    func closeReview() {
        openedReview = nil
    }

    func openCommitEditor(_ selection: NativePeerCommitEditorSelection) {
        workspace.closeDocument()
        openedReview = nil
        openedFileHistory = nil
        openedCommit = nil
        openedWebPreview = nil
        openedMergeConflict = nil
        openedCommitEditor = selection
    }

    func closeCommitEditor() {
        openedCommitEditor = nil
    }

    /// Opens `selection`'s conflicted file in the merge editor over the center pane.
    func openMergeConflict(_ selection: NativePeerMergeConflictSelection) {
        workspace.closeDocument()
        openedReview = nil
        openedFileHistory = nil
        openedCommit = nil
        openedWebPreview = nil
        openedCommitEditor = nil
        openedMergeConflict = selection
    }

    func closeMergeConflict() {
        openedMergeConflict = nil
    }

    /// Opens `path`'s history over the center pane, read over the selected worktree's host channel.
    func openFileHistory(path: String) {
        guard let target = hostHistoryTarget else { return }
        openedReview = nil
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedCommit = nil
        openedWebPreview = nil
        openedFileHistory = NativePeerFileHistory(
            worktreeId: target.worktree.snapshot.worktree.id, path: path,
            // Opened again from within a history: closing still returns to what was open before the first.
            previousDocument: openedFileHistory.map(\.previousDocument) ?? workspace.document
        )
        workspace.closeDocument()
        loadFileHistory()
    }

    /// Reads the open history again, as Retry does.
    func loadFileHistory() {
        guard let history = openedFileHistory, let target = hostHistoryTarget,
              target.worktree.snapshot.worktree.id == history.worktreeId else { return }
        openedFileHistory?.listing = .loading
        // A replaced or reloaded history of the same file must not take this read's answer.
        let load = UUID()
        openedFileHistory?.load = load
        let stillWanted: @MainActor () -> Bool = { [weak self] in self?.openedFileHistory?.load == load }
        if !routeHostRead(.fileHistory(path: history.path), to: target, stillWanted: stillWanted) {
            openedFileHistory?.listing = .failed(NativePeerWorkspace.offlineMessage)
        }
    }

    /// Selects a history row, opening its commit's diff of the file beside the list.
    func selectFileHistoryEntry(_ entry: HostFileHistoryEntry) {
        guard openedFileHistory != nil else { return }
        openedFileHistory?.selectedSha = entry.commit.sha
        // An image diff plans its sides from the commit's file row (added, renamed, deleted): load it, and
        // its landing re-plans the open diff.
        if ImageFileType.isSupported(relativePath: entry.pathAtCommit) { loadCommitFiles(sha: entry.commit.sha) }
        open(.commitDiff(path: entry.pathAtCommit, sha: entry.commit.sha))
    }

    /// Closes the history, returning to the document open before it.
    func closeFileHistory() {
        guard let history = openedFileHistory else { return }
        openedFileHistory = nil
        // `open` also declines a document whose read is still in flight, which it keeps showing; only a
        // workspace that can't be read leaves the history's diff behind as the plain document.
        if let previous = history.previousDocument, canReadWorkspace {
            open(previous)
        } else {
            closeDocument()
        }
    }

    /// Opens `url`, `runID`'s forwarded endpoint on this Mac, over the center
    /// pane. Only that port on this Mac's loopback is reachable from it.
    /// Nothing opens once `selection`, the worktree that asked, is no longer
    /// selected or the run stopped while its forward started.
    func openWebPreview(_ url: URL, serverId: String, runID: String, hostName: String,
                        from selection: NativePeerWorktreeSelection?) {
        guard selection != nil, selectedWorktree == selection,
              hosts?.isRunning(runID, serverId: serverId) == true else { return }
        workspace.closeDocument()
        openedReview = nil
        openedCommitEditor = nil
        openedMergeConflict = nil
        openedFileHistory = nil
        openedCommit = nil
        let pin = WebPreviewLoopbackPin(url)
        if let reused = openedWebPreview.flatMap({
            $0.serverId == serverId && $0.runID == runID && $0.browser.allowedLoopback == pin ? $0.browser : nil
        }) {
            // Open returns to the endpoint, even when the page moved on.
            reused.navigate(url)
            openedWebPreview = NativePeerWebPreview(serverId: serverId, runID: runID, url: url, browser: reused)
            return
        }
        let browser = WebPreviewBrowser(ownerKey: "peer:\(serverId):\(runID)", remoteHost: hostName, allowedLoopback: pin)
        openedWebPreview = NativePeerWebPreview(serverId: serverId, runID: runID, url: url, browser: browser)
    }

    func closeWebPreview() {
        openedWebPreview = nil
    }

    func requestCheckpointRestore(_ id: CheckpointID) {
        pendingCheckpointRestore = id
    }

    func takeCheckpointRestore() -> CheckpointID? {
        defer { pendingCheckpointRestore = nil }
        return pendingCheckpointRestore
    }

    @discardableResult
    func fetchOlder() -> Bool {
        guard !isFetchingOlderMessages,
              let before = transcript?.olderPageBeforeIndex
        else { return false }
        isFetchingOlderMessages = true
        guard routeWhileOnline({
            .fetchOlder(
                sessionId: $0, beforeIndex: before, limit: RemoteTranscriptSync.tailWindow
            )
        }) else {
            isFetchingOlderMessages = false
            return false
        }
        return true
    }

    func decidePermission(requestId: Int, optionId: String) {
        guard transcript?.pendingPermission?.requestId == requestId else { return }
        routeDrive { .permissionDecision(sessionId: $0, requestId: requestId,
                                          optionId: optionId, persistScope: nil) }
    }

    func answerQuestion(requestId: Int, answers: [RemoteQuestionAnswer]) {
        guard transcript?.pendingQuestion?.requestId == requestId else { return }
        routeDrive { .questionAnswer(sessionId: $0, requestId: requestId, answers: answers) }
    }

    func respondToPlan(requestId: JSONRPCID, action: String, reason: String? = nil) {
        guard transcript?.pendingPlan?.requestId == requestId else { return }
        let responseReason: String?
        if action == "reject" {
            let trimmed = (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            responseReason = trimmed
        } else {
            responseReason = reason
        }
        routeDrive { .planResponse(sessionId: $0, requestId: requestId, action: action, reason: responseReason) }
    }

    func respondToElicitation(requestId: String, action: String,
                               content: [String: ACPElicitationValue]? = nil) {
        guard let pending = transcript?.pendingElicitation,
              pending.requestId == requestId,
              pending.mode != "url" || action != "accept"
        else { return }
        sendElicitationResponse(requestId: requestId, action: action, content: content)
    }

    func openElicitationURL(
        requestId: String,
        openURL: @MainActor (URL, @escaping @MainActor (Bool) -> Void) -> Void,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let pending = transcript?.pendingElicitation,
              pending.requestId == requestId,
              pending.mode == "url",
              let rawURL = pending.url,
              let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            completion(false)
            return
        }

        openURL(url) { [weak self] didOpen in
            guard didOpen else {
                completion(false)
                return
            }
            self?.sendElicitationResponse(requestId: requestId, action: "accept", content: [:])
            completion(true)
        }
    }

    private func sendElicitationResponse(requestId: String, action: String,
                                          content: [String: ACPElicitationValue]?) {
        guard transcript?.pendingElicitation?.requestId == requestId else { return }
        routeDrive { .elicitationResponse(sessionId: $0, requestId: requestId,
                                           action: action, content: content) }
    }

    /// Drives the selected session, taking the writer lease first when this
    /// Mac doesn't hold it. Both frames ride the same ordered connection, so
    /// the host handles `takeOver` before the verb.
    @discardableResult
    private func drive(_ makeMessage: (String) -> RemoteClientMessage) -> Bool {
        guard let transcript, transcript.epoch != nil, !transcript.isClosed else { return false }
        if !transcript.canDrive, !routeWhileOnline({ .takeOver(sessionId: $0) }) { return false }
        return routeWhileOnline(makeMessage)
    }

    private func routeDrive(_ makeMessage: (String) -> RemoteClientMessage) {
        guard transcript?.canDrive == true else { return }
        routeWhileOnline(makeMessage)
    }

    @discardableResult
    private func routeWhileOnline(_ makeMessage: (String) -> RemoteClientMessage) -> Bool {
        guard let selectedSessionId, let downstream,
              selectedPeer?.state.carriesSessions == true else { return false }
        return federation.route(makeMessage(selectedSessionId), from: downstream)
    }

    /// Sends a Changes or Files read: the session's own request while a
    /// session is selected, else `read` of the selected worktree over its
    /// host's channel. An answer after the selection moved is dropped.
    private func routeWorkspaceRead(_ read: HostWorktreeRead, session: (String) -> RemoteClientMessage) -> Bool {
        if selectedSessionId != nil { return routeWhileOnline(session) }
        guard let target = hostReadTarget else { return false }
        return routeHostRead(read, to: target)
    }

    /// Sends `read` over `target`'s host channel and applies the answer, as a workspace reply.
    /// `stillWanted` drops an answer its caller has since superseded, beyond a selection change.
    private func routeHostRead(
        _ read: HostWorktreeRead, to target: (serverId: String, worktree: PeerHostWorktree),
        stillWanted: @escaping @MainActor () -> Bool = { true }
    ) -> Bool {
        guard let hosts else { return false }
        let epoch = workspaceEpoch
        let worktreeId = target.worktree.snapshot.worktree.id
        Task { [weak self] in
            let reply = await hosts.read(read, in: target.worktree, serverId: target.serverId)
            // The selection moved since: the answer is no longer wanted. A
            // lost host channel is not a selection change, so its failure
            // still clears this read's in-flight marker below.
            guard let self, workspaceEpoch == epoch, stillWanted() else { return }
            // Unanswered, refused, or cut off by a disconnect: fail just this
            // read, as a failure reply would.
            let answer = reply.flatMap { $0.sessionId == worktreeId ? $0 : nil } ?? Self.unserved(read, worktreeId: worktreeId)
            _ = applyWorkspaceReply(answer)
        }
        return true
    }

    /// The failure reply standing in for a host-channel read with no answer.
    private static func unserved(_ read: HostWorktreeRead, worktreeId id: String) -> RemoteServerMessage {
        switch read {
        case .changes: .changeListFailed(sessionId: id, reason: .unknown, message: nil)
        case .fileDiff(let path, let stage, _, _):
            .fileDiffFailed(sessionId: id, path: path, stage: stage, reason: .unknown, message: nil)
        case .files(let path, _, _, _): .fileTreeFailed(sessionId: id, path: path, reason: .unknown, message: nil)
        case .commitFiles(let sha): .commitFilesFailed(sessionId: id, sha: sha, reason: .unknown, message: nil)
        case .commitDiff(let sha, let path):
            .commitDiffFailed(sessionId: id, sha: sha, path: path, reason: .unknown, message: nil)
        case .rangeFiles(let base, let head, let threeDot):
            .commitFilesFailed(
                sessionId: id, sha: HostWorktreeRead.rangeSpec(base: base, head: head, threeDot: threeDot),
                reason: .unknown, message: nil)
        case .rangeDiff(let base, let head, let threeDot, let path, _):
            .commitDiffFailed(
                sessionId: id, sha: HostWorktreeRead.rangeSpec(base: base, head: head, threeDot: threeDot), path: path,
                reason: .unknown, message: nil)
        case .file(let path), .fileBytes(let path, _), .transcriptImage(let path):
            .fileUnavailable(sessionId: id, path: path, reason: .unknown, byteSize: nil, message: nil)
        case .fileHistory(let path): .fileHistoryFailed(sessionId: id, path: path, reason: .unknown, message: nil)
        }
    }

    private static func appending(_ text: String, to draft: String) -> String {
        draft.isEmpty ? text : draft + "\n" + text
    }

    nonisolated static let genericPromptRejectedMessage = "Prompt was not delivered. Your draft was kept."

    /// The host refuses prompts while its agent cannot run; say why.
    nonisolated static func promptRejectedMessage(_ reason: String?) -> String {
        guard let reason else { return genericPromptRejectedMessage }
        return "Prompt was not delivered: \(reason.trimmingCharacters(in: CharacterSet(charactersIn: ". "))). Your draft was kept."
    }

    /// What the composer's error line shows. A generic rejection gives way
    /// to one that says why once the session reports its agent issue, which
    /// can arrive after the rejection.
    nonisolated static func composerMessage(deliveryError: String?, notice: String?, agentIssue: RemoteAgentIssue?) -> String? {
        if deliveryError == genericPromptRejectedMessage, let agentIssue {
            return promptRejectedMessage(agentIssue.message)
        }
        return deliveryError ?? notice ?? agentIssue?.message
    }

    private static let unconfirmedDeliveryMessage = "Peer session changed before delivery could be confirmed. Your draft was kept."

    /// Pending sends keep their subscription until delivery settles, even
    /// when another session is selected. Re-selection also replays the queue.
    private func handleSuspendedPrompt(_ message: RemoteServerMessage) -> Bool {
        guard let sessionId = message.sessionId, sessionId != selectedSessionId,
              var suspended = suspendedPrompts[sessionId] else { return false }
        switch message {
        case .transcriptSnapshot(_, _, _, _, _, _, let epoch, _, _),
             .transcriptDelta(_, _, _, _, let epoch, _, _):
            suspended.replayEpoch = epoch
        case .sessionClosed:
            suspended.needsResubscribe = true
        case .sessionConfig(let config):
            suspended.agentIssue = config.agentIssue
        default: break
        }
        let rejected: Bool = if case .promptRejected = message { true } else { false }
        let rejectionReason: String? = if case .promptRejected(_, let reason) = message { reason } else { nil }
        let confirmed = suspended.isConfirmed(by: message)
        let superseded: Bool
        if case .queueState = message, let epoch = suspended.replayEpoch, let sentEpoch = suspended.prompt.epoch {
            superseded = epoch != sentEpoch
        } else {
            superseded = false
        }
        guard rejected || confirmed || superseded else {
            suspendedPrompts[sessionId] = suspended
            return false
        }
        suspendedPrompts.removeValue(forKey: sessionId)
        if confirmed {
            let composer = composerState(for: sessionId)
            if composer.revision == suspended.prompt.composerRevision,
               composer.draft == suspended.prompt.composerDraft { composer.replaceDraft(.empty) }
        } else {
            composerErrors[sessionId] = superseded
                ? Self.unconfirmedDeliveryMessage : Self.promptRejectedMessage(rejectionReason ?? suspended.agentIssue?.message)
        }
        if let downstream { _ = federation.route(.unsubscribe(sessionId: sessionId), from: downstream) }
        if confirmed {
            suspended.completion?(true)
        } else {
            restoreRejectedPrompt(suspended.prompt, sessionId: sessionId, completion: suspended.completion)
        }
        return true
    }

    private func restoreRejectedPrompt(
        _ submitted: PendingPrompt, sessionId: String, completion: (@MainActor (Bool) -> Void)?
    ) {
        let composer = composerState(for: sessionId)
        let nextDraft = composer.revision == submitted.composerRevision ? ACPComposerDraft.empty : composer.draft
        let restored = submitted.composerDraft.appending(nextDraft)
        // Settle the mounted editor first; its callback may restore the submitted
        // snapshot. The session owner then preserves both durable drafts.
        completion?(false)
        composer.replaceDraft(restored)
        if selectedSessionId == sessionId { draft = restored.plainText }
    }

    private func rejectPendingPrompt(message: String) {
        let completion = promptCompletion
        let submitted = pendingPrompt
        pendingPrompt = nil
        promptCompletion = nil
        pendingPromptExpectedIndex = nil
        deliveryError = message
        if let submitted, let selectedSessionId {
            restoreRejectedPrompt(submitted, sessionId: selectedSessionId, completion: completion)
        }
    }

    private func receive(_ message: RemoteServerMessage) {
        defer { reconcileVisualSubmissions() }
        if case .visualAidRejected(let sessionId, let visualId, _, let requestId) = message,
           let requestId, let submission = visualSubmissions[requestId],
           submission.sessionId == sessionId, submission.visualId.uuidString == visualId {
            finishVisual(requestId, accepted: false)
            return
        }
        // Tab actions answer for any session, not just the selected one. A
        // reply to a request the user has since moved on from, or retried,
        // is dropped.
        switch message {
        case .sessionTabActionSucceeded(let sessionId), .sessionTabActionFailed(let sessionId, _):
            // Opens target history sessions and closes open tabs, so a
            // session never has both in flight: no open pending means a close.
            guard tabOpensInFlight[sessionId] != nil else {
                if case .sessionTabActionFailed(_, let text) = message, closingSessionIds.remove(sessionId) != nil {
                    tabCloseError = text
                }
                return
            }
            let remaining = (tabOpensInFlight[sessionId] ?? 1) - 1
            tabOpensInFlight[sessionId] = remaining > 0 ? remaining : nil
            if case .sessionTabActionFailed(_, let text) = message, remaining <= 0, pendingSessionId == sessionId {
                pendingSessionId = nil
                sessionTabError = text
            }
            return
        case .referenceSummaries(let sessionId, let entries):
            // Lookups wait on this whichever session is showing.
            receiveReferenceSummaries(sessionId: sessionId, entries: entries)
            return
        case .artifactContents, .artifactUnavailable:
            // Settles the reads it answers, by session, path and Version.
            receiveArtifactAnswer(message)
            return
        case .queueEditRestored(let sessionId, _, let text):
            // The edit was requested from the session it names; the reply
            // can land after the user switched away.
            let submitted = sessionId == selectedSessionId ? pendingPrompt : suspendedPrompts[sessionId]?.prompt
            let composer = composerState(for: sessionId)
            // An accepted submit clears the visible editor before its durable
            // snapshot is confirmed. Queue Edit belongs to the next draft.
            if let submitted, composer.revision == submitted.composerRevision,
               composer.draft == submitted.composerDraft {
                composer.replaceDraft(.empty)
                if sessionId == selectedSessionId { draft = "" }
            }
            if sessionId == selectedSessionId {
                draft = Self.appending(text, to: draft)
            } else {
                restoredDrafts[sessionId] = Self.appending(text, to: restoredDrafts[sessionId] ?? "")
            }
            return
        default:
            break
        }
        if receiveSideQuestion(message) { return }
        if handleSuspendedPrompt(message) { return }
        guard let selectedSessionId, message.sessionId == selectedSessionId else { return }
        switch message {
        case .transcriptSnapshot, .transcriptPage:
            isFetchingOlderMessages = false
        default:
            break
        }
        if case .mentionCandidates(_, let query, let candidates) = message {
            if query == mentionQuery {
                mentionCandidates = candidates
                mentionCandidatesQuery = query
            }
            return
        }
        if case .promptRejected(_, let reason) = message {
            rejectPendingPrompt(message: Self.promptRejectedMessage(reason ?? transcript?.config?.agentIssue?.message))
            return
        }
        if applyWorkspaceReply(message) { return }
        if case .toolTerminal(_, let terminalId, let text, _, let exitCode, let signal, let retained) = message {
            toolTerminals?.receive(terminalId: terminalId, text: text, exitCode: exitCode, signal: signal, retained: retained)
            return
        }
        if case .nextPromptSuggestion(_, let text) = message {
            // Counts only for the transcript it was asked for.
            if let text, !text.isEmpty, !suggestionDismissed, suggestsNextPrompts(),
               let transcript, transcript.streamingState == "idle", SuggestionTurn(transcript) == suggestionTurn {
                nextPromptSuggestion = text
            }
            return
        }
        if case .subagentTranscript(_, let subagentId, let found, let state, let messages) = message {
            subagents?.receive(subagentId: subagentId, found: found, state: state, messages: messages)
            // The child's calls are read like the parent's.
            toolTerminals?.refresh()
            return
        }
        let needsResubscribe = transcript?.apply(message) == true
        // A call that started or ended changes which terminals are read, and a
        // child that changed state which transcripts are.
        toolTerminals?.refresh()
        subagents?.refresh()
        refreshNextPromptSuggestion()
        if needsResubscribe, let downstream,
           !federation.route(.subscribe(sessionId: selectedSessionId), from: downstream) {
            transcript?.resetResubscribeRequest()
        }
        let promptConfirmationRows: [RemoteWireMessage]
        switch message {
        case .transcriptSnapshot(_, _, _, let rows, _, _, let epoch, let revision, _)
            where transcript?.epoch == epoch && transcript?.revision == revision:
            promptConfirmationRows = rows
        case .transcriptDelta(_, _, _, let upserts, let epoch, let revision, _)
            where transcript?.epoch == epoch && transcript?.revision == revision:
            promptConfirmationRows = upserts
        default:
            promptConfirmationRows = []
        }
        if case .queueState(_, let items) = message, let pendingPrompt,
           items.contains(where: { pendingPrompt.matches($0) && !pendingPromptPriorQueueIds.contains($0.id) }) {
            confirm(pendingPrompt)
            return
        }
        if let pendingPrompt, let expectedIndex = pendingPromptExpectedIndex,
           promptConfirmationRows.contains(where: { pendingPrompt.matches($0) && $0.index >= expectedIndex }) {
            confirm(pendingPrompt)
            return
        }
        if case .queueState = message, let pendingPrompt,
           let epoch = transcript?.epoch, epoch != pendingPrompt.epoch {
            // Wait for both the transcript and queue replay before deciding
            // that an older epoch can no longer acknowledge its prompt.
            rejectPendingPrompt(message: Self.unconfirmedDeliveryMessage)
        }
    }

    /// Folds a Changes or Files reply into the workspace, clearing its
    /// in-flight marker and sending a retry queued while it was out. False
    /// for every other message.
    private func applyWorkspaceReply(_ message: RemoteServerMessage) -> Bool {
        if applyFileHistoryReply(message) { return true }
        let isChangesReply: Bool = switch message {
        case .changeList, .changeListFailed: true
        default: false
        }
        if isChangesReply { changesRequestInFlight = false }
        let isRootFileTreeReply: Bool = switch message {
        case .fileTree(_, let path, _, _), .fileTreeFailed(_, let path, _, _): path == nil
        default: false
        }
        if isRootFileTreeReply { fileTreeRequestInFlight = false }
        // The document this reply is about, regardless of what's currently
        // open — an A→B→A round trip leaves A's original request in flight
        // under a peer dedup key a fresh one would collide with, so its
        // reply must clear A's entry even while B (or nothing) is showing.
        let replyDocument: NativePeerWorkspace.Document? = switch message {
        case .fileDiffResult(_, let path, let stage, _, _, _), .fileDiffFailed(_, let path, let stage, _, _):
            .diff(path: path, stage: stage.flatMap(ChangeStage.init(rawValue:)))
        case .commitDiffResult(_, let sha, let path, _, _, _), .commitDiffFailed(_, let sha, let path, _, _):
            .commitDiff(path: path, sha: sha)
        case .fileContents(_, let path, _, _, _), .fileUnavailable(_, let path, _, _, _):
            // A skill's reply names the command it was read for.
            documentRequestsInFlight.contains(.skill(command: path)) ? .skill(command: path) : .file(path: path)
        case .fileBytes(_, let path, _, _):
            .file(path: path)
        default: nil
        }
        if let replyDocument { documentRequestsInFlight.remove(replyDocument) }
        let isDocumentReply = replyDocument != nil && replyDocument == workspace.document
        let changesBefore = workspace.changes
        let handled = workspace.apply(message)
        if isChangesReply {
            let polled = changesPollInFlight
            changesPollInFlight = false
            if polled, case .loaded = workspace.changes, workspace.changes != changesBefore {
                reloadFileTreeAndDocument()
            }
        }
        let isCommitFilesReply: Bool = switch message {
        case .commitFiles, .commitFilesFailed: true
        default: false
        }
        if isChangesReply || isCommitFilesReply { replanImageDiff() }
        if case .commitFiles(_, let sha, _, _) = message { showCommitFile(sha: sha) }
        if isChangesReply, changesRequestOutdated {
            changesRequestOutdated = false
            requestChanges()
        }
        if isRootFileTreeReply, fileTreeRequestOutdated {
            fileTreeRequestOutdated = false
            loadFileTree()
        }
        if isDocumentReply, documentRequestOutdated, let document = workspace.document {
            documentRequestOutdated = false
            open(document)
        }
        return handled
    }

    /// Lands a history reply in the open history of its path, selecting the first row unless the
    /// selected one is still listed. False for every other message.
    private func applyFileHistoryReply(_ message: RemoteServerMessage) -> Bool {
        switch message {
        case .fileHistory(let worktreeId, let path, let entries, let truncated):
            guard openedFileHistory?.worktreeId == worktreeId, openedFileHistory?.path == path else { return true }
            openedFileHistory?.listing = .loaded(.init(entries: entries, truncated: truncated))
            let selectedSha = openedFileHistory?.selectedSha
            if let entry = entries.first(where: { $0.commit.sha == selectedSha }) ?? entries.first {
                selectFileHistoryEntry(entry)
            }
        case .fileHistoryFailed(let worktreeId, let path, let reason, let message):
            guard openedFileHistory?.worktreeId == worktreeId, openedFileHistory?.path == path else { return true }
            openedFileHistory?.listing = .failed(NativePeerWorkspace.describe(reason, message: message))
        default:
            return false
        }
        return true
    }

    /// Reads the open image diff again when the lists just landed move its sides: a reload plans it from the
    /// rows it had, before their refresh arrives.
    private func replanImageDiff() {
        guard let read = imageDiffRead, read.document == workspace.document, openedReview == nil,
              openedCommitEditor == nil, openedMergeConflict == nil, openedWebPreview == nil,
              workspace.imageDiffPlan(for: read.document, comparisonMode: comparisonMode(), base: comparisonBase) != read.plan
        else { return }
        open(read.document)
    }

    /// Clears what was sent from the composer, leaving anything the user
    /// changed since.
    private func confirm(_ sent: PendingPrompt) {
        let completion = promptCompletion
        let unchanged = selectedSessionId.map {
            let composer = composerState(for: $0)
            return composer.revision == sent.composerRevision && composer.draft == sent.composerDraft
        } ?? true
        if unchanged, let selectedSessionId { composerState(for: selectedSessionId).replaceDraft(.empty) }
        if unchanged, draft.trimmingCharacters(in: .whitespacesAndNewlines) == sent.text { draft = "" }
        if attachments == sent.attachments { attachments = [] }
        mentions = RemoteComposerText.liveMentions(mentions, in: draft)
        pendingPrompt = nil
        promptCompletion = nil
        pendingPromptExpectedIndex = nil
        completion?(true)
    }
}

/// An image staged in the peer composer.
struct NativePeerAttachment: Identifiable, Equatable {
    let id = UUID()
    let name: String?
    let mimeType: String
    let data: Data

    var wire: RemoteAttachment {
        RemoteAttachment(name: name, mimeType: mimeType, dataBase64: data.base64EncodedString())
    }
}

/// A paired host run's forwarded endpoint, shown in a web preview.
struct NativePeerWebPreview {
    let serverId: String
    let runID: String
    let url: URL
    let browser: WebPreviewBrowser
}

/// The Commits section's "Load older": the commits it paged in below the branch's own.
struct NativePeerOlderCommits {
    var commits: [RemoteCommit]
    /// The first `aheadCount` of `commits` are still the branch's own, past a list cut short.
    var aheadCount: Int
    var canLoadMore: Bool
    var isLoading: Bool
    var load: () -> Void
}

/// Older commits a peer paged in after `anchor`, for the worktree, base and workspace they were read for.
private struct OlderCommitPages {
    var commits: [RemoteCommit]
    var aheadCount: Int
    var exhausted: Bool
    var anchor: String
    var epoch: Int
    var base: String?
}

/// A position a host file's editor scrolls to; see `NativePeerSessions.hostFileReveal`.
struct NativePeerFileReveal: Equatable {
    let path: String
    let line: Int
    let character: Int
    let revision: Int
}
