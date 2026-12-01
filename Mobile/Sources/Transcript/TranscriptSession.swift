import AlasHighlight
import AlasRemoteKit
import Observation
import UIKit

/// What a tool-call card draws, resolved once per message change rather than per render.
struct ToolCallDisplay: Equatable {
    let presentation: ACPToolCallPresentation
    let target: String?
    /// Set only once the call finished.
    let duration: String?
    let sections: [ACPToolCallDiffSection]
    /// Each hunks section's line spans, by section id.
    let sectionSpans: [Int: [[HighlightSpan]]]
    let showsContent: Bool

    init(_ call: ACPToolCall, worktreeRoot: String?) {
        presentation = ACPToolCallPresentation.resolve(call)
        target = ACPToolCallPresentation.target(for: call, label: presentation.label)
        duration = call.executionDuration.map { ACPToolCallDurationFormatter.string(for: $0) }
        sections = ACPToolCallPresentation.diffSections(call.diffs, status: call.status, worktreeRoot: worktreeRoot)
        sectionSpans = sections.reduce(into: [:]) { spans, section in
            if case .hunks(let diff) = section.body { spans[section.id] = DiffHunksView.spans(for: diff, path: section.path) }
        }
        showsContent = ACPToolCallPresentation.showsContent(call.content, alongside: call.diffs)
    }
}

/// One transcript row as the scroller shows it: a message, keyed by its `stableId`, or the header
/// of a folded activity group, keyed by the group's id. The scroller reconfigures a row when it changes.
struct TranscriptItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case message
        case groupHeader(ACPTranscriptToolCallGroup, ACPToolCallGroupSummary, expanded: Bool, hiddenCount: Int)
        /// The files a finished turn changed, under its answer, with the caption the host wrote for them.
        case turnChanges(ACPTurnChanges, caption: String?)
    }

    let id: String
    let kind: Kind
    /// A header carries its first member's.
    let row: RemoteTranscriptRow
    let message: RemoteWireMessage
    /// Decoded once per message change, so a fold does not decode every tool call again.
    let foldItem: ACPTranscriptFoldItem
    /// Set only for tool-call rows.
    let toolCall: ToolCallDisplay?
    /// Set only for file-edit rows.
    let fileEditDiff: ParsedDiff?
    let fileEditSpans: [[HighlightSpan]]
    /// Shown inside an expanded group.
    var isGroupMember = false

    static let pendingPrefix = "pending:"
    /// A prompt this device sent that the host has not shown yet.
    var isPending: Bool { id.hasPrefix(Self.pendingPrefix) }

    /// `id` defaults to the message's; a child transcript's rows prefix theirs, as its ids repeat the parent's.
    init(message: RemoteWireMessage, worktreeRoot: String? = nil, id: String? = nil) {
        self.id = id ?? message.stableId
        kind = .message
        let row = RemoteTranscriptRow(message: message)
        self.row = row
        self.message = message
        foldItem = RemoteTranscriptFold.item(for: message, row: row)
        toolCall = if case .toolCall(let call) = row { ToolCallDisplay(call, worktreeRoot: worktreeRoot) } else { nil }
        // ponytail: LineDiff and the diff tokenizing run on the main actor in publish() for each
        // changed diff row; compute them off-main if large edits stutter the transcript.
        if case .fileEdit(let edit) = row {
            let diff = LineDiff.parsedDiff(old: edit.oldText, new: edit.newText)
            fileEditDiff = diff
            fileEditSpans = DiffHunksView.spans(for: diff, path: edit.path)
        } else {
            fileEditDiff = nil
            fileEditSpans = []
        }
    }

    init(header kind: Kind, id: String, first: TranscriptItem) {
        self.id = id
        self.kind = kind
        row = first.row
        message = first.message
        foldItem = first.foldItem
        toolCall = first.toolCall
        fileEditDiff = first.fileEditDiff
        fileEditSpans = first.fileEditSpans
    }
}

struct StagedImage: Identifiable {
    let id: UUID
    let data: Data
    let mimeType: String
    let thumbnail: UIImage
}

/// What the user is composing. Lives on the session so it outlives the screen and reconnects.
struct ComposerDraft {
    /// The text and its chips: commands, mentions, references, collapsed pastes.
    var content = RemoteComposerDraft()
    var images: [StagedImage] = []

    /// What `sendPrompt` sends as the text.
    var text: String { content.text }
    var hasContent: Bool { content.hasContent || !images.isEmpty }
}

/// What this phone holds for one visual aid's card. Kept on the session by visual id, so a draft and a
/// measured height survive cell reuse and resubscribes.
struct VisualAidCardState {
    var selected: [String] = []
    var note = ""
    /// The `requestId` of the send awaiting the host; nil when idle.
    var pendingRequestId: String?
    /// This phone sent an answer the host has not reported as failed; the host can still roll it back.
    var submitted = false
    var error: String?
    /// The frame height the page last reported, already clamped.
    var height: Double?
    /// The page tried to leave its document; it never loads again.
    var blocked = false
}

/// A tool call's terminal output as the host last sent it (`readToolTerminal`).
struct ToolTerminalTail: Equatable {
    let text: String
    let exitCode: Int?
    let signal: String?
    /// False when the host no longer has the terminal.
    let retained: Bool

    /// The host still has the terminal and it has not exited.
    var isAwaitingExit: Bool { retained && exitCode == nil && signal == nil }
}

/// A subagent's own transcript as the host last sent it (`readSubagent`).
struct SubagentTranscript {
    /// False when the session has no such child.
    let found: Bool
    let state: String?
    let items: [TranscriptItem]
}

enum RequestKind {
    case permission, question, plan, elicitation
}

enum QueueAction {
    case forceSend(String), remove(String), retry(String), edit(String), clear
    case move(String, to: String)
    case promote(String)
}

/// A live subscription to one session's transcript on one host. Frames for the session go
/// through the shared sync state machine; the scroller reads `items`.
@MainActor @Observable
final class TranscriptSession {
    private(set) var items: [TranscriptItem] = []

