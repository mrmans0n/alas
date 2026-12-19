import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasACP

/// Narrow observable holder for the rapidly-mutating slice of session
/// state (transcript + stream state + pending permission). Lives inside
/// `ACPSession`. Views that only care about the transcript can observe
/// this instead of the full `ACPSession`, so updates to model/mode/setup
/// state no longer invalidate the message list.
@MainActor
public final class ACPTranscript: ChangeTracking {
    nonisolated(unsafe) public let willChange = ChangeSignal<Void>()
    public var onNextPromptActivity: (() -> Void)?
    /// Keeps a completed tool call's whole output when it leaves the render
    /// window, for a transcript with no stored rows to reload it from (a
    /// followed session's in-memory view).
    public var keepsHiddenToolOutput = false
    @Tracked public var messages: [ACPMessage] = [] {
        willSet { if !isReplacingMessageMetadata { onNextPromptActivity?() } }
        didSet {
            let mutation = pendingMessagesMutation
            // Incremental mutation helpers maintain timestamps directly. Only
            // direct or wholesale assignments need to reconcile the map.
            if mutation == nil {
                synchronizeMessageCreatedAts()
            }
            messagesGeneration &+= 1
            if !isReplacingMessageMetadata { conversationRevision &+= 1 }
            updatePlanCaches(for: mutation)
            updateMessageIndexCaches(for: mutation)
            pendingMessagesMutation = nil
            recordMessagesDiff(old: oldValue)
        }
    }
    private enum MessagesMutation {
        case append(ACPMessage)
        case replace(index: Int, old: ACPMessage, new: ACPMessage)
        case prepend(count: Int)
        /// One message inserted at an arbitrary (not necessarily 0 or tail)
        /// position — unlike `prepend`, every OTHER index only shifts if it
        /// was already `>= index`. See `insertMessage`.
        case insert(index: Int)
        case planNeutral
    }
    private var pendingMessagesMutation: MessagesMutation?
    private var isReplacingMessageMetadata = false
    private var latestPlanMessageIndex: Int?
    public private(set) var latestUserMessageIndex: Int?
    public enum TextMessageKind: Hashable, Sendable {
        case user
        case agent
        case thought
    }
    private struct TextMessageKey: Hashable {
        let kind: TextMessageKind
        let messageId: String

        public init(kind: TextMessageKind, messageId: String) {
            self.kind = kind
            self.messageId = messageId
        }
    }
    private var textMessageIndices: [TextMessageKey: Int] = [:]
    private var toolCallIndices: [String: Int] = [:]
    private var failureIncidentIndices: [String: Int] = [:]
    private var fileChangeReportIndices: [String: Int] = [:]
    #if DEBUG
    public private(set) var planCacheRebuildCountForTests = 0
    public private(set) var messageIndexCacheRebuildCountForTests = 0
    #endif
    /// Bumped on every `messages` array mutation. Non-published: consumed by
    /// value caches (visible-rows lookup) that must invalidate when the array
    /// changes, without adding another objectWillChange source.
    public private(set) var messagesGeneration: UInt64 = 0
    /// Moves with `messagesGeneration`, except for `replaceMessageMetadata`: what
    /// a next-prompt offer or a recap compares to tell whether the conversation
    /// it describes has changed.
    public private(set) var conversationRevision: UInt64 = 0
    /// Mutation log consumed by remote-web gateways for incremental deltas.
    /// Recording is enabled only while at least one gateway is subscribed.
    public let changeLog = ACPTranscriptChangeLog()
    @Tracked public var streamingState: ACPSession.StreamingState = .idle { willSet { onNextPromptActivity?() } }
    @Tracked public var pendingPermission: ACPSession.PendingPermission? { willSet { onNextPromptActivity?() } }
    @Tracked public var pendingQuestion: ACPSession.PendingQuestion? { willSet { onNextPromptActivity?() } }
    @Tracked public var pendingPlan: ACPSession.PendingPlan? { willSet { onNextPromptActivity?() } }
    @Tracked public var pendingUserInputs: [ACPUserInputRequest] = [] { willSet { onNextPromptActivity?() } }
    /// The pending inputs the agent waits on. Every gate (queue, submit,
    /// restart, fork, next prompt, blockers, notifications) reads these, so
    /// an optional (Codex async) question never holds the session.
    public var blockingUserInputs: [ACPUserInputRequest] { pendingUserInputs.filter(\.isBlocking) }
    /// Pending questions the agent keeps working past; shown, never waited on.
    public var optionalUserInputs: [ACPUserInputRequest] { pendingUserInputs.filter { !$0.isBlocking } }
    public var hasBlockingUserInput: Bool { pendingUserInputs.contains(where: \.isBlocking) }
    /// The input a single-slot surface shows: the first blocking one, else
    /// the first optional one.
    public var presentedUserInput: ACPUserInputRequest? {
        pendingUserInputs.first(where: \.isBlocking) ?? pendingUserInputs.first
    }
    @Tracked public var urlElicitationWaits: [ACPURLElicitationWait] = [] { willSet { onNextPromptActivity?() } }
    /// Items of the plan emitted for the current turn. Updated when the
    /// transcript array changes so high-frequency streaming ticks do not scan
    /// the full message list from `ACPSessionView` / plan UI bodies.
    @Tracked public private(set) var currentPlan: [ACPMessage.PlanItem]?
    /// Tick incremented (throttled) on streaming chunks that mutate an
    /// existing agent/thought buffer. Deliberately NOT `@Published`: the
    /// buffer itself publishes to the row rendering it, and that row's
    /// intrinsic-size invalidation is what re-measures and re-pins the
    /// transcript. Publishing here re-ran the whole transcript pane's row
    /// spec rebuild ~30 times a second for content it does not read.
    /// Observers that summarize streamed text subscribe to `streamingTicks`.
    public var streamingTick: UInt32 = 0
    /// Fires with every `streamingTick` increment.
    public let streamingTicks = ChangeSignal<Void>()
    /// Wall-clock time (`ProcessInfo.systemUptime`) of the last `streamingTick`
    /// publish. Used to throttle publishes to `streamingTickMinInterval`.
    private var lastStreamingTickPublish: TimeInterval = 0
    /// Pending trailing-edge publish scheduled when a chunk arrives inside
    /// the throttle window. Guarantees the last chunk of a fast burst still
    /// produces a publish even if no further chunk arrives to trigger one.
    private var streamingTickDrain: Task<Void, Never>?
    /// True while post-hydration tail-first backfill is materialising older
    /// persisted rows. This is separate from `visibleHead`: a non-zero head
    /// means older rows are available behind the render window, not that an
    /// async load is still running.
    @Tracked public var isBackfillingOlderMessages: Bool = false