    /// The rows from transcript index `start` on; all of them when nil.
    func items(from start: Int?) -> [TranscriptItem] {
        guard let start else { return items }
        return items.filter { $0.message.index >= start }
    }
    var expanded: Set<String> = [] { didSet { pollTerminals() } }
    /// Terminal tails by terminal id, for expanded tool calls.
    private(set) var toolTerminals: [String: ToolTerminalTail] = [:]
    /// Terminals read once after their call went final; their tail no longer changes.
    @ObservationIgnored private var settledTerminals: Set<String> = []
    @ObservationIgnored private var terminalPoll: Task<Void, Never>?
    /// Running terminals the current poll already read at least once.
    @ObservationIgnored private var polledTerminals: Set<String> = []
    /// Subagent transcripts by subagent id, for open subagent screens.
    private(set) var subagentTranscripts: [String: SubagentTranscript] = [:]
    var canLoadOlder = false
    /// True once the first snapshot arrived, so an empty transcript can say so.
    private(set) var hasSnapshot = false
    /// Counts snapshot frames, so a caller can wait for one the host sent after it asked.
    @ObservationIgnored private(set) var snapshotsReceived = 0
    private(set) var isClosed = false
    private(set) var streamingState = "idle"
    private(set) var config: RemoteSessionConfig?
    /// Every queued item; views apply `RemoteQueueRules`.
    private(set) var queue: [RemoteQueuedPrompt] = []
    private(set) var canDrive = false
    private(set) var permission: RemotePermissionPayload?
    private(set) var question: RemoteQuestionPayload?
    private(set) var plan: RemotePlanPayload?
    private(set) var elicitation: RemoteElicitationPayload?
    /// Bumped per kind when the shown request is replaced by a different one, so a card keys its
    /// state on the request rather than its wire id, which can repeat.
    private(set) var requestRevisions: [RequestKind: Int] = [:]
    /// Kinds whose shown request was answered here; their cards hide until a different one arrives.
    private(set) var answered: Set<RequestKind> = []
    @ObservationIgnored private var replacedAt: [RequestKind: ContinuousClock.Instant] = [:]
    private(set) var isStopping = false
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    /// Answers given while another device drove. A take-over makes the host forget its request
    /// ids and surface the pending requests again, so an answer sent right behind it is dropped;
    /// each waits here until its request is back, then goes out under the id it now has.
    @ObservationIgnored private var deferredAnswers: [RequestKind: () -> PhoneClientMessage?] = [:]
    private(set) var hasCancellableBackgroundWork = false
    var rejection: String?
    /// Candidates for `mentionCandidatesQuery`, or for an earlier query while a new one is in flight.
    private(set) var mentionCandidates: [RemoteMention] = []
    /// The query `mentionCandidates` answers; nil while a new query is in flight.
    private(set) var mentionCandidatesQuery: String?
    var draft = ComposerDraft()
    /// The host's suggestion for the next prompt, for the transcript as it stands.
    private(set) var nextPromptSuggestion: String?
    /// The transcript the last suggestion request was for.
    @ObservationIgnored private var suggestionGeneration: UInt64?
    /// Bumped to raise the keyboard on the composer, with the caret at the end of the draft.
    private(set) var composerFocusRequest = 0
    var visualAids: [UUID: VisualAidCardState] = [:]
    /// What the session's `#N`/`!N` references name, as the host looked them up.
    let references = ReferenceCache()

    let hostID: UUID
    let sessionId: String

    @ObservationIgnored private let hub: HostHub
    @ObservationIgnored private var state: RemoteTranscriptState<OpaqueHostMessage, OpaqueHostMessage>
    /// Every visible message as a row, before folding: what a recap reads, whatever is expanded.
    var transcriptRows: [RemoteTranscriptRow] { state.messages.map(RemoteTranscriptRow.init(message:)) }
    /// Which activity groups are open. Expansion shapes `items`, so a change republishes.
    @ObservationIgnored let seeds = ACPToolCallGroupExpansionSeeds()
    @ObservationIgnored private var shownFold: FoldKey?
    /// The message items of the last fold by `stableId`, reused while their message is unchanged.
    @ObservationIgnored private var messageItems: [String: TranscriptItem] = [:]
    /// The session's worktree path, so tool-call diffs show paths relative to it.
    @ObservationIgnored private(set) var worktreeRoot: String?

    private struct FoldKey: Equatable {
        let messages: UInt64
        let expansion: UInt64
        let isTurnActive: Bool
        let captions: [Int: String]
        let pending: [UUID]
    }
    @ObservationIgnored private var fetchingOlder = false
    @ObservationIgnored private var listener: ListenerToken?
    @ObservationIgnored private var subscription: ListenerToken?
    @ObservationIgnored private var hostWasOnline = false
    /// Bumped on open and close, so a watch left over from an earlier open stops.
    @ObservationIgnored private var watchGeneration = 0
    @ObservationIgnored private var stopGeneration = 0
    /// Sent drafts the host has neither shown nor refused, oldest first. The host settles prompts
    /// in the order they arrive, so a rejection belongs to the oldest; once a prompt shows up in the
    /// queue or transcript, a later rejection (its turn failed) has no draft to restore.
    @ObservationIgnored private var unsettled: [Unsettled] = []

    /// Only rows and queue items the host adds after the send can show it: a take-over replays
    /// the whole transcript first, and older prompts may share the text.
    private struct Unsettled {
        let id = UUID()
        let draft: ComposerDraft
        let rowFloor: Int
        let priorQueue: Set<String>
        /// Drawn as a pending row at the tail until the host's row replaces it.
        let showsInTranscript: Bool
        /// Sent before a reopen or reconnect. The fresh snapshot shows it if the host got it,
        /// so it stops drawing as pending; it still settles, and a refusal still restores it.
        var stale = false

        var showsPendingRow: Bool { showsInTranscript && !stale }
    }

    /// Sent prompts the host has not shown yet, as dimmed user rows, so a send shows at once.
    private var pendingItems: [TranscriptItem] {
        unsettled.filter(\.showsPendingRow).enumerated().map { offset, sent in
            TranscriptItem(message: RemoteWireMessage(
                stableId: TranscriptItem.pendingPrefix + sent.id.uuidString, kind: "user", text: sent.draft.text,
                json: nil, index: state.totalCount + offset,
                images: sent.draft.images.indices.map { .init(uri: Self.pendingImagePath(sent.id, $0), name: nil) },
                pastedSpans: sent.draft.content.pastedSpans))
        }
    }

    /// Where a pending row's staged image sits in `images`, so the row draws it without asking the host.
    private static func pendingImagePath(_ id: UUID, _ index: Int) -> String {
        TranscriptItem.pendingPrefix + "\(id.uuidString):\(index)"
    }

    /// Sent prompts headed for the busy session's queue that the host has not listed yet, for the tray.
    private(set) var pendingQueue: [RemoteQueuedPrompt] = []
    @ObservationIgnored private var lastMentionQuery: String?
    @ObservationIgnored private var lastSummary: RemoteSessionSummary?

    private enum LoadedImage {
        case image(UIImage)
        case unavailable
    }

    /// An attachment's 96 pt thumbnail, or a markdown or tool-call image sized for the row.
    private enum ImageSize {
        case thumbnail, display
    }

    enum ImageLoad {
        case loading, loaded(UIImage), failed
    }

    /// Attachment thumbnails by path: small, so they stay for the session.
    private var images: [String: LoadedImage] = [:]
    @ObservationIgnored private var requestedImages: Set<String> = []

    private enum DisplayLoad {
        case loading, loaded, failed
    }