    /// Number of known persisted messages that precede `messages[0]` while
    /// tail-first hydration is still materialising the older prefix. This is
    /// deliberately non-published: mutation entry points update it before
    /// publishing the corresponding `messages` change, so observers always
    /// see one coherent local/global index mapping.
    public private(set) var messageIndexOffset: Int = 0

    /// Total known transcript extent even during the tail-only first paint.
    public var logicalMessageCount: Int { messageIndexOffset + messages.count }

    /// Render window: `ACPMessageList` draws `messages[visibleHead..<visibleTail]`.
    /// Reset to `max(0, messages.count - tailWindow)` after hydration so
    /// long transcripts paint quickly; user can scroll up or click the
    /// "Earlier messages…" affordance to reveal older rows in chunks of
    /// `tailWindow`.
    @Tracked public var visibleHead: Int = 0
    /// Exclusive upper bound of the render window. `nil` means the live tail.
    /// Non-tail restored anchors use this to avoid asking SwiftUI to keep every
    /// newer transcript row in a single lazy-stack layout pass.
    @Tracked public var visibleTail: Int?

    /// Number of rows revealed per backfill step. Tuned for chat-style
    /// content where a screenful is a few rows; bigger steps feel like
    /// loading state, smaller steps require too many clicks.
    public static let tailWindow: Int = 30
    /// Upper bound for non-tail render windows. A few chunks gives enough room
    /// for natural scrolling while keeping `ForEach` input bounded.
    public static let maxVisibleRows: Int = tailWindow * 3

    /// Stable ids of streaming text rows whose prompt has completed. A
    /// later ACP text chunk must start a fresh row instead of appending
    /// directly to any completed output.
    public var completedOutputBoundaryMessageIds: Set<String> = []

    /// Index of the row most recently touched by real transcript content —
    /// set at the end of every `ACPSession.apply(_:)` call from whichever
    /// index it actually mutated, EXCLUDING `.plan` (a plan update is a
    /// background tick alongside whatever narration or tool run is
    /// actually in progress, not content of its own, and must not steal or
    /// release liveness).
    ///
    /// This is NOT always the trailing message. `ACPSession.appendStreaming`
    /// locates a chunk's target row by `messageId` regardless of array
    /// position, so an identified commentary stream can resume into an
    /// OLDER row after a later `.agent` row has already been appended
    /// after it (see `interleavedPhasedChunks`). `ACPNarrationLiveness`
    /// reads this directly instead of scanning from the tail so that case
    /// still shimmers the row actually being written to.
    ///
    /// Cleared by `ACPSession.markCompletedOutputBoundary()` so a stale
    /// pointer from a finished turn can never register as live before the
    /// next turn's first chunk lands and sets it fresh.
    ///
    /// Publishes only when it moves: a chunk resuming an older row changes
    /// which row shimmers without changing `messages`.
    public var lastContentTouchIndex: Int? {
        didSet { if oldValue != lastContentTouchIndex { willChange.send() } }
    }

    // MARK: - Render state

    /// Whatever the renderer keeps per transcript, such as parsed markdown.
    /// Opaque to core; the renderer installs it on first use.
    public var renderState: (any ACPTranscriptRenderState)?
    /// Fires with the stable ids of rows that left the visible window, so
    /// render state for them can be dropped.
    public let rowsLeftWindow = ChangeSignal<[String]>()

    private var stableIdCache: [ACPMessage.StableIdentityKey: String] = [:]
    private var messageCreatedAts: [String: Date] = [:]

    public func stableId(for message: ACPMessage) -> String {
        let key = message.stableIdentityKey
        if let cached = stableIdCache[key] {
            return cached
        }
        let stableId = ACPMessage.stableId(for: key)
        stableIdCache[key] = stableId
        return stableId
    }

    /// Drops the render state; call when the transcript itself is discarded
    /// (e.g. session close).
    public func discardRenderState() {
        renderState = nil
        streamingTickDrain?.cancel()
        streamingTickDrain = nil
    }

    // MARK: - Incremental plan caches

    /// Production mutation entry points carry enough context for plan and
    /// message-index caches to update in O(1). Direct `messages` assignments
    /// remain supported for restore/test call sites and safely rebuild once.
    public var currentPlanMessageIndex: Int? {
        guard let latestPlanMessageIndex,
              latestPlanMessageIndex > (latestUserMessageIndex ?? -1) else {
            return nil
        }
        return latestPlanMessageIndex
    }

    public func createdAt(forStableId stableId: String) -> Date? {
        messageCreatedAts[stableId]
    }

    public func createdAt(forMessageAt index: Int) -> Date? {
        guard messages.indices.contains(index) else { return nil }
        return createdAt(forStableId: stableId(for: messages[index]))
    }

    /// Called after each `appendMessage`. Every live transcript append goes
    /// through it, so restored state can watch a reattached turn resume here.
    public var onMessageAdded: ((ACPMessage) -> Void)?

    /// Commit one projected entity after synchronous observers have had a
    /// chance to withdraw the epoch. No timestamp/cache changes precede that.
    func projectMessage(_ message: ACPMessage, at index: Int, replacing: Bool,
        removingIndices: [Int], authorize: @escaping () -> Bool) -> Bool {
        guard authorize(), index >= 0 else { return false }
        let old = messages
        var next = old
        for removal in removingIndices.sorted(by: >) { next.remove(at: removal) }
        guard index <= next.count else { return false }
        if replacing {
            guard next.indices.contains(index) else { return false }
            next[index] = message
        } else { next.insert(message, at: index) }
        onNextPromptActivity?()
        guard authorize() else { return false }
        willChange.send()
        guard $messages.setIfCurrent(next, authorize: authorize) else { return false }
        let mutation: MessagesMutation?
        if removingIndices.isEmpty, replacing { mutation = .replace(index: index, old: old[index], new: message) }
        else if removingIndices.isEmpty, index == old.count { mutation = .append(message) }
        else { mutation = nil }
        synchronizeMessageCreatedAts()
        messagesGeneration &+= 1
        conversationRevision &+= 1
        guard updatePlanCaches(for: mutation, authorize: authorize) else { return false }
        updateMessageIndexCaches(for: mutation)
        recordMessagesDiff(old: old)
        guard authorize() else { return false }
        if !replacing { onMessageAdded?(message) }
        return authorize()
    }

    public func appendMessage(_ message: ACPMessage, createdAt: Date = Date()) {
        messageCreatedAts[stableId(for: message)] = createdAt
        pendingMessagesMutation = .append(message)
        messages.append(message)
        onMessageAdded?(message)
    }

    /// Inserts a message recovered mid-replay at its correct chronological
    /// position, rather than at the tail — e.g. a subagent spawn whose row
    /// never reached SQLite while LATER messages did: appending it would
    /// place the child after output that chronologically preceded it.
    /// `index` is clamped to the current bounds, so a caller-tracked replay
    /// position that has drifted past the array's current size still lands
    /// somewhere valid instead of trapping.
    public func insertMessage(_ message: ACPMessage, at index: Int, createdAt: Date = Date()) {
        let index = min(max(index, 0), messages.count)
        messageCreatedAts[stableId(for: message)] = createdAt
        pendingMessagesMutation = .insert(index: index)
        messages.insert(message, at: index)
    }

    public func replaceMessage(at index: Int, with message: ACPMessage, createdAt: Date? = nil) {
        let old = messages[index]
        let oldStableId = stableId(for: old)
        let newStableId = stableId(for: message)
        if oldStableId != newStableId {
            messageCreatedAts[newStableId] = messageCreatedAts[oldStableId] ?? Date()
            messageCreatedAts.removeValue(forKey: oldStableId)
        }
        if let createdAt {
            messageCreatedAts[newStableId] = createdAt
        }
        pendingMessagesMutation = .replace(index: index, old: old, new: message)
        messages[index] = message
    }