    /// Markdown and tool-call images, keyed `host:<path>` or `inline:<where>:<length>`. A loaded
    /// one's bitmap lives in `displayImages`, which may evict it; the next view to ask loads it again.
    @ObservationIgnored private var displayLoads: [String: DisplayLoad] = [:]
    @ObservationIgnored private let displayImages: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 100 * 1024 * 1024
        return cache
    }()

    /// Bumps when a display image lands, so the views reading one re-render.
    private var displayGeneration = 0

    init(hub: HostHub, hostID: UUID, sessionId: String) {
        self.hub = hub
        self.hostID = hostID
        self.sessionId = sessionId
        state = RemoteTranscriptState(sessionId: sessionId)
        seeds.onChange = { [weak self] in self?.publish() }
    }

    /// The session as the hub last listed it. Kept after it leaves the list, so an ended
    /// session keeps its title.
    var summary: RemoteSessionSummary? {
        if let current = hub.sessions(of: hostID).first(where: { $0.id == sessionId }) {
            lastSummary = current
            return current
        }
        return lastSummary
    }

    var hostName: String {
        hub.hosts.first { $0.id == hostID }?.name ?? "your machine"
    }

    var hostState: PhoneConnection.State {
        hub.state(of: hostID)
    }

    /// Closed by the host, gone from its session list, or listed as no longer open.
    var hasEnded: Bool {
        isClosed || hub.sessions(of: hostID).first { $0.id == sessionId }?.isActive != true
    }

    /// Quotes a transcript message, or part of one, under the draft and focuses the composer, as the Mac's Quote does.
    func quote(_ message: String) {
        guard ACPMessageQuote.canQuote(message) else { return }
        // The quote goes in as text after the draft's chips; its own `/` and `#` stay as quoted.
        let current = draft.content.text
        let quoted = ACPMessageQuote.appending(message, to: current)
        draft.content = RemoteComposerDraft(
            segments: draft.content.segments + [.text((quoted as NSString).substring(from: (current as NSString).length))]).merged
        composerFocusRequest += 1
    }

    func open() {
        guard subscription == nil else { return }
        if listener == nil {
            listener = hub.addListener(hostID) { [weak self] message in
                self?.receive(message)
            }
        }
        forgetTransientState()
        state.expectNewTranscript()
        subscription = hub.subscribe(sessionId, on: hostID)
        hostWasOnline = hub.state(of: hostID) == .online
        watchGeneration += 1
        watchHost(generation: watchGeneration)
    }

    func close() {
        guard subscription != nil else { return }
        subscription = nil
        // An answer that never came (the link dropped) must not hold the buttons.
        tabAction = nil
        // The host refuses a prompt over the connection, subscribed or not: keep listening
        // until every sent draft has an outcome, so a refusal still lands in the draft.
        if unsettled.isEmpty { listener = nil }
        watchGeneration += 1
        stopTerminalPoll()
        subagentTranscripts = [:]
        // By message: a collapsed group's answers are cached but not in `items`.
        MarkdownBlockCache.shared.remove(ids: Array(messageItems.keys))
        // Unanswered reads die with the subscription; a reopened row asks again.
        requestedImages = requestedImages.filter { images[$0] != nil }
        displayLoads = displayLoads.filter { !($0.key.hasPrefix(Self.hostKeyPrefix) && $0.value == .loading) }
    }

    /// Bumped by each prompt this phone sends, so the scroller returns to the tail for it.
    private(set) var sendCount = 0

    func send(intent: String) {
        let text = draft.text
        let attachments = draft.images.map {
            RemoteAttachment(name: nil, mimeType: $0.mimeType, dataBase64: $0.data.base64EncodedString())
        }
        // A mention goes out while its chip is in the draft.
        let mentions = Array(draft.content.mentions.prefix(RemoteAttachmentLimits.maxMentionCount))
        rejection = nil
        let sent = drive(.sendPrompt(sessionId: sessionId, text: text, attachments: attachments, intent: intent,
                                     mentions: mentions, pastedSpans: draft.content.pastedSpans),
                         offline: "Your message wasn't sent.")
        guard sent else { return }
        // An idle session runs the prompt at once, so its row is coming; a busy one queues it.
        let entry = Unsettled(draft: draft, rowFloor: state.totalCount, priorQueue: Set(state.queue.map(\.id)),
                              showsInTranscript: state.streamingState == "idle")
        for (index, staged) in draft.images.enumerated() {
            images[Self.pendingImagePath(entry.id, index)] = .image(staged.thumbnail)
        }
        unsettled.append(entry)
        draft = ComposerDraft()
        publish()
        sendCount += 1
    }

    func stop() { hub.send(.stop(sessionId: sessionId), to: hostID) }

    /// A `/btw` question asked from this phone and what became of it. The host keeps one per
    /// session, shared with the Mac: asking again replaces it there too.
    struct SideQuestion: Equatable {
        let question: String
        /// The host's id for this question, echoed by its replies, so a reply to an earlier question never
        /// lands on this one and Close never removes a newer one.
        let requestId = UUID().uuidString
        /// The hidden session that answers, once the host started it.
        var sideSessionId: String?
        /// The side session's rows below this are the parent's, copied in, and whatever its agent said as it
        /// attached; nil from older hosts.
        var answerStart: Int?
        var error: String?
        /// Kept as a regular session; the sheet opens it.
        var kept = false
        var isKeeping = false
    }

    private(set) var sideQuestion: SideQuestion?

    /// The host serves `/btw` for this session.
    var supportsSideQuestions: Bool { hub.supports(PeerSideQuestionCapability.v1, on: hostID) }

    /// The host lists the project's symbols among `@` candidates.
    var listsSymbolMentions: Bool { hub.supports(HostProtocolCapability.mentionsSymbolsV1, on: hostID) }

    /// Asks `question` beside the running turn; false when it wasn't sent.
    @discardableResult
    func askSideQuestion(_ question: String) -> Bool {
        rejection = nil
        let entry = SideQuestion(question: question)
        guard drive(.askSideQuestion(sessionId: sessionId, question: question, requestId: entry.requestId),
                    offline: "Your question wasn't sent.") else { return false }
        sideQuestion = entry
        return true
    }

    /// Closes the sheet and, unless it was kept, deletes the side session on the host.
    func dismissSideQuestion() {
        if let entry = sideQuestion, !entry.kept, hub.state(of: hostID) == .online {
            hub.send(.dismissSideQuestion(sessionId: sessionId, requestId: entry.requestId), to: hostID)
        }
        sideQuestion = nil
    }

    func keepSideQuestion() {
        guard let entry = sideQuestion, let side = entry.sideSessionId, !entry.isKeeping,
              drive(.keepSideQuestion(sessionId: sessionId, requestId: entry.requestId, sideSessionId: side)) else { return }
        sideQuestion?.isKeeping = true
    }

    func takeOver() { hub.send(.takeOver(sessionId: sessionId), to: hostID) }

    /// The host closes and reopens its session tabs for this phone, as for a Mac peer.
    var supportsSessionTabs: Bool { hub.supports(PeerSessionTabsCapability.v1, on: hostID) }
    /// A close or reopen waiting for the host's answer.
    private(set) var tabAction: TabAction?
    /// The host's refusal of the last close or reopen.
    var tabActionError: String?

    enum TabAction { case close, reopen }

    func closeTab() { requestTab(.close) }
    func reopenTab() { requestTab(.reopen) }

    private func requestTab(_ action: TabAction) {
        guard tabAction == nil, supportsSessionTabs, hub.state(of: hostID) == .online else { return }
        tabAction = action
        tabActionError = nil
        hub.send(action == .close ? .closeSessionTab(sessionId: sessionId) : .openSessionTab(sessionId: sessionId), to: hostID)
    }

    /// The issue an Install was sent for; the button waits until the host replaces it.
    private(set) var adapterInstallRequested: RemoteAgentIssue?

    /// A missing adapter Alas manages, on a host that serves `installAdapter`.
    var offersAdapterInstall: Bool {
        // ponytail: mirrors ACPManagedAdapterDescriptor's agents, which the phone can't import; a new managed
        // agent shows no Install here until it's added.
        config?.agentIssue?.kind == "needsSetup" && ["claude", "codex", "pi"].contains(summary?.agentId ?? "")
            && hub.supports(PeerAdapterInstallCapability.v1, on: hostID)
    }

    func installAdapter() {
        guard offersAdapterInstall, hub.state(of: hostID) == .online else { return }
        hub.send(.installAdapter(sessionId: sessionId), to: hostID)
        adapterInstallRequested = config?.agentIssue
    }

    func queue(_ action: QueueAction) {
        let id = sessionId
        switch action {
        case .forceSend(let item): drive(.queueForceSend(sessionId: id, itemId: item))
        case .remove(let item): drive(.queueRemove(sessionId: id, itemId: item))
        case .retry(let item): drive(.queueRetry(sessionId: id, itemId: item))
        case .edit(let item): drive(.queueEdit(sessionId: id, itemId: item))
        case .clear: drive(.queueClear(sessionId: id))
        case .move(let item, let target): drive(.queueMove(sessionId: id, itemId: item, targetItemId: target))
        case .promote(let item): drive(.queuePromote(sessionId: id, itemId: item))
        }
    }

    func answerPermission(optionId: String) {
        guard let permission, accepts(.permission) else { return }
        let id = sessionId
        answer(.permission, permission, current: { [weak self] in self?.state.pendingPermission }) {
            .permissionDecision(sessionId: id, requestId: $0.requestId, optionId: optionId, persistScope: nil)
        }
    }

    func answerQuestion(_ answers: [RemoteQuestionAnswer]) {
        guard let question, accepts(.question) else { return }
        let id = sessionId
        answer(.question, question, current: { [weak self] in self?.state.pendingQuestion }) {
            .questionAnswer(sessionId: id, requestId: $0.requestId, answers: answers)
        }
    }

    func answerPlan(action: String, reason: String?) {
        guard let plan, accepts(.plan) else { return }
        let id = sessionId
        answer(.plan, plan, current: { [weak self] in self?.state.pendingPlan }) {
            .planResponse(sessionId: id, requestId: $0.requestId, action: action, reason: reason)
        }
    }

    func answerElicitation(action: String, content: [String: ACPElicitationValue]?) {
        guard let elicitation, accepts(.elicitation) else { return }
        let id = sessionId
        answer(.elicitation, elicitation, current: { [weak self] in self?.state.pendingElicitation }) {
            .elicitationResponse(sessionId: id, requestId: $0.requestId, action: action, content: content)
        }
    }

    /// Answers a visual aid's question. Unlike the other requests no deferral is needed: the answer is keyed
    /// by visual id, which survives the take-over's re-follow, and the host reads the two frames in order.
    func answerVisualAid(_ id: UUID, action: String, selectedOptionIds: [String], note: String?) {
        guard visualAids[id]?.pendingRequestId == nil,
              let aid = items.lazy.compactMap({ if case .visualAid(let aid) = $0.row, aid.id == id { aid } else { nil } }).first,
              let question = aid.question, aid.answer == nil,
              let answer = RemoteVisualAidAnswer.answer(to: question, action: action, selectedOptionIds: selectedOptionIds, note: note)
        else { return }
        let (ids, sentNote): ([String], String?) = if case .answered(let ids, let note, _) = answer { (ids, note) } else { ([], nil) }
        let requestId = UUID().uuidString
        guard drive(.visualAidResponse(sessionId: sessionId, visualId: id.uuidString, action: action,
                                       selectedOptionIds: ids, note: sentNote, requestId: requestId))
        else { return }
        visualAids[id, default: .init()].pendingRequestId = requestId
        visualAids[id]?.submitted = true
        visualAids[id]?.error = nil
    }

    /// A single choice replaces the selection; a multiple one toggles.
    func toggleVisualAidChoice(_ id: UUID, option: String, allowMultiple: Bool) {
        var selected = visualAids[id]?.selected ?? []
        if !allowMultiple {
            selected = [option]
        } else if let index = selected.firstIndex(of: option) {
            selected.remove(at: index)
        } else {
            selected.append(option)
        }
        visualAids[id, default: .init()].selected = selected
    }

    /// Sends the answer now when this phone drives; otherwise takes over and defers it until
    /// the same request (same content, any id) is pending again under the new lease.
    private func answer<P: Encodable>(_ kind: RequestKind, _ shown: P, current: @escaping () -> P?,
                                      message: @escaping (P) -> PhoneClientMessage) {
        if state.canDrive {
            if drive(message(shown)) { answered.insert(kind) }
            return
        }
        guard hub.state(of: hostID) == .online else {
            rejection = "\(hostName) is offline. Nothing was sent."
            return
        }
        let identity = RemoteRequestIdentity.of(shown)
        deferredAnswers[kind] = {
            guard let now = current(), RemoteRequestIdentity.of(now) == identity else { return nil }
            return message(now)
        }
        answered.insert(kind)
        takeOver()
    }

    /// True between `open()` and `close()`.
    var isOpen: Bool { subscription != nil }

    /// True while an answer waits for the take-over to land; closing the session would drop it.
    func hasDeferredAnswer(_ kind: RequestKind) -> Bool { deferredAnswers[kind] != nil }

    private func sendDeferredAnswers() {
        guard state.canDrive, !deferredAnswers.isEmpty else { return }
        for (kind, build) in deferredAnswers {
            guard let message = build() else { continue }
            deferredAnswers[kind] = nil
            // A changed id made the card look new; it is answered.
            answered.insert(kind)
            hub.send(message, to: hostID)
        }
    }

    /// False once answered, and briefly after the request changed under the user's finger.
    private func accepts(_ kind: RequestKind) -> Bool {
        guard !answered.contains(kind) else { return false }
        guard let replaced = replacedAt[kind] else { return true }
        return replaced.duration(to: .now) >= .milliseconds(500)
    }

    func setModel(_ modelId: String) { drive(.setModel(sessionId: sessionId, modelId: modelId)) }

    func setMode(_ modeId: String) { drive(.setMode(sessionId: sessionId, modeId: modeId)) }

    func setAutoRun(_ enabled: Bool) {
        guard drive(.setAutoRun(sessionId: sessionId, enabled: enabled)) else { return }
        state.applyOptimisticAutoRun(enabled)
        publish()
    }

    func setConfigOption(_ configId: String, value: ACPConfigValue) {
        guard drive(.setConfigOption(sessionId: sessionId, configId: configId, value: value)) else { return }
        if case .boolean(let on) = value {
            state.applyOptimistic(configId: configId, value: on)
            publish()
        }
    }

    /// Not a lease verb: the host lets any follower rename.
    func rename(_ title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        hub.send(.renameSession(sessionId: sessionId, title: title), to: hostID)
    }

    /// The caller debounces.
    func searchMentions(_ query: String) {
        lastMentionQuery = query
        // The previous rows stay up, dimmed, until the answer arrives.
        mentionCandidatesQuery = nil
        hub.send(.searchMentions(sessionId: sessionId, query: query), to: hostID)
    }

    /// Asks the host what `references` name, once each; the cache marks them
    /// unsupported when the host can't look them up.
    func resolve(_ references: [CodeHostReference]) {
        guard hub.state(of: hostID) == .online else { return }
        self.references.ensure(references, supported: config?.codeHost != nil) { spellings in
            hub.send(.resolveReferences(sessionId: sessionId, spellings: spellings), to: hostID)
        }
    }

    /// Verbs that need the writer lease ask for it first when this phone does not hold it.
    /// False, with `rejection` set, when the host is offline and nothing was sent.
    @discardableResult
    private func drive(_ message: PhoneClientMessage, offline: String = "Nothing was sent.") -> Bool {
        guard hub.state(of: hostID) == .online else {
            rejection = "\(hostName) is offline. \(offline)"
            return false
        }
        if !state.canDrive { takeOver() }
        hub.send(message, to: hostID)
        return true
    }

    func toggle(_ group: ACPTranscriptToolCallGroup) {
        seeds.setExpanded(!seeds.isExpanded(group), members: group.members.map(\.stableId))
    }

    /// Lifts a live group's cap on shown members.
    func showAll(_ group: ACPTranscriptToolCallGroup) {
        seeds.setExpanded(true, members: group.members.map(\.stableId))
    }

    func loadOlder() {
        guard !fetchingOlder, let before = state.olderPageBeforeIndex,
              hub.state(of: hostID) == .online else { return }
        fetchingOlder = true
        hub.send(.fetchOlder(sessionId: sessionId, beforeIndex: before, limit: 90), to: hostID)
        refreshCanLoadOlder()
    }

    /// An attachment's thumbnail once its bytes arrive. The first call for a path asks the host for them.
    func image(for path: String) -> UIImage? {
        switch images[path] {
        case .image(let image): return image
        case .unavailable: return nil
        case nil:
            if requestedImages.insert(path).inserted {
                hub.send(.readTranscriptImage(sessionId: sessionId, path: path), to: hostID)
            }
            return nil
        }
    }

    /// A markdown or tool-call image, sized for the row. `source` is a markdown source or an
    /// asset's uri, `data` an asset's base64 data, tried first as on the Mac. Inline data is
    /// decoded only off the main actor and keyed by `id`, where it sits (row and position),
    /// never by its content: a body must not hash megabytes, and sampling them can collide.
    func transcriptImage(id: String, source: String, data: String? = nil) -> ImageLoad {
        if let data, !data.isEmpty {
            let load = inlineImage(data, key: "inline:\(id):data") { .resolve(asset: .image(data: $0)) }
            if case .failed = load {} else { return load }
        }
        if source.drop(while: \.isWhitespace).prefix(5).lowercased() == "data:" {
            return inlineImage(source, key: "inline:\(id):uri") { .resolve(source: $0) }
        }
        guard case .host(let path) = RemoteTranscriptImageSource.resolve(source: source) else { return .failed }
        return displayImage(key: Self.hostKeyPrefix + path) { [self] in
            hub.send(.readTranscriptImage(sessionId: sessionId, path: path), to: hostID)
        }
    }

    private static let hostKeyPrefix = "host:"

    /// Drops a worktree image read from the host, so the next display reads it again.
    func forgetHostImage(_ path: String) {
        let key = Self.hostKeyPrefix + path
        displayImages.removeObject(forKey: key as NSString)
        displayLoads[key] = nil
        displayGeneration += 1
    }

    private func inlineImage(
        _ string: String, key place: String, resolve: @escaping @Sendable (String) -> RemoteTranscriptImageSource
    ) -> ImageLoad {
        // The length gives a row still streaming its image a fresh entry as it grows.
        let key = "\(place):\(string.utf8.count)"
        return displayImage(key: key) {
            Task { [weak self] in
                let image = await Self.decodeInline(string, resolve)
                self?.landDisplay(key, image)
            }
        }
    }

    /// Asks for the image only when it was never asked for or was evicted, and only from a view
    /// that wants it, so an eviction cannot loop on its own.
    private func displayImage(key: String, start: () -> Void) -> ImageLoad {
        _ = displayGeneration
        if let image = displayImages.object(forKey: key as NSString) { return .loaded(image) }
        switch displayLoads[key] {
        case .loading: return .loading
        case .failed: return .failed
        case .loaded, nil:
            displayLoads[key] = .loading
            start()
            return .loading
        }
    }

    private func landDisplay(_ key: String, _ image: UIImage?) {
        if let image, let cgImage = image.cgImage {
            displayImages.setObject(image, forKey: key as NSString, cost: cgImage.width * cgImage.height * 4)
            displayLoads[key] = .loaded
        } else {
            displayLoads[key] = .failed
        }
        displayGeneration += 1
    }

    /// Resubscribes each time the host comes back online. Observation tracking re-reads the
    /// hub's state after every change, so no connection event needs forwarding to listeners.
    /// (Not `Observations`: Swift 6.3.3, in CI's Xcode 26.6, crashes compiling that closure.)
    private func watchHost(generation: Int) {
        guard generation == watchGeneration else { return }
        let online = withObservationTracking {
            hub.state(of: hostID) == .online
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchHost(generation: generation) }
        }
        defer { hostWasOnline = online }
        if online, !hostWasOnline { resubscribe() }
    }

    /// The host re-sends on subscribe only the requests it still has outstanding, and resolves
    /// only those its connection remembers, so anything held from before could be stale for good.
    /// The hold in `publish()` keeps a card through the host's re-send, so nothing flashes.
    private func forgetTransientState() {
        // A prompt lost with the old link would otherwise stay pending under every later turn.
        for index in unsettled.indices { unsettled[index].stale = true }
        state.clearPendingRequests()
        // A request sent on the old link has no answer coming.
        suggestionGeneration = nil
        // A request answered but refused comes back identical; show it again. The hold restarts so
        // the re-send gets the full grace period.
        answered = []
        replacedAt = [:]
        deferredAnswers = [:]
        holdTask?.cancel()
        holdTask = nil
        isStopping = false
        // A close or reopen sent on the old link has no answer coming; let the user ask again.
        tabAction = nil
        // Nor does a side question's start or Keep: say so, and let Keep be tried again.
        if let entry = sideQuestion, entry.sideSessionId == nil, entry.error == nil {
            sideQuestion?.error = "\(hostName) disconnected before answering. Close and ask again."
        }
        sideQuestion?.isKeeping = false
        mentionCandidates = []
        mentionCandidatesQuery = nil
        references.forgetPending()
        // A final read whose reply never came, or came before the exit, is asked again.
        settledTerminals = settledTerminals.filter { id in
            toolTerminals[id].map { !$0.isAwaitingExit } ?? false
        }
        // A send's reply died with the old subscription; the snapshot shows its outcome.
        for id in visualAids.keys where visualAids[id]?.pendingRequestId != nil {
            visualAids[id]?.pendingRequestId = nil
        }
        publish()
    }

    /// How a card's send state moves when a row for it arrives (`visual-aid.js` nextCardState and
    /// restoreSubmitted). An unanswered row after this phone's send means the host rolled the answer back,
    /// except in a snapshot: a take-over's re-follow replays the row before the host reads the answer behind it.
    private func applyVisualAidRows(_ rows: [RemoteWireMessage], snapshot: Bool) {
        for row in rows where row.kind == "visualAid" {
            guard case .visualAid(let aid) = RemoteTranscriptRow(message: row), var card = visualAids[aid.id] else { continue }
            if aid.answer != nil {
                card.pendingRequestId = nil
                card.error = nil
            } else if snapshot {
                guard card.pendingRequestId == nil else { continue }
                card.submitted = false
            } else if card.submitted {
                card.pendingRequestId = nil
                card.submitted = false
                card.error = Self.visualAidFailedText
            } else {
                continue
            }
            visualAids[aid.id] = card
        }
    }

    private static let visualAidFailedText = "Couldn't send your answer. Try again."

    private static func visualAidRejectionText(_ reason: String) -> String {
        switch reason {
        case "notWriter": "Take over this session to answer."
        case "notFound": "This visual is no longer available."
        case "alreadyAnswered": "This question was already answered."
        case "invalid": "That answer wasn't accepted. Check your choice and try again."
        default: visualAidFailedText
        }
    }

    /// Drops each unsettled draft the host now shows in a row or queue item added since its send.
    /// A user row appends attachment labels after the text, and the host trims what it records.
    private func settle(rows: [RemoteWireMessage] = [], queued: [RemoteQueuedPrompt] = []) {
        unsettled.removeAll { sent in
            let text = sent.draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let images = sent.draft.images.count
            return rows.contains { $0.kind == "user" && $0.index >= sent.rowFloor && ($0.text ?? "").hasPrefix(text) }
                || queued.contains { !sent.priorQueue.contains($0.id) && $0.text == text && $0.imageCount == images }
        }
    }

    private func resubscribe() {
        state.resetResubscribeRequest()
        state.expectNewTranscript()
        // A page request or image read sent before a reconnect has no reply coming, and
        // rows whose messages are unchanged won't ask again, so resend the unanswered reads.
        fetchingOlder = false
        forgetTransientState()
        hub.send(.subscribe(sessionId: sessionId), to: hostID)
        let displayPaths = displayLoads.compactMap { key, load in
            load == .loading && key.hasPrefix(Self.hostKeyPrefix) ? String(key.dropFirst(Self.hostKeyPrefix.count)) : nil
        }
        for path in Set(requestedImages.filter { images[$0] == nil }).union(displayPaths) {
            hub.send(.readTranscriptImage(sessionId: sessionId, path: path), to: hostID)
        }
        for (key, load) in artifacts {
            if case .loading = load { sendArtifactRead(key) }
        }
        refreshCanLoadOlder()
    }

    private func receive(_ message: PhoneServerMessage) {
        // Closed, the listener stays only for the outcome of sent prompts.
        if subscription == nil {
            guard case .promptRejected(let id, _) = message, id == sessionId else { return }
        }
        switch message {
        case .sessionTabActionSucceeded(let id) where id == sessionId:
            let reopened = tabAction == .reopen
            tabAction = nil
            // The host dropped the closed session's subscription; a new one brings its snapshot.
            if reopened {
                close()
                open()
            }
        case .sessionTabActionFailed(let id, let message) where id == sessionId:
            tabAction = nil
            tabActionError = message
        case .transcriptImage(let id, let path, let data) where id == sessionId:
            if requestedImages.contains(path), images[path] == nil {
                Task { [weak self] in
                    let image = await Self.decode(data, .thumbnail)
                    self?.images[path] = image.map(LoadedImage.image) ?? .unavailable
                }
            }
            let key = Self.hostKeyPrefix + path
            if displayLoads[key] == .loading {
                Task { [weak self] in
                    let image = await Self.decode(data, .display)
                    self?.landDisplay(key, image)
                }
            }
            return
        case .artifactContents(let id, let path, let version, let kind, let data) where id == sessionId:
            let key = ArtifactVersion(path: path, version: version)
            // Every follower of the session gets every reply; only an open viewer's read lands.
            guard case .loading = artifacts[key] else { return }
            Task { [weak self] in
                let content = await Self.artifactContent(kind, data)
                guard let self, case .loading = artifacts[key] else { return }
                artifacts[key] = .loaded(content)
            }
            return
        case .artifactUnavailable(let id, let path, let version, let reason, let byteSize) where id == sessionId:
            let key = ArtifactVersion(path: path, version: version)
            if case .loading = artifacts[key] { artifacts[key] = .unavailable(reason, byteSize: byteSize) }
            return
        case .toolTerminal(let id, let terminalId, let text, _, let exitCode, let signal, let retained) where id == sessionId:
            // Every follower of the session gets every reply, asked for or not.
            let tail = ToolTerminalTail(text: text, exitCode: exitCode, signal: signal, retained: retained)
            if toolTerminals[terminalId] != tail { toolTerminals[terminalId] = tail }
            // A call can end before its terminal exits; keep reading until the exit lands.
            if tail.isAwaitingExit { pollTerminals() }
            return
        case .sideQuestionStarted(let id, let requestId, let side, let start) where id == sessionId:
            if sideQuestion?.requestId == requestId, sideQuestion?.error == nil {
                sideQuestion?.answerStart = start
                sideQuestion?.sideSessionId = side
            }
            return
        case .sideQuestionKept(let id, let requestId, let side) where id == sessionId:
            if sideQuestion?.requestId == requestId, sideQuestion?.sideSessionId == side {
                sideQuestion?.kept = true
                sideQuestion?.isKeeping = false
            }
            return
        case .sideQuestionFailed(let id, let requestId, let message) where id == sessionId:
            guard sideQuestion?.requestId == requestId else { return }
            sideQuestion?.isKeeping = false
            sideQuestion?.error = message
            return
        case .nextPromptSuggestion(let id, let text) where id == sessionId:
            // Every follower gets the reply; it counts only for the transcript it was asked for.
            if let text, !text.isEmpty, streamingState == "idle", state.messagesGeneration == suggestionGeneration {
                nextPromptSuggestion = text
            }
            return
        case .subagentTranscript(let id, let subagentId, let found, let state, let messages) where id == sessionId:
            // Rows whose message is unchanged keep their item, so a poll does not re-highlight them.
            let old = Dictionary((subagentTranscripts[subagentId]?.items ?? []).map { ($0.id, $0) },
                                 uniquingKeysWith: { _, newer in newer })
            // Prefixed: image and markdown caches are keyed by row id, and the child's ids repeat the parent's.
            let items = messages.filter { $0.isHidden != true }.map { message in
                let itemId = "\(subagentId)/\(message.stableId)"
                return old[itemId].flatMap { $0.message == message ? $0 : nil }
                    ?? TranscriptItem(message: message, worktreeRoot: worktreeRoot, id: itemId)
            }
            subagentTranscripts[subagentId] = SubagentTranscript(found: found, state: state, items: items)
            return
        case .transcriptSnapshot(let id, _, _, _, _, _, _, _, _) where id == sessionId,
             .transcriptPage(let id, _, _, _) where id == sessionId:
            fetchingOlder = false
            if case .transcriptSnapshot(_, _, _, let rows, _, _, _, _, _) = message {
                snapshotsReceived += 1
                settle(rows: rows)
                applyVisualAidRows(rows, snapshot: true)
            }
        case .transcriptDelta(let id, _, _, let rows, _, _, _) where id == sessionId:
            settle(rows: rows)
            applyVisualAidRows(rows, snapshot: false)
        case .visualAidRejected(let id, let visualId, let reason, let requestId) where id == sessionId:
            // Session-scoped, so every phone gets it: only the card waiting on this request applies it.
            if let visual = UUID(uuidString: visualId), let pending = visualAids[visual]?.pendingRequestId,
               requestId == nil || requestId == pending
            {
                visualAids[visual]?.pendingRequestId = nil
                visualAids[visual]?.submitted = false
                visualAids[visual]?.error = Self.visualAidRejectionText(reason)
            }
        case .stopPending(let id) where id == sessionId:
            isStopping = true
            stopGeneration += 1
            let generation = stopGeneration
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if let self, generation == stopGeneration { isStopping = false }
            }
        case .promptRejected(let id, let reason) where id == sessionId:
            if !unsettled.isEmpty {
                // Ahead of what the user typed since, as the Mac does, so neither is lost.
                let rejected = unsettled.removeFirst().draft
                draft = ComposerDraft(content: rejected.content.appending(draft.content),
                                      images: rejected.images + draft.images)
            }
            rejection = reason ?? state.config?.agentIssue?.message ?? "The host refused this prompt."
            if subscription == nil, unsettled.isEmpty { listener = nil }
        case .queueEditRestored(let id, _, let text) where id == sessionId:
            let restored = RemoteComposerDraft.restoring(
                text, commands: (config?.availableCommands ?? []).map(\.command), codeHost: config?.codeHost?.kind, caret: nil)
            draft.content = draft.content.appending(restored)
        case .mentionCandidates(let id, let query, let candidates) where id == sessionId:
            if query == lastMentionQuery {
                mentionCandidates = candidates
                mentionCandidatesQuery = query
            }
            return
        case .referenceSummaries(let id, let entries) where id == sessionId:
            references.apply(entries)
            return
        case .error(let message, let id) where id == sessionId:
            rejection = message
        case .queueState(let id, let queued) where id == sessionId:
            settle(queued: queued)
        default:
            break
        }
        // The latch stays set until the fresh snapshot clears it, so the out-of-order deltas
        // still in flight do not each ask again. Released only when the ask could not go out.
        if state.apply(message) {
            if hub.state(of: hostID) == .online {
                hub.send(.subscribe(sessionId: sessionId), to: hostID)
            } else {
                state.resetResubscribeRequest()
            }
        }
        publish()
    }

    /// Copies what the screen reads out of the sync state, refolding `items` only when the rows,
    /// the turn's activity or a group's expansion changed, and reusing every item whose message did not.
    private func publish() {
        // The worktree comes with the hub's session list, which can land after the first frames.
        // Clearing every item also recomputes file-edit diffs, which do not depend on the root; that
        // happens about once per session, so it is not worth keeping them.
        if let root = summary?.checkout?.rootPath ?? summary?.worktree?.path, root != worktreeRoot {
            worktreeRoot = root
            messageItems = [:]
            shownFold = nil
        }
        let fold = FoldKey(messages: state.messagesGeneration, expansion: seeds.generation,
                           isTurnActive: state.streamingState != "idle", captions: state.turnCaptions,
                           pending: unsettled.filter(\.showsPendingRow).map(\.id))
        if fold != shownFold {
            shownFold = fold
            items = foldedItems(isTurnActive: fold.isTurnActive) + pendingItems
        }
        if hasSnapshot != (state.epoch != nil) { hasSnapshot = state.epoch != nil }
        if isClosed != state.isClosed { isClosed = state.isClosed }
        if streamingState != state.streamingState { streamingState = state.streamingState }
        if streamingState == "idle", isStopping { isStopping = false }
        if hasCancellableBackgroundWork != state.hasCancellableBackgroundWork {
            hasCancellableBackgroundWork = state.hasCancellableBackgroundWork
        }
        if config != state.config { config = state.config }
        if queue != state.queue { queue = state.queue }
        let pendingQueue = unsettled.filter { !$0.showsInTranscript && !$0.stale }.map {
            RemoteQueuedPrompt(id: TranscriptItem.pendingPrefix + $0.id.uuidString, text: $0.draft.text,
                               imageCount: $0.draft.images.count, resourceCount: 0, status: "pending",
                               lastError: nil, scheduledAt: nil, canRemove: false)
        }
        if self.pendingQueue != pendingQueue { self.pendingQueue = pendingQueue }
        if canDrive != state.canDrive { canDrive = state.canDrive }
        var holding = settle(\.permission, state.pendingPermission, .permission)
        holding = settle(\.question, state.pendingQuestion, .question) || holding
        holding = settle(\.plan, state.pendingPlan, .plan) || holding
        holding = settle(\.elicitation, state.pendingElicitation, .elicitation) || holding
        sendDeferredAnswers()
        if holding, holdTask == nil {
            holdTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                holdTask = nil
                permission = state.pendingPermission
                question = state.pendingQuestion
                plan = state.pendingPlan
                elicitation = state.pendingElicitation
                if permission == nil { answered.remove(.permission) }
                if question == nil { answered.remove(.question) }
                if plan == nil { answered.remove(.plan) }
                if elicitation == nil { answered.remove(.elicitation) }
            }
        }
        refreshCanLoadOlder()
        pollTerminals()
        refreshNextPromptSuggestion()
    }

    /// Asks once per finished transcript for a suggestion, and drops one the
    /// transcript has moved past.
    private func refreshNextPromptSuggestion() {
        let generation = state.messagesGeneration
        if nextPromptSuggestion != nil, streamingState != "idle" || generation != suggestionGeneration {
            nextPromptSuggestion = nil
        }
        guard generation != suggestionGeneration, streamingState == "idle", canDrive, hasSnapshot, isOpen,
              permission == nil, question == nil, plan == nil, elicitation == nil,
              hub.state(of: hostID) == .online,
              hub.supports(HostProtocolCapability.sessionsNextPromptV1, on: hostID) else { return }
        suggestionGeneration = generation
        hub.send(.suggestNextPrompt(sessionId: sessionId), to: hostID)
    }

    /// Puts the suggestion in the composer, ready to edit.
    func acceptNextPromptSuggestion() {
        guard let nextPromptSuggestion, draft.content.isEmpty else { return }
        draft.content = RemoteComposerDraft.restoring(
            nextPromptSuggestion, commands: (config?.availableCommands ?? []).map(\.command),
            codeHost: config?.codeHost?.kind, caret: nil)
        self.nextPromptSuggestion = nil
        composerFocusRequest += 1
    }

    /// Reads the terminals of expanded tool calls: once a second while their call runs, then once
    /// more when it ends.
    private func pollTerminals() {
        guard !expanded.isEmpty, canReadTerminals else { return stopTerminalPoll() }
        let (running, settled) = expandedTerminals()
        for id in settled where settledTerminals.insert(id).inserted { readTerminal(id) }
        guard !running.isEmpty else { return stopTerminalPoll() }
        // A card expanded while the poll already runs gets its first read now, not on the next tick.
        for id in running where polledTerminals.insert(id).inserted { readTerminal(id) }
        guard terminalPoll == nil else { return }
        terminalPoll = Task { @MainActor [weak self] in
            repeat {
                try? await Task.sleep(for: .seconds(1))
            } while !Task.isCancelled && self?.pollRunningTerminals() == true
        }
    }

    /// One poll tick; false, with the poll cleared, once no expanded call is running.
    private func pollRunningTerminals() -> Bool {
        let running = expandedTerminals().running
        guard !running.isEmpty, canReadTerminals else {
            stopTerminalPoll()
            return false
        }
        running.forEach(readTerminal)
        return true
    }

    private func stopTerminalPoll() {
        terminalPoll?.cancel()
        terminalPoll = nil
        polledTerminals = []
    }

    /// Only hosts that advertise the request get it: an older one fails to decode it.
    private var canReadTerminals: Bool {
        isOpen && hub.state(of: hostID) == .online && hub.supports(PeerToolTerminalCapability.v1, on: hostID)
    }

    func readTerminal(_ terminalId: String) {
        guard canReadTerminals else { return }
        hub.send(.readToolTerminal(sessionId: sessionId, terminalId: terminalId), to: hostID)
    }

    /// Whether the host serves `readSubagent`; an older one fails to decode it.
    var supportsSubagents: Bool {
        hub.supports(PeerSubagentCapability.v1, on: hostID)
    }

    /// Asks for a subagent's transcript; checked on every call, as the capability goes with the connection.
    func readSubagent(_ subagentId: String) {
        guard isOpen, hub.state(of: hostID) == .online, supportsSubagents else { return }
        hub.send(.readSubagent(sessionId: sessionId, subagentId: subagentId), to: hostID)
    }

    /// One artifact Version as the host answered `readArtifact`, held while its viewer is open.
    enum ArtifactLoad {
        case loading
        case loaded(ArtifactContent)
        case unavailable(RemoteArtifactUnavailableReason, byteSize: Int?)
    }

    /// An artifact Version's bytes as the viewer draws them; Markdown arrives parsed.
    enum ArtifactContent {
        case html(String)
        case markdown([MarkdownBlock])
        case image(UIImage)
        /// A kind the phone does not draw, or an image it could not decode: the viewer shows title and size.
        case file
    }

    struct ArtifactVersion: Hashable {
        let path: String
        let version: Int

        init(_ reference: ACPArtifactReference) {
            path = reference.path
            version = reference.version
        }

        init(path: String, version: Int) {
            self.path = path
            self.version = version
        }
    }

    /// Open viewers' artifact Versions; a closed viewer's entry is dropped with its bytes.
    private(set) var artifacts: [ArtifactVersion: ArtifactLoad] = [:]

    /// Whether the host serves `readArtifact`; an older one fails to decode it.
    var supportsArtifacts: Bool {
        hub.supports(HostProtocolCapability.artifacts, on: hostID)
    }

    /// Asks for an artifact Version's bytes for its viewer. Asked offline, it goes out when the host is back.
    func openArtifact(_ reference: ACPArtifactReference) {
        let key = ArtifactVersion(reference)
        guard supportsArtifacts, artifacts[key] == nil else { return }
        artifacts[key] = .loading
        if hub.state(of: hostID) == .online { sendArtifactRead(key) }
    }

    /// Drops a closed viewer's bytes; a late answer for them is ignored.
    func closeArtifact(_ reference: ACPArtifactReference) {
        artifacts[ArtifactVersion(reference)] = nil
    }

    private func sendArtifactRead(_ key: ArtifactVersion) {
        hub.send(.readArtifact(sessionId: sessionId, path: key.path, version: key.version), to: hostID)
    }

    /// Decodes an artifact's text, parses its Markdown, or prepares its image off the main actor: a Version
    /// can be 4 MiB.
    @concurrent
    private nonisolated static func artifactContent(_ kind: ArtifactKind, _ data: Data) async -> ArtifactContent {
        switch kind {
        case .html:
            return .html(String(decoding: data, as: UTF8.self))
        case .markdown:
            return .markdown(MarkdownBlock.parse(String(decoding: data, as: UTF8.self)))
        case .image:
            guard let image = UIImage(data: data) else { return .file }
            return .image(await image.byPreparingForDisplay() ?? image)
        case .other:
            return .file
        }
    }

    /// The terminal ids of the expanded tool-call rows, split by whether they still run: their call
    /// runs, or their last tail has no exit yet.
    private func expandedTerminals() -> (running: [String], settled: [String]) {
        var running: [String] = [], settled: [String] = []
        for item in items where item.kind == .message && expanded.contains(item.id) {
            guard case .toolCall(let call) = item.row else { continue }
            let live = Self.isRunning(call)
            for id in call.terminalIds {
                if live || toolTerminals[id]?.isAwaitingExit == true { running.append(id) } else { settled.append(id) }
            }
        }
        return (running, settled)
    }

    static func isRunning(_ call: ACPToolCall) -> Bool {
        call.status == "pending" || call.status == "in_progress"
    }

    /// Folds thinking and tool calls into activity groups as the Mac's transcript does.
    /// `state.messages` already leaves out hidden rows.
    private func foldedItems(isTurnActive: Bool) -> [TranscriptItem] {
        let messages = state.messages
        let base = messages.map { message in
            if let old = messageItems[message.stableId], old.message == message { return old }
            return TranscriptItem(message: message, worktreeRoot: worktreeRoot)
        }
        messageItems = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        let foldItems = base.map(\.foldItem)
        let rows = RemoteTranscriptFold.renderRows(
            messages: messages, items: foldItems, isTurnActive: isTurnActive,
            isExpanded: { [seeds] in seeds.isExpanded($0) }, memberLimit: { [seeds] in seeds.memberLimit($0) })
        return rows.flatMap { row -> [TranscriptItem] in
            switch row {
            case .message(let visible):
                let answer = base[visible.index]
                guard let changes = ACPTurnChanges.forAnswer(
                    at: visible.index, count: base.count, isTurnActive: isTurnActive,
                    item: { [worktreeRoot] in Self.turnChangesItem(base[$0].row, worktreeRoot: worktreeRoot) })
                else { return [answer] }
                let caption = state.turnCaptions[answer.message.index]
                return [answer, TranscriptItem(header: .turnChanges(changes, caption: caption),
                                               id: "turn-changes:" + answer.id, first: answer)]
            case .toolCallGroupMember(let visible, _):
                var member = base[visible.index]
                member.isGroupMember = true
                return [member]
            case .toolCallGroup(let group), .toolCallGroupHeader(let group):
                let members = group.members.map(\.stableId)
                // Keeps a collapse or expand sticking while the run grows past what the user touched.
                seeds.syncLineage(members: members)
                seeds.syncCollapsed(members: members)
                let summary = ACPToolCallGroupSummary(
                    toolCalls: RemoteTranscriptFold.summaryToolCalls(of: group, items: foldItems),
                    kind: group.kind, isLive: group.isLive)
                let expanded = if case .toolCallGroupHeader = row { true } else { false }
                let hidden = expanded ? members.count - (seeds.memberLimit(group) ?? members.count) : 0
                return [TranscriptItem(header: .groupHeader(group, summary, expanded: expanded, hiddenCount: max(0, hidden)),
                                       id: group.id, first: base[group.members[0].index])]
            }
        }
    }

    private static func turnChangesItem(_ row: RemoteTranscriptRow, worktreeRoot: String?) -> ACPTurnChanges.Item {
        switch row {
        case .user: .user
        case .agent: .agent
        case .fileEdit(let edit): .fileEdit(.init(path: edit.path, added: edit.added, removed: edit.removed))
        case .toolCall(let call): .toolCallEdits(ACPTurnChanges.written(by: call, worktreeRoot: worktreeRoot))
        default: .other
        }
    }

    /// A request that resolves is kept briefly: on a resubscribe or take-over the host resolves
    /// it and re-sends it in separate frames, and a card that vanished between them would lose
    /// what the user typed. Returns true while a resolved request is still being held.
    private func settle<T: Equatable>(_ shown: ReferenceWritableKeyPath<TranscriptSession, T?>, _ new: T?,
                                      _ kind: RequestKind) -> Bool {
        if let new {
            let old = self[keyPath: shown]
            if old != new {
                self[keyPath: shown] = new
                requestRevisions[kind, default: 0] += 1
                answered.remove(kind)
                if old != nil { replacedAt[kind] = .now }
            }
            return false
        }
        return self[keyPath: shown] != nil
    }

    /// Decoded and downscaled off the main actor, once on arrival, so neither the frame handler
    /// nor a cell decodes a full-size photo.
    @concurrent
    private nonisolated static func decodeInline(
        _ string: String, _ resolve: @Sendable (String) -> RemoteTranscriptImageSource
    ) async -> UIImage? {
        guard case .inline(let data) = resolve(string) else { return nil }
        return await decode(data, .display)
    }

    @concurrent
    private nonisolated static func decode(_ data: Data?, _ size: ImageSize) async -> UIImage? {
        guard let data, let image = UIImage(data: data) else { return nil }
        switch size {
        case .thumbnail:
            // 288 px fills the row's 96 pt square at 3x.
            let scale = 288 / min(image.size.width, image.size.height)
            let size = scale < 1 ? CGSize(width: image.size.width * scale, height: image.size.height * scale) : image.size
            return await image.byPreparingThumbnail(ofSize: size) ?? image
        case .display:
            // A row is at most ~400 pt wide or 320 pt tall, so 1200 px on the long side is sharp at 3x.
            let long = max(image.size.width, image.size.height)
            let fit = 1200 / (long * image.scale)
            guard fit < 1 else { return await image.byPreparingForDisplay() ?? image }
            let target = CGSize(width: image.size.width * image.scale * fit, height: image.size.height * image.scale * fit)
            guard let thumb = await image.byPreparingThumbnail(ofSize: target), let cgImage = thumb.cgImage else {
                return image
            }
            // Only the bitmap shrinks: the point size stays the source's, so the row never upscales it.
            let pixels = max(thumb.size.width, thumb.size.height) * thumb.scale
            return UIImage(cgImage: cgImage, scale: pixels / long, orientation: thumb.imageOrientation)
        }
    }

    private func refreshCanLoadOlder() {
        let can = !fetchingOlder && state.olderPageBeforeIndex != nil
        if canLoadOlder != can { canLoadOlder = can }
    }
}