    /// Replaces a row with one that says the same to the conversation, for facts
    /// that can land after the turn they describe finished. The row still publishes,
    /// but this is no next-prompt activity and leaves `conversationRevision` alone,
    /// so it cannot take that turn's offer or recap.
    public func replaceMessageMetadata(at index: Int, with message: ACPMessage) {
        isReplacingMessageMetadata = true
        defer { isReplacingMessageMetadata = false }
        replaceMessage(at: index, with: message)
    }

    /// The visual aid with `id`, searching from the newest row.
    public func visualAid(id: UUID) -> ACPVisualAid? {
        for message in messages.reversed() {
            if case .visualAid(let visual) = message, visual.id == id { return visual }
        }
        return nil
    }

    public func replaceMessages(
        with newMessages: [ACPMessage],
        createdAts: [Date]? = nil,
        messageIndexOffset: Int = 0
    ) {
        let previousCreatedAts = messageCreatedAts
        messageCreatedAts.removeAll(keepingCapacity: true)
        for (index, message) in newMessages.enumerated() {
            let stableId = stableId(for: message)
            let createdAt = createdAts?.indices.contains(index) == true
                ? createdAts![index]
                : previousCreatedAts[stableId] ?? Date()
            messageCreatedAts[stableId] = createdAt
        }
        self.messageIndexOffset = max(0, messageIndexOffset)
        // An index into the OLD array is meaningless once the whole array
        // is swapped out from under it (hydration, fork restore, …) — the
        // next real chunk sets it fresh.
        lastContentTouchIndex = nil
        messages = newMessages
    }

    public func prependMessages(_ older: [ACPMessage], createdAts: [Date]? = nil) {
        guard !older.isEmpty else { return }
        for (index, message) in older.enumerated() {
            let createdAt = createdAts?.indices.contains(index) == true
                ? createdAts![index]
                : Date()
            messageCreatedAts[stableId(for: message)] = createdAt
        }
        messageIndexOffset = max(0, messageIndexOffset - older.count)
        pendingMessagesMutation = .prepend(count: older.count)
        messages.insert(contentsOf: older, at: 0)
    }

    private func synchronizeMessageCreatedAts() {
        let stableIds = Set(messages.map { stableId(for: $0) })
        messageCreatedAts = messageCreatedAts.filter { stableIds.contains($0.key) }
        for message in messages {
            let stableId = stableId(for: message)
            if messageCreatedAts[stableId] == nil {
                messageCreatedAts[stableId] = Date()
            }
        }
    }

    public func globalIndex(forLocalIndex index: Int) -> Int? {
        guard messages.indices.contains(index) else { return nil }
        return messageIndexOffset + index
    }

    public func localIndex(forGlobalIndex index: Int) -> Int? {
        let localIndex = index - messageIndexOffset
        guard messages.indices.contains(localIndex) else { return nil }
        return localIndex
    }

    public func messageIndex(messageId: String, kind: TextMessageKind) -> Int? {
        textMessageIndices[TextMessageKey(kind: kind, messageId: messageId)]
    }

    public func toolCallIndex(toolCallId: String) -> Int? {
        toolCallIndices[toolCallId]
    }

    /// The row of the failure incident whose record has this id.
    public func failureIncidentIndex(id: String) -> Int? {
        failureIncidentIndices[id]
    }

    /// The user row that holds the report reference with this request id.
    public func fileChangeReportIndex(requestId: String) -> Int? {
        fileChangeReportIndices[requestId]
    }

    // MARK: - Incremental message index caches

    private func updateMessageIndexCaches(for mutation: MessagesMutation?) {
        switch mutation {
        case .append(let message):
            cacheMessageIndex(messages.count - 1, for: message)
        case .replace(let index, let old, let new):
            let oldTextKey = textMessageKey(for: old)
            let newTextKey = textMessageKey(for: new)
            if oldTextKey != newTextKey {
                if let oldTextKey, textMessageIndices[oldTextKey] == index {
                    textMessageIndices.removeValue(forKey: oldTextKey)
                    restoreTextMessageIndex(for: oldTextKey)
                }
                if let newTextKey,
                   textMessageIndices[newTextKey].map({ index < $0 }) ?? true {
                    textMessageIndices[newTextKey] = index
                }
            }

            let oldToolCallId = toolCallId(for: old)
            let newToolCallId = toolCallId(for: new)
            if oldToolCallId != newToolCallId {
                if let oldToolCallId, toolCallIndices[oldToolCallId] == index {
                    toolCallIndices.removeValue(forKey: oldToolCallId)
                    restoreToolCallIndex(for: oldToolCallId)
                }
                if let newToolCallId,
                   toolCallIndices[newToolCallId].map({ index < $0 }) ?? true {
                    toolCallIndices[newToolCallId] = index
                }
            }

            let oldIncidentId = failureIncidentId(for: old)
            let newIncidentId = failureIncidentId(for: new)
            if oldIncidentId != newIncidentId {
                if let oldIncidentId, failureIncidentIndices[oldIncidentId] == index {
                    failureIncidentIndices.removeValue(forKey: oldIncidentId)
                    restoreFailureIncidentIndex(for: oldIncidentId)
                }
                if let newIncidentId,
                   failureIncidentIndices[newIncidentId].map({ index < $0 }) ?? true {
                    failureIncidentIndices[newIncidentId] = index
                }
            }

            let oldRequestId = fileChangeReportRequestId(for: old)
            let newRequestId = fileChangeReportRequestId(for: new)
            if oldRequestId != newRequestId {
                if let oldRequestId, fileChangeReportIndices[oldRequestId] == index {
                    fileChangeReportIndices.removeValue(forKey: oldRequestId)
                    restoreFileChangeReportIndex(for: oldRequestId)
                }
                if let newRequestId,
                   fileChangeReportIndices[newRequestId].map({ index < $0 }) ?? true {
                    fileChangeReportIndices[newRequestId] = index
                }
            }
        case .planNeutral:
            break
        case .prepend, .insert, nil:
            rebuildMessageIndexCaches()
        }
    }

    private func rebuildMessageIndexCaches() {
        #if DEBUG
        messageIndexCacheRebuildCountForTests += 1
        #endif
        textMessageIndices.removeAll(keepingCapacity: true)
        toolCallIndices.removeAll(keepingCapacity: true)
        failureIncidentIndices.removeAll(keepingCapacity: true)
        fileChangeReportIndices.removeAll(keepingCapacity: true)
        for index in messages.indices {
            cacheMessageIndex(index, for: messages[index])
        }
    }

    private func cacheMessageIndex(_ index: Int, for message: ACPMessage) {
        if let key = textMessageKey(for: message), textMessageIndices[key] == nil {
            textMessageIndices[key] = index
        }
        if let toolCallId = toolCallId(for: message), toolCallIndices[toolCallId] == nil {
            toolCallIndices[toolCallId] = index
        }
        if let incidentId = failureIncidentId(for: message), failureIncidentIndices[incidentId] == nil {
            failureIncidentIndices[incidentId] = index
        }
        if let requestId = fileChangeReportRequestId(for: message), fileChangeReportIndices[requestId] == nil {
            fileChangeReportIndices[requestId] = index
        }
    }

    /// Message ids are expected to be unique within their kind, but retain
    /// the old first-match behavior if malformed/restored data contains a
    /// duplicate and the cached first occurrence changes identity.
    private func restoreTextMessageIndex(for key: TextMessageKey) {
        if let index = messages.indices.first(where: { textMessageKey(for: messages[$0]) == key }) {
            textMessageIndices[key] = index
        }
    }

    private func restoreToolCallIndex(for toolCallId: String) {
        if let index = messages.indices.first(where: { self.toolCallId(for: messages[$0]) == toolCallId }) {
            toolCallIndices[toolCallId] = index
        }
    }

    private func restoreFailureIncidentIndex(for incidentId: String) {
        if let index = messages.firstIndex(where: { failureIncidentId(for: $0) == incidentId }) {
            failureIncidentIndices[incidentId] = index
        }
    }

    private func restoreFileChangeReportIndex(for requestId: String) {
        if let index = messages.firstIndex(where: { fileChangeReportRequestId(for: $0) == requestId }) {
            fileChangeReportIndices[requestId] = index
        }
    }

    private func fileChangeReportRequestId(for message: ACPMessage) -> String? {
        guard case .user(_, _, _, let attachments, _, _) = message else { return nil }
        return attachments.lazy.compactMap(\.fileChangeReportRequestId).first
    }

    private func failureIncidentId(for message: ACPMessage) -> String? {
        if case .failureIncident(_, let incident) = message { incident.record.id } else { nil }
    }

    private func textMessageKey(for message: ACPMessage) -> TextMessageKey? {
        switch message {
        case .user(_, let messageId?, _, _, _, _):
            TextMessageKey(kind: .user, messageId: messageId)
        case .agent(_, let messageId?, _):
            TextMessageKey(kind: .agent, messageId: messageId)
        case .thought(_, let messageId?, _):
            TextMessageKey(kind: .thought, messageId: messageId)
        default:
            nil
        }
    }

    private func toolCallId(for message: ACPMessage) -> String? {
        guard case .toolCall(let toolCall) = message else { return nil }
        return toolCall.toolCallId
    }

    @discardableResult
    private func updatePlanCaches(for mutation: MessagesMutation?, authorize: (() -> Bool)? = nil) -> Bool {
        switch mutation {
        case .append(let message):
            let index = messages.count - 1
            if case .user = message {
                latestUserMessageIndex = index
            } else if case .plan = message {
                latestPlanMessageIndex = index
            }
            return publishPlanCaches(authorize: authorize)
        case .replace(let index, let old, let new):
            switch (old, new) {
            case (.user, .user):
                break
            case (.plan, .plan):
                if index == latestPlanMessageIndex {
                    return publishPlanCaches(authorize: authorize)
                }
            case (.user, _), (_, .user), (.plan, _), (_, .plan):
                return rebuildPlanCaches(authorize: authorize)
            default:
                break
            }
        case .prepend(let count):
            latestPlanMessageIndex = latestPlanMessageIndex.map { $0 + count }
            latestUserMessageIndex = latestUserMessageIndex.map { $0 + count }
            if latestPlanMessageIndex == nil {
                latestPlanMessageIndex = messages[..<count].lastIndex {
                    if case .plan = $0 { return true }
                    return false
                }
            }
            if latestUserMessageIndex == nil {
                latestUserMessageIndex = messages[..<count].lastIndex {
                    if case .user = $0 { return true }
                    return false
                }
            }
            return publishPlanCaches(authorize: authorize)
        case .insert(let index):
            // Unlike `.prepend`, only indices AT OR AFTER the insertion
            // point shift — an insertion elsewhere in the array leaves an
            // earlier plan/prompt's index untouched.
            latestPlanMessageIndex = latestPlanMessageIndex.map { $0 >= index ? $0 + 1 : $0 }
            latestUserMessageIndex = latestUserMessageIndex.map { $0 >= index ? $0 + 1 : $0 }
            switch messages[index] {
            case .plan where latestPlanMessageIndex == nil: latestPlanMessageIndex = index
            case .user where latestUserMessageIndex == nil: latestUserMessageIndex = index
            default: break
            }
            return publishPlanCaches(authorize: authorize)
        case .planNeutral:
            break
        case nil:
            return rebuildPlanCaches(authorize: authorize)
        }
        return authorize?() ?? true
    }

    @discardableResult
    private func rebuildPlanCaches(authorize: (() -> Bool)? = nil) -> Bool {
        #if DEBUG
        planCacheRebuildCountForTests += 1
        #endif
        latestPlanMessageIndex = messages.lastIndex {
            if case .plan = $0 { return true }
            return false
        }
        latestUserMessageIndex = messages.lastIndex {
            if case .user = $0 { return true }
            return false
        }
        return publishPlanCaches(authorize: authorize)
    }

    private func publishPlanCaches(authorize: (() -> Bool)? = nil) -> Bool {
        let newCurrentPlan: [ACPMessage.PlanItem]?
        if let index = currentPlanMessageIndex,
           case .plan(_, let items) = messages[index] {
            newCurrentPlan = items
        } else {
            newCurrentPlan = nil
        }
        if currentPlan != newCurrentPlan {
            if let authorize {
                willChange.send()
                return $currentPlan.setIfCurrent(newCurrentPlan, authorize: authorize)
            }
            currentPlan = newCurrentPlan
        }
        return authorize?() ?? true
    }

    // MARK: - Remote change tracking

    /// Classify an array mutation for the change log. Index-shifting
    /// operations (shrink, or an identity change at a surviving index —
    /// i.e. a prepend, mid-removal, or wholesale replacement) are
    /// structural; everything else records per-index dirty entries.
    /// Cost is O(count) enum compares, but unchanged elements share
    /// storage (COW) and `StreamingText` compares by identity, so the
    /// scan is cheap — and it only runs while a remote client is
    /// subscribed.
    private func recordMessagesDiff(old: [ACPMessage]) {
        guard changeLog.isTracking else { return }
        guard messages.count >= old.count else {
            changeLog.recordStructural()
            return
        }
        for i in old.indices where old[i] != messages[i] {
            guard old[i].stableIdentityKey == messages[i].stableIdentityKey else {
                changeLog.recordStructural()
                return
            }
            changeLog.record(index: i)
        }
        for i in old.count..<messages.count {
            changeLog.record(index: i)
        }
    }

    /// Decision returned by `streamingTickAction` for a single streaming
    /// chunk arrival.
    public enum StreamingTickAction: Equatable, Sendable {
        /// Publish `streamingTick` immediately.
        case publishNow
        /// Coalesce this chunk into a trailing-edge publish fired after
        /// `after` seconds, unless a further chunk supersedes it first.
        case scheduleDrain(after: TimeInterval)
        /// A drain is already pending; nothing to do for this chunk.
        case drop
    }

    /// Target throttle interval for `streamingTick` publishes: roughly
    /// display refresh rate, so a fast agent response cannot force more than
    /// ~30 full `ACPMessageList` body re-evals per second. `nonisolated`
    /// alongside `streamingTickAction` so the pure decision function stays
    /// callable (and testable) without main-actor isolation.
    public nonisolated static let streamingTickMinInterval: TimeInterval = 1.0 / 30.0

    /// Pure decision for how a streaming chunk arrival should affect the
    /// throttled `streamingTick` publish. Kept side-effect free and
    /// `nonisolated` so it is trivially unit-testable without a running
    /// transcript instance.
    public nonisolated static func streamingTickAction(
        elapsedSincePublish: TimeInterval,
        hasPendingDrain: Bool,
        minInterval: TimeInterval = streamingTickMinInterval
    ) -> StreamingTickAction {
        if hasPendingDrain { return .drop }
        if elapsedSincePublish >= minInterval { return .publishNow }
        return .scheduleDrain(after: minInterval - elapsedSincePublish)
    }

    /// Streaming chunk appends mutate a `StreamingText` buffer in place —
    /// the array element compares equal (identity equality), so
    /// `messages.didSet` cannot see them. Callers pass the mutated index.
    /// Replaces direct `streamingTick &+= 1` writes.
    ///
    /// `streamingTick` publishes are throttled to `streamingTickMinInterval`
    /// with a trailing edge (see `streamingTickAction`): a fast burst of
    /// chunks coalesces into at most ~30 publishes/sec, but the last chunk
    /// in a burst is always eventually delivered via the scheduled drain
    /// task, even if no further chunk arrives. The change log recording
    /// below is intentionally NOT throttled — every chunk still records a
    /// per-index dirty entry for remote-web gateway consumers.
    public func noteStreamingChange(at index: Int) {
        onNextPromptActivity?()
        if changeLog.isTracking, messages.indices.contains(index) {
            changeLog.record(index: index)
        }
        let now = ProcessInfo.processInfo.systemUptime
        switch Self.streamingTickAction(
            elapsedSincePublish: now - lastStreamingTickPublish,
            hasPendingDrain: streamingTickDrain != nil
        ) {
        case .publishNow:
            lastStreamingTickPublish = now
            publishStreamingTick()
        case .scheduleDrain(let delay):
            streamingTickDrain = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.streamingTickDrain = nil
                self.lastStreamingTickPublish = ProcessInfo.processInfo.systemUptime
                self.publishStreamingTick()
            }
        case .drop:
            break
        }
    }

    private func publishStreamingTick() {
        streamingTick &+= 1
        streamingTicks.send()
    }

    // MARK: - Render window helpers

    /// Budget mixed activity together so folded work does not evict visible context.
    /// Keep the existing raw-message cap because grouping can be disabled.
    public static func tailWindowHead(messages: [ACPMessage], tailWindow: Int = ACPTranscript.tailWindow) -> Int {
        guard tailWindow > 0, !messages.isEmpty else { return 0 }
        func isActivity(_ message: ACPMessage) -> Bool {
            switch message {
            case .toolCall, .thought, .plan: true
            case .agent(_, _, let buffer): buffer.phase == .commentary
            default: false
            }
        }
        var index = messages.count
        var unitsRemaining = tailWindow
        while index > 0, unitsRemaining > 0 {
            if isActivity(messages[index - 1]) {
                var scanned = 0
                var cursor = index
                while cursor > 0, scanned < Self.maxVisibleRows, isActivity(messages[cursor - 1]) {
                    cursor -= 1
                    scanned += 1
                }
                index = cursor
            } else {
                index -= 1
            }
            unitsRemaining -= 1
        }
        return index
    }

    /// Reset `visibleHead` to show the last `tailWindow` messages. Call
    /// after hydration applies a transcript. No-op for transcripts shorter
    /// than `tailWindow`.
    public func resetWindowToTail() {
        setVisibleWindow(head: Self.tailWindowHead(messages: messages), tail: nil)
    }

    /// Reveal one more `tailWindow`-sized chunk of older messages.
    /// Clamps at zero. Idempotent at the head.
    ///
    /// `boundTail: false` (AppKit scroller) keeps the current tail so the
    /// window grows monotonically while the user browses history — the
    /// mounted-view cap lives in the tiling controller, not the window model.
    public func stepHeadBack(boundTail: Bool = true) {
        let currentTail = visibleTailBound
        let newHead = max(0, visibleHead - Self.tailWindow)
        if boundTail {
            let boundedTail = min(messages.count, newHead + Self.maxVisibleRows)
            setVisibleWindow(head: newHead, tail: min(currentTail, boundedTail))
        } else {
            setVisibleWindow(head: newHead, tail: visibleTail)
        }
    }

    /// Reveal one more chunk of newer messages while keeping the row currently
    /// near the viewport top inside the bounded window when possible.
    ///
    /// `boundHead: false` (AppKit scroller) keeps the current head so newer
    /// rows extend the grown window instead of trimming the top.
    public func stepTailForward(preserving preservedIndex: Int?, boundHead: Bool = true) {
        let currentTail = visibleTailBound
        guard currentTail < messages.count else { return }
        var newTail = min(messages.count, currentTail + Self.tailWindow)
        if let preservedIndex,
           preservedIndex >= visibleHead,
           preservedIndex < currentTail {
            let preservingTail = min(newTail, preservedIndex + Self.maxVisibleRows)
            if preservingTail > currentTail {
                newTail = preservingTail
            }
        }
        guard newTail > currentTail else { return }
        let boundedHead = boundHead ? max(0, newTail - Self.maxVisibleRows) : visibleHead
        setVisibleWindow(head: boundedHead, tail: newTail)
    }

    /// Pin `visibleTail` to the current message count when it is still
    /// unbounded (`nil`). Tail-follow deliberately leaves `visibleTail == nil`
    /// so the window tracks the growing end; the moment the user pauses that
    /// follow we must freeze the tail to a finite bound. Otherwise later
    /// appends (a long, tool-heavy turn can add far more than `maxVisibleRows`
    /// messages) would grow `visibleTailBound` to `messages.count` while the
    /// head stays put, and the eager transcript stack would lay out an
    /// ever-larger window. Newer tail messages are then revealed through the
    /// normal bottom-pagination / resume paths instead of unbounded growth.
    ///
    /// No-op when the tail is already finite. The only state carrying a `nil`
    /// tail is the tail-follow window (`resetWindowToTail`), whose head is
    /// `messages.count - tailWindow`, so freezing keeps the span at
    /// `tailWindow`.
    public func freezeVisibleTail() {
        guard visibleTail == nil else { return }
        setVisibleWindow(head: visibleHead, tail: messages.count)
    }

    /// Restore around a remembered non-tail row without rendering the entire
    /// suffix from that row to the transcript tail.
    public func setVisibleWindow(containing index: Int) {
        let head = max(0, min(index, messages.count))
        let tail = min(messages.count, head + Self.maxVisibleRows)
        setVisibleWindow(head: head, tail: tail)
    }

    /// Select a full bounded window around a navigation target, with one
    /// page of older context when available. Near either transcript edge the
    /// window shifts inward instead of shrinking.
    public func setVisibleWindow(around index: Int) {
        guard !messages.isEmpty else {
            setVisibleWindow(head: 0, tail: 0)
            return
        }
        let target = max(0, min(index, messages.count - 1))
        let latestHead = max(0, messages.count - Self.maxVisibleRows)
        let preferredHead = max(0, target - Self.tailWindow)
        let head = min(preferredHead, latestHead)
        setVisibleWindow(head: head, tail: min(messages.count, head + Self.maxVisibleRows))
    }

    /// Move the render window head, dropping markdown caches for any message
    /// whose index is now below the new head. No-op if `newHead` is not greater
    /// than the current `visibleHead`. Use this instead of writing
    /// `visibleHead` directly when advancing the window.
    public func setVisibleHead(_ newHead: Int) {
        setVisibleWindow(head: newHead, tail: nil)
    }

    /// Shift the render window after hidden messages are prepended at the
    /// front. This trims every row below the shifted head because prepended
    /// rows never passed through `setVisibleHead`.
    public func shiftVisibleHeadAfterPrepending(_ insertedCount: Int) {
        guard insertedCount > 0 else { return }
        let shiftedHead = max(0, min(visibleHead + insertedCount, messages.count))
        let shiftedTail = visibleTail.map { max(shiftedHead, min($0 + insertedCount, messages.count)) }
        trimHiddenMessages(in: [0..<shiftedHead])
        visibleHead = shiftedHead
        visibleTail = shiftedTail
    }

    public var visibleTailBound: Int {
        max(visibleHead, min(visibleTail ?? messages.count, messages.count))
    }

    public func setVisibleWindow(head newHead: Int, tail newTail: Int?) {
        let clampedHead = max(0, min(newHead, messages.count))
        let clampedTail = newTail.map { max(clampedHead, min($0, messages.count)) }
        let normalizedTail = clampedTail
        guard clampedHead != visibleHead || normalizedTail != visibleTail else { return }
        var rangesToTrim: [Range<Int>] = []
        if clampedHead > visibleHead {
            rangesToTrim.append(visibleHead..<clampedHead)
        }
        let oldTail = visibleTailBound
        let newTail = normalizedTail ?? messages.count
        if newTail < oldTail {
            rangesToTrim.append(newTail..<oldTail)
        }
        trimHiddenMessages(in: rangesToTrim)
        visibleHead = clampedHead
        visibleTail = normalizedTail
    }

    private func trimHiddenMessages(in ranges: [Range<Int>]) {
        guard !ranges.isEmpty else { return }
        var updatedMessages = messages
        var didChangeMessages = false
        var leftWindow: [String] = []
        for range in ranges {
            for index in range {
                leftWindow.append(updatedMessages[index].stableId)
                if !keepsHiddenToolOutput, case .toolCall(var tc) = updatedMessages[index],
                   tc.status != "in_progress", tc.status != "pending" {
                    let revision = tc.contentRevision
                    tc.truncateForOffWindow()
                    if tc.contentRevision != revision {
                        updatedMessages[index] = .toolCall(tc)
                        didChangeMessages = true
                    }
                }
            }
        }
        if didChangeMessages {
            pendingMessagesMutation = .planNeutral
            messages = updatedMessages
        }
        rowsLeftWindow.send(leftWindow)
    }

    public init() {}
}
