import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasACP

/// One native subagent (child ACP session) owned by a parent session.
///
/// Deliberately much smaller than `ACPTranscript`: a child transcript is
/// never the scroll root, is not forkable, and is not backfilled in
/// windows, so none of the replay-dedup, anchor or window machinery
/// applies. What it does share with the parent is tool-call projection —
/// that goes through `ACPSession.makeToolCall` / `applyToolCallUpdate` so
/// a child's cards can never render differently from the parent's.
///
/// Observable in its own right so an expanded child row re-renders on its
/// own streaming chunks without invalidating the parent's message list.
@MainActor
public final class ACPSubagentRun: ChangeTracking, Identifiable {
    nonisolated(unsafe) public let willChange = ChangeSignal<Void>()
    nonisolated public let subagentSessionId: String
    public nonisolated var id: String { subagentSessionId }

    /// Seq space reserved below a persisted row's own seq for a run of
    /// consecutive missing PREFIX rows recovered ahead of it — see
    /// `insertRecovered`. Far larger than any realistic number of rows a
    /// single crash window could have dropped.
    private static let prefixRecoverySeqReserve: Int64 = 1_000_000

    @Tracked public private(set) var name: String?
    @Tracked public private(set) var task: String?
    @Tracked public private(set) var state: ACPSubagentState
    @Tracked public private(set) var capabilities: ACPSubagentCapabilities
    /// Diagnostic text from the most recent failure, when the agent
    /// provided one (OpenCode's status notification; the standard
    /// `subagent_state_update` carries none). Sticky across further
    /// updates that don't themselves carry a new error, so the reason a
    /// row failed survives whatever housekeeping update lands after it.
    @Tracked public private(set) var lastError: String?
    /// The child's own latest config snapshot, replaced whole. Never the
    /// parent's: a child's options must not leak into the parent session's
    /// chips or persisted values, nor be inferred from them.
    @Tracked public private(set) var configOptions: [ACPConfigOption] = []
    /// The child's own working directory; nil means it inherits the parent's.
    @Tracked public private(set) var cwd: String? = nil
    @Tracked public private(set) var additionalDirectories: [String] = []
    /// Whether `configOptions` / the directories were observed live on the
    /// current connection. Restored, replayed and pre-disconnect values are
    /// historical. Never persisted.
    @Tracked public private(set) var isConfigConfirmed = false
    @Tracked public private(set) var areDirectoriesConfirmed = false
    /// Delegation messages this child sent or received, each joined from
    /// both of its views as they arrive. See `ACPSession.recordDelegationLink`.
    @Tracked public private(set) var delegationLinks: [ACPDelegationLink] = []
    /// The child's own transcript, in arrival order.
    @Tracked public private(set) var messages: [ACPMessage] = []

    /// Index of the row most recently touched by a LIVE (non-replayed)
    /// `apply(_:at:)`, excluding `.plan`. Mirrors
    /// `ACPTranscript.lastContentTouchIndex` — see its doc comment for why
    /// this is not always the trailing row, and why `ACPNarrationLiveness`
    /// reads it directly instead of scanning from the tail.
    public private(set) var lastContentTouchIndex: Int?

    /// Set the first time a terminal state lands, so the row can show how
    /// long the child ran without re-deriving it from message timestamps.
    public private(set) var startedAt: Date
    public private(set) var finishedAt: Date?

    /// Ids of messages this child sent, so continuation chunks (which name
    /// neither side) extend them even before their first text made a row.
    private var outgoingMessageIds: Set<String> = []
    private var createdAts: [Int] = []
    /// The SQL `seq` for the message at the SAME array position. See
    /// `restore` for why this can't just be the array index.
    private var seqs: [Int64] = []
    private var nextSeq: Int64 = 0
    /// Identities (message id / tool-call id) already reconciled once in
    /// the CURRENT `session/load` replay window. See `applyReplayed`.
    private var replayTouchedIdentities: Set<ReplayIdentity> = []
    private enum ReplayIdentity: Hashable {
        case text(StreamKind, String)
    }
    /// The identified prompt row CURRENTLY open for replay continuation
    /// (further blocks of the SAME message), if any — mirrors
    /// `legacyOpenRun`/`legacyOpenUserRun` for id-less rows, except keyed
    /// by the id itself rather than "trailing row of this kind", since two
    /// DIFFERENT turns can reuse the same `messageId` and must not collapse
    /// into the same row just because the id matches. Closed by
    /// `closeLegacyRuns` whenever anything else (a different id, an id-less
    /// prompt, a tool call, a text chunk) closes the turn boundary.
    private var openIdentifiedUserRun: (messageId: String, index: Int)?
    /// How many separate turns reusing the SAME `messageId` have been
    /// STARTED so far this replay window — indexes into that id's own
    /// chronological list of existing rows (`identifiedUserCandidates`)
    /// when a NEW (non-continuation) turn needs a target, exactly like
    /// `legacyRunOrdinal` does for id-less rows.
    private var replayIdentifiedUserOrdinal: [String: Int] = [:]
    /// Array position replay reconciliation has reached, in chronological
    /// order — a row recovered because it's genuinely missing (never
    /// reached storage) is INSERTED here rather than appended, so it lands
    /// in its correct position relative to rows on either side instead of
    /// always at the tail, and gets a `seq` between its new neighbours
    /// instead of always the highest unused one. Advanced past whichever
    /// row every reconciled update (matched OR recovered) resolves to.
    private var replayCursor = 0
    /// The `.plan` row each `plan_update` checklist id owns, as in
    /// `ACPSession`. Runtime only: rebuilt from replayed `plan_update`s.
    private var checklistRowIds: [String: UUID] = [:]
    /// Array index of the id-less run of each kind CURRENTLY open for
    /// replay, if any — id-less rows have no identity beyond "the trailing
    /// row of this kind" (mirroring `legacyTrailingIndex`), so a SECOND
    /// historical run of the same kind needs its own explicit open/closed
    /// tracking rather than reusing that trailing search, which would
    /// always find the array's overall newest row regardless of which
    /// chronological run is actually being replayed.
    private var legacyOpenRun: [StreamKind: Int] = [:]
    /// How many separate id-less runs of each kind have been STARTED so
    /// far this window — indexes into that kind's own chronological list
    /// of existing id-less rows when a NEW run needs a target.
    private var legacyRunOrdinal: [StreamKind: Int] = [:]
    /// Companions to `legacyOpenRun`/`legacyRunOrdinal` for id-less user
    /// prompts, which aren't keyed by `StreamKind`.
    private var legacyOpenUserRun: Int?
    private var legacyUserRunOrdinal = 0
    /// Array positions `insertRecovered` inserted THIS replay window,
    /// shifted on every later insertion exactly like `legacyOpenRun` is.
    /// `legacyTextCandidates`/`legacyUserCandidates` exclude these: without
    /// it, a row recovered here — itself id-less — would be picked up by
    /// their own next re-scan and silently added to the still-unconsumed
    /// candidate list, shifting every later ordinal off by one and letting
    /// a legitimate, already-correct row be mistaken for an earlier one.
    private var legacyRecoveredIndices: Set<Int> = []

    public init(
        subagentSessionId: String,
        name: String? = nil,
        task: String? = nil,
        state: ACPSubagentState = .running,
        capabilities: ACPSubagentCapabilities = .init(),
        lastError: String? = nil,
        startedAt: Date = Date()
    ) {
        self.subagentSessionId = subagentSessionId
        self.name = name
        self.task = task
        self.state = state
        self.capabilities = capabilities
        self.lastError = lastError
        self.startedAt = startedAt
    }

    /// Title shown on the collapsed row.
    public var displayName: String {
        if let name, !name.isEmpty { return name }
        return "Subagent"
    }

    public var isRunning: Bool { !state.isTerminal }

    /// Merges a (possibly repeated) spawn announcement. OpenCode has no
    /// explicit spawn message, so Alas synthesizes one for every child
    /// notification — this must therefore be idempotent, and must never
    /// resurrect a child that already reported a terminal state.
    ///
    /// Directory patches follow the same observation rule as
    /// `observe(config:live:)`: a replayed (`live: false`) patch never
    /// overrides directories this connection already reported.
    public func merge(spawn: ACPSubagentSpawn, live: Bool = true) {
        mergeDirectories(from: spawn, live: live)
        if let incoming = spawn.name, !incoming.isEmpty, incoming != name {
            name = incoming
        } else if spawn.clearsName, name != nil {
            name = nil
        }
        if let incoming = spawn.task, !incoming.isEmpty, incoming != task {
            task = incoming
        } else if spawn.clearsTask, task != nil {
            task = nil
        }
        if spawn.replacesCapabilities || spawn.capabilities != .init(), spawn.capabilities != capabilities {
            capabilities = spawn.capabilities
        }
    }

    /// Absent members keep the current value, `null` (`clearsCwd`, or an
    /// empty replacing list) returns to inheriting the parent's, and a value
    /// replaces.
    private func mergeDirectories(from spawn: ACPSubagentSpawn, live: Bool) {
        let patchesCwd = spawn.cwd != nil || spawn.clearsCwd
        let patchesDirectories = spawn.replacesAdditionalDirectories || !spawn.additionalDirectories.isEmpty
        guard patchesCwd || patchesDirectories else { return }
        if !live && areDirectoriesConfirmed { return }
        if patchesCwd {
            let incoming = spawn.clearsCwd ? nil : spawn.cwd
            if incoming != cwd { cwd = incoming }
        }
        if patchesDirectories, spawn.additionalDirectories != additionalDirectories {
            additionalDirectories = spawn.additionalDirectories
        }
        if areDirectoriesConfirmed != live { areDirectoriesConfirmed = live }
    }

    /// Records the child's own config snapshot. A replayed snapshot is older
    /// than anything this connection reported, so it never replaces a
    /// confirmed one.
    public func observe(config options: [ACPConfigOption], live: Bool) {
        if !live && isConfigConfirmed { return }
        if options != configOptions { configOptions = options }
        if isConfigConfirmed != live { isConfigConfirmed = live }
    }

    /// Records one view of a delegation message, merging it into what the
    /// other view already told. Returns whether anything changed.
    @discardableResult
    public func record(_ link: ACPDelegationLink) -> Bool {
        guard let index = delegationLinks.firstIndex(where: { $0.messageId == link.messageId }) else {
            delegationLinks.append(link)
            return true
        }
        var merged = delegationLinks[index]
        merged.merge(link)
        guard merged != delegationLinks[index] else { return false }
        delegationLinks[index] = merged
        return true
    }

    /// Demotes every observation to history: the connection that reported
    /// it is gone, or a `session/load` replay is about to resend it.
    public func markObservationsHistorical() {
        if isConfigConfirmed { isConfigConfirmed = false }
        if areDirectoriesConfirmed { areDirectoriesConfirmed = false }
    }

    /// Adopts the facts persisted on the parent row. Used when a session is
    /// re-hydrated (open, or a read-only mirror's refresh) so an existing
    /// run keeps its identity — and therefore the row's expanded state —
    /// instead of being replaced wholesale.
    public func adopt(_ descriptor: ACPSubagentRowDescriptor, startedAt: Date?, finishedAt: Date? = nil) {
        if name != descriptor.name { name = descriptor.name }
        if task != descriptor.task { task = descriptor.task }
        if state != descriptor.state { state = descriptor.state }
        if capabilities != descriptor.capabilities { capabilities = descriptor.capabilities }
        if lastError != descriptor.lastError { lastError = descriptor.lastError }
        if configOptions != descriptor.configOptions { configOptions = descriptor.configOptions }
        if cwd != descriptor.cwd { cwd = descriptor.cwd }
        if additionalDirectories != descriptor.additionalDirectories {
            additionalDirectories = descriptor.additionalDirectories
        }
        if delegationLinks != descriptor.links { delegationLinks = descriptor.links }
        // Persisted facts are history, whichever connection reported them.
        markObservationsHistorical()
        if let startedAt { self.startedAt = startedAt }
        // Mirrors `apply(state:)`: only a terminal child has a finish time.
        if !descriptor.state.isTerminal {
            self.finishedAt = nil
        } else if let finishedAt {
            self.finishedAt = finishedAt
        }
    }

    public func apply(
        state newState: ACPSubagentState, error: String? = nil, at timestamp: Date = Date(),
        replaying: Bool = false
    ) {
        // Captured ahead of the unchanged-state guard: OpenCode can resend
        // the SAME terminal state with diagnostic text a later notification
        // didn't carry, and a non-empty error is never worth discarding.
        if let error, !error.isEmpty { lastError = error }
        // `session/load` resends a child's full lifecycle history — a
        // child already restored as terminal must not be regressed to an
        // earlier nonterminal frame, or a later replayed terminal frame
        // would then overwrite its persisted `finishedAt` with the
        // reattach time, inflating the displayed duration on every reattach.
        // `.disconnected` is excluded: unlike completed/failed/cancelled,
        // it is never an outcome the agent reports as final — it is what
        // `markSubagentsDisconnected` synthesizes locally when Alas loses
        // the connection and genuinely does not know what happened to the
        // child. Treating it as equally authoritative would let a lost
        // connection permanently strand a still-running child's row;
        // replay reporting the child's real (non-terminal) status is
        // strictly more informed and should win.
        // `.unconfirmed` is excluded for the same reason: it claims nothing.
        if replaying, state.isTerminal, state != .disconnected, state != .unconfirmed,
           !newState.isTerminal { return }
        guard state != newState else { return }
        // A reusable child starting new work (a revised-form resume) leaves
        // its previous failure behind: each state is a whole snapshot, so a
        // later failure without text must not show the old reason.
        if state.isTerminal, !newState.isTerminal { lastError = error.flatMap { $0.isEmpty ? nil : $0 } }
        state = newState
        // Nothing finished for an unconfirmed child, so it has no finish time.
        if newState.isTerminal, newState != .unconfirmed {
            finishedAt = timestamp
        } else {
            finishedAt = nil
        }
    }

    /// Applies one child-scoped `session/update`, returning the indices of
    /// the child transcript rows it touched so the caller can persist
    /// exactly those. Also updates `lastContentTouchIndex` — see its doc
    /// comment for why `.plan` is excluded.
    @discardableResult
    public func apply(_ update: ACPSessionUpdate, at timestamp: Date = Date()) -> Set<Int> {
        let touched = applyLiveUpdate(update, at: timestamp)
        let contentTouches = touched.filter { i in
            guard messages.indices.contains(i) else { return false }
            switch messages[i] {
            case .plan, .planDocument, .failureIncident: return false
            default: return true
            }
        }
        if let latest = contentTouches.max() {
            lastContentTouchIndex = latest
        }
        return touched
    }

    private func applyLiveUpdate(_ update: ACPSessionUpdate, at timestamp: Date) -> Set<Int> {
        switch update {
        case .agentMessageChunk(let chunk):
            return appendStreaming(
                text: Self.text(of: chunk.content),
                kind: .agent,
                messageId: chunk.messageId,
                phase: chunk.phase,
                metadata: chunk.metadata,
                at: timestamp)
        case .agentThoughtChunk(let chunk):
            return appendStreaming(
                text: Self.text(of: chunk.content),
                kind: .thought,
                messageId: chunk.messageId,
                phase: chunk.phase,
                metadata: chunk.metadata,
                at: timestamp)
        case .userMessageChunk(let chunk):
            // The task handed to the child. Rendered so the reader can see
            // what it was actually asked, not just the spawn's summary.
            //
            // A prompt arrives as one update per content block, so blocks
            // sharing a `messageId` extend one bubble rather than opening
            // a new one each time, and an image or resource block carries
            // its attachment instead of vanishing as empty text.
            if let directed = chunk.directed, let messageId = chunk.messageId {
                return applyDirectedMessage(chunk, messageId: messageId, directed: directed, replaying: false, at: timestamp)
            }
            let text = Self.text(of: chunk.content)
            let attachments = Self.attachments(of: chunk.content)
            guard !text.isEmpty || !attachments.isEmpty else { return [] }
            if let messageId = chunk.messageId {
                if let index = userIndex(messageId: messageId),
                   case .user(let id, _, let existingText, let existingAttachments, let source, _) = messages[index] {
                    messages[index] = .user(
                        id: id,
                        messageId: messageId,
                        text: existingText + ACPSession.streamingSeparator(between: existingText, and: text) + text,
                        attachments: existingAttachments + attachments.filter {
                            !existingAttachments.contains($0)
                        },
                        delegatedSource: source)
                    return [index]
                }
                return [append(.user(
                    id: UUID(), messageId: messageId, text: text, attachments: attachments), at: timestamp)]
            }
            // No messageId to key off, but a prompt without one still
            // arrives as one update per content block (text then an
            // image, say) — mirror the identified branch above and the
            // replay path's `legacyOpenUserRun` by extending the trailing
            // open id-less row instead of fragmenting each block into its
            // own bubble.
            if let index = legacyTrailingUserIndex(),
               case .user(let id, _, let existingText, let existingAttachments, let source, _) = messages[index] {
                messages[index] = .user(
                    id: id,
                    messageId: nil,
                    text: existingText + ACPSession.streamingSeparator(between: existingText, and: text) + text,
                    attachments: existingAttachments + attachments.filter {
                        !existingAttachments.contains($0)
                    },
                    delegatedSource: source)
                return [index]
            }
            return [append(.user(
                id: UUID(), messageId: nil, text: text, attachments: attachments), at: timestamp)]
        case .toolCall(let payload):
            // Normally the first event for this id, so appending
            // unconditionally would usually be safe — except a permission
            // request for this same id already materialized a placeholder
            // row (see `ACPSubagentRun.mergePermissionDecision`) before
            // this "creation" event arrived. Merge into that row instead
            // of duplicating it, mirroring the parent transcript's own
            // `.toolCall` case.
            if let index = toolCallIndex(id: payload.toolCallId), case .toolCall(var tc) = messages[index] {
                ACPSession.applyToolCallPayloadFields(payload, to: &tc)
                if tc.status == "in_progress", tc.executionStartedAt == nil {
                    tc.executionStartedAt = timestamp
                }
                messages[index] = .toolCall(tc)
                return [index]
            }
            return [append(
                .toolCall(ACPSession.makeToolCall(from: payload, at: timestamp)),
                at: timestamp)]
        case .toolCallUpdate(let update):
            guard let index = toolCallIndex(id: update.toolCallId),
                  case .toolCall(var tc) = messages[index] else { return [] }
            ACPSession.applyToolCallUpdate(update, to: &tc, at: timestamp)
            messages[index] = .toolCall(tc)
            return [index]
        case .plan(let entries):
            return applyChecklist(entries, at: timestamp)
        case .planUpdate(let plan):
            // A checklist replaces the id's document, as in the parent transcript.
            if case .items(let entries) = plan.content {
                let touched = applyChecklist(entries, planId: plan.planId, at: timestamp)
                return touched.union(hidePlanDocuments(planId: plan.planId))
            }
            // The same placement as the parent transcript's own plan documents.
            let placement = ACPPlanDocumentPlacement.decide(
                planId: plan.planId, existing: planDocumentIndex(planId: plan.planId), latestUserIndex: lastUserIndex())
            let current: ACPPlanDocument? = if case .replace(let index) = placement,
                                               case .planDocument(_, let document) = messages[index] {
                document
            } else {
                nil
            }
            guard let document = ACPPlanDocument.updated(current, planId: plan.planId, content: plan.content) else {
                return []
            }
            let cleared = dropChecklist(planId: plan.planId)
            switch placement {
            case .replace(let index): return cleared.union(replacePlanDocument(at: index, with: document))
            case .append: return cleared.union([append(.planDocument(id: UUID(), document), at: timestamp)])
            }
        case .planRemoved(let planId):
            return hidePlanDocuments(planId: planId).union(clearChecklist(planId: planId))
        case .sessionConfigOptionsUpdate:
            // An observation, not a row: `ACPSession.applySubagentSessionFacts`
            // records it, knowing whether it is live or replayed.
            return []
        case .availableModelsUpdate, .currentModeUpdate, .currentModelUpdate,
             .availableCommandsUpdate, .usageUpdate,
             .sessionInfoUpdate, .compactionUpdate, .compactionSummaryChunk,
             .notice, .subagentSpawned, .subagentStateUpdate, .asyncTask, .cursorUpdate, .cursorCleared, .unknown:
            // Session-level state of a child session has no UI of its own:
            // the child has no composer, model picker, context ring or
            // notice banner.
            return []
        }
    }

    /// Reconciles one child-scoped `session/update` received while
    /// `session/load` replay is suppressed.
    ///
    /// Persistence of child rows is NOT batched/debounced the way the
    /// parent's streamed text is (see `ACPSessionRunner.applySubagentUpdate`),
    /// but it is still asynchronous — a queued write can be in flight when
    /// the app quits. `session/load` then replays the agent's own history,
    /// which is authoritative and complete for every row it names. Simply
    /// dropping that replay (the pre-existing behaviour) is right for the
    /// common case — nothing was lost, the write landed — but silently
    /// loses content in the crash-before-flush case.
    ///
    /// So the FIRST replayed touch of an existing row resets it (discarding
    /// whatever hydration produced for that specific row only), then
    /// reconciliation reuses the ordinary live-merge path to rebuild it
    /// from what replay actually sends. A row that already matched ends up
    /// identical; a row that lost content is recovered; a row hydration
    /// never had at all (an entirely missing message) is created exactly
    /// as the live path would. A SECOND replayed touch of the same
    /// identity extends the just-rebuilt row rather than resetting again.
    ///
    /// A `.toolCall` payload during replay is upserted by id (replacing an
    /// existing row, creating a missing one) — naturally idempotent however
    /// many times the same id is replayed. `.toolCallUpdate` and `.plan`
    /// look their target up by id/kind at any position already, so they
    /// fall straight through to `apply(_:at:)`.
    @discardableResult
    public func applyReplayed(_ update: ACPSessionUpdate, at timestamp: Date = Date()) -> Set<Int> {
        switch update {
        case .agentMessageChunk(let chunk):
            return applyReplayedTextChunk(chunk, kind: .agent, at: timestamp)
        case .agentThoughtChunk(let chunk):
            return applyReplayedTextChunk(chunk, kind: .thought, at: timestamp)
        case .userMessageChunk(let chunk):
            return applyReplayedUserChunk(chunk, at: timestamp)
        case .toolCall(let payload):
            closeLegacyRuns()
            if let index = toolCallIndex(id: payload.toolCallId), case .toolCall(let existing) = messages[index] {
                var fresh = ACPSession.makeToolCall(from: payload, at: timestamp)
                // `makeToolCall` derives timing from THIS payload alone
                // (in-progress starts now, otherwise nothing), which is
                // right for a first announcement but wrong for a replayed
                // one: keep whatever the restored row already recorded,
                // falling back to the fresh value only for a row that had
                // none — the "never reached storage" recovery case.
                fresh.executionStartedAt = existing.executionStartedAt ?? fresh.executionStartedAt
                fresh.executionFinishedAt = existing.executionFinishedAt ?? fresh.executionFinishedAt
                // A replayed payload without a patch knows nothing about the
                // stored diffs, written or proposed; keep them.
                if fresh.diffs.isEmpty { fresh.diffs = existing.diffs }
                messages[index] = .toolCall(fresh)
                replayCursor = max(replayCursor, index + 1)
                return [index]
            }
            let index = insertRecovered(
                .toolCall(ACPSession.makeToolCall(from: payload, at: timestamp)), at: timestamp)
            return [index]
        case .plan(let entries):
            return applyReplayedPlan(entries, at: timestamp)
        case .planUpdate(let plan):
            if case .items(let entries) = plan.content {
                // Hidden after the plan lands: a recovered row shifts indices.
                let touched = applyReplayedPlan(entries, planId: plan.planId, at: timestamp)
                return touched.union(hidePlanDocuments(planId: plan.planId))
            }
            guard ACPSession.isPlanContentUpdate(update) else { return [] }
            // A plan row closes the prompt run before it, as in `applyReplayedPlan`.
            legacyOpenUserRun = nil
            openIdentifiedUserRun = nil
            // Like the parent's replay: a plan document is rewritten by id
            // wherever it is, and a miss adds nothing (sessions saved before
            // `plan` was declared hold the agent's message fallback instead).
            guard let index = planDocumentIndex(planId: plan.planId, replayingAt: replayCursor),
                  case .planDocument(_, let current) = messages[index],
                  let document = ACPPlanDocument.updated(current, planId: plan.planId, content: plan.content)
            else { return [] }
            replayCursor = max(replayCursor, index + 1)
            // Unlike the parent, child replay rewrites checklists, so a later
            // snapshot refills whatever this or a removal empties.
            return replacePlanDocument(at: index, with: document).union(dropChecklist(planId: plan.planId))
        case .planRemoved(let planId):
            return hidePlanDocuments(planId: planId).union(clearChecklist(planId: planId))
        case .toolCallUpdate:
            // `.toolCallUpdate`'s own live handling already looks its
            // target up by id at any position, so it needs no bespoke
            // replay variant — but unlike `.toolCall`/`.plan` above, it
            // must still advance the cursor past whatever row it touched.
            // A child tool call materialized ONLY via a permission
            // snapshot (see `mergePermissionDecision`) can receive its
            // very first `.toolCallUpdate` with no preceding `.toolCall`
            // at all; without this, the cursor stays behind that row, and
            // a later id-less prompt/text candidate at or before it is
            // wrongly treated as still missing and duplicated.
            let dirty = apply(update, at: timestamp)
            if let index = dirty.first {
                replayCursor = max(replayCursor, index + 1)
            }
            return dirty
        default:
            return apply(update, at: timestamp)
        }
    }

    /// Called once per `session/load` replay window so state left over
    /// from an EARLIER window (this run outliving more than one reattach)
    /// doesn't suppress a reset — or misplace an insertion — it should get
    /// in this one.
    public func beginReplayReconciliation() {
        replayTouchedIdentities.removeAll()
        openIdentifiedUserRun = nil
        replayIdentifiedUserOrdinal.removeAll()
        replayCursor = 0
        legacyOpenRun.removeAll()
        legacyRunOrdinal.removeAll()
        legacyOpenUserRun = nil
        legacyUserRunOrdinal = 0
        legacyRecoveredIndices.removeAll()
    }

    public func endReplayReconciliation() {
        beginReplayReconciliation()
    }

    /// Restores a persisted child transcript. Replaces whatever is in
    /// memory, so hydration is idempotent across repeated loads.
    ///
    /// `seqs` defaults to array position for callers that never persist
    /// (tests constructing a run directly). Production hydration always
    /// passes the ACTUAL stored `seq` values: persistence can leave gaps —
    /// one write in a sequence fails while a later one succeeds — and this
    /// array can therefore be non-contiguous even though `messages` itself
    /// is a dense, compacted list.
    public func restore(
        messages restored: [ACPMessage],
        createdAts timestamps: [Date],
        seqs storedSeqs: [Int64]? = nil
    ) {
        messages = restored
        createdAts = timestamps.map { Int($0.timeIntervalSince1970) }
        seqs = storedSeqs ?? Array(0..<Int64(restored.count))
        nextSeq = (seqs.max() ?? -1) + 1
        if let first = timestamps.first { startedAt = min(startedAt, first) }
        // An index into the OLD array is meaningless once the whole array
        // is swapped out from under it — see `ACPTranscript.replaceMessages`.
        lastContentTouchIndex = nil
    }

    public func createdAt(at index: Int) -> Date {
        guard index >= 0, index < createdAts.count else { return startedAt }
        return Date(timeIntervalSince1970: TimeInterval(createdAts[index]))
    }

    /// The SQL `seq` the row at `index` is stored under (or should be
    /// stored under, for a row appended since the last restore). NOT the
    /// same as `index` once persistence has left a gap — see `restore`.
    public func seq(at index: Int) -> Int64 {
        guard index >= 0, index < seqs.count else { return Int64(index) }
        return seqs[index]
    }

    /// This child's tool-call row `id`, if it has one.
    public func toolCall(id: String) -> ACPMessage.ToolCall? {
        guard let index = toolCallIndex(id: id), case .toolCall(let toolCall) = messages[index] else { return nil }
        return toolCall
    }

    /// Merges a `session/request_permission` decision into this child's own
    /// transcript, mirroring `ACPSession.mergePermissionDecision` — the
    /// request named THIS child's session id, so its resulting row belongs
    /// here, not in the parent: routing it to the parent instead produces a
    /// duplicate row if a `.toolCall` creation event later arrives (which
    /// IS correctly routed to the child by session id), or an orphaned
    /// child update that finds no matching row at all if only a
    /// `.toolCallUpdate` follows.
    @discardableResult
    public func mergePermissionDecision(
        toolCall: ACPPermissionToolCall, facts: AnyCodable?, wasCancelled: Bool, at timestamp: Date = Date()
    ) -> Int {
        if let index = toolCallIndex(id: toolCall.toolCallId), case .toolCall(var tc) = messages[index] {
            if let facts { tc.metadata = ACPSession.mergeMetadata(tc.metadata, facts) }
            ACPSession.mergeProposedDiffs(from: toolCall.content, into: &tc)
            if wasCancelled, tc.status == "pending" || tc.status == "in_progress" {
                tc.status = "canceled"
                if tc.executionStartedAt != nil, tc.executionFinishedAt == nil {
                    tc.executionFinishedAt = timestamp
                }
            }
            messages[index] = .toolCall(tc)
            return index
        }
        let status = wasCancelled ? "canceled" : (toolCall.status ?? "pending")
        let payload = ACPToolCallPayload(
            toolCallId: toolCall.toolCallId,
            title: toolCall.title ?? toolCall.toolCallId,
            kind: toolCall.kind,
            status: status,
            content: toolCall.content,
            locations: toolCall.locations,
            rawInput: toolCall.rawInput,
            rawOutput: toolCall.rawOutput,
            metadata: toolCall.metadata,
            name: toolCall.name)
        var fresh = ACPSession.makeToolCall(from: payload, at: timestamp)
        // `makeToolCall` read the same patches as written changes; they are
        // only proposed.
        fresh.diffs = ACPToolCallDiff.diffs(in: toolCall.content ?? [], source: .permissionRequest)
        if let facts {
            fresh.metadata = toolCall.metadata.map { ACPSession.mergeMetadata($0, facts) } ?? facts
        }
        return append(.toolCall(fresh), at: timestamp)
    }

    // MARK: - Private

    private enum StreamKind: Hashable {
        case agent
        case thought
    }

    private func appendStreaming(
        text: String,
        kind: StreamKind,
        messageId: String?,
        phase: ACPMessagePhase?,
        metadata: AnyCodable?,
        at timestamp: Date
    ) -> Set<Int> {
        guard !text.isEmpty else { return [] }
        if let index = trailingIndex(of: kind, messageId: messageId) {
            switch messages[index] {
            case .agent(_, _, let buffer), .thought(_, _, let buffer):
                buffer.append(ACPSession.streamingSeparator(between: buffer.value, and: text) + text)
                buffer.adopt(phase: phase, metadata: metadata)
                return [index]
            default:
                break
            }
        }
        let buffer = StreamingText(text, phase: phase, metadata: metadata)
        let message: ACPMessage = switch kind {
        case .agent: .agent(id: UUID(), messageId: messageId, buffer)
        case .thought: .thought(id: UUID(), messageId: messageId, buffer)
        }
        return [append(message, at: timestamp)]
    }

    /// The row a chunk extends.
    ///
    /// With a `messageId` the whole child transcript is searched for that
    /// id, exactly as the parent transcript's message-id index does:
    /// agents interleave ids (a commentary stream resuming after a final
    /// answer chunk, say), so stopping at the newest non-matching row
    /// would split one logical message across several rows.
    ///
    /// Without one there is no identity to match on, so the chunk extends
    /// the trailing row of its kind — and only while nothing has closed
    /// the run, since a tool call or a new prompt starts a fresh bubble.
    private func trailingIndex(of kind: StreamKind, messageId: String?) -> Int? {
        guard let messageId else { return legacyTrailingIndex(of: kind) }
        for index in stride(from: messages.count - 1, through: 0, by: -1) {
            switch messages[index] {
            case .agent(_, let id, _) where kind == .agent && id == messageId:
                return index
            case .thought(_, let id, _) where kind == .thought && id == messageId:
                return index
            default:
                continue
            }
        }
        return nil
    }

    /// The child's prompt bubble carrying `messageId`, if it is still the
    /// open one. Bounded to the LAST row overall (not merely the newest
    /// `.user` row) — a live turn is closed by ANY agent or tool-call
    /// output that follows it, so a later prompt reusing the same id must
    /// not skip past that intervening content and reopen the earlier
    /// bubble, concatenating both turns' text into one row.
    private func userIndex(messageId: String) -> Int? {
        guard case .user(_, let id, _, _, _, _) = messages.last, id == messageId else { return nil }
        return messages.count - 1
    }

    /// Replay of an agent/thought chunk. NOT delegated to `apply(_:at:)`
    /// for either its identified or id-less shape:
    ///
    /// - Identified, the first replayed touch of a row that already exists
    ///   resets it (discarding whatever hydration produced for that
    ///   specific row only) so accumulation rebuilds it purely from what
    ///   replay sends; a genuinely missing row is INSERTED at the current
    ///   replay position rather than appended, so it lands between its
    ///   chronological neighbours instead of always at the tail.
    /// - Id-less rows have no identity beyond "the trailing row of this
    ///   kind" (`legacyTrailingIndex`), which always finds the array's
    ///   OVERALL newest matching row — fine for a single run, wrong for a
    ///   SECOND historical run replayed after a boundary (a tool call, a
    ///   prompt, the other text kind) has closed the first one, since that
    ///   boundary sits AFTER both runs in the array. `legacyOpenRun` tracks
    ///   which row is currently being extended instead, closed by
    ///   `closeLegacyRuns` on every boundary-shaped update; a NEW run picks
    ///   the next unreconciled historical row from `legacyTextCandidates`,
    ///   in chronological order, or inserts a fresh one if none remain.
    private func applyReplayedTextChunk(
        _ chunk: ACPTextChunk, kind: StreamKind, at timestamp: Date
    ) -> Set<Int> {
        let text = Self.text(of: chunk.content)
        guard !text.isEmpty else { return [] }
        closeLegacyRuns(keepingTextRun: kind)
        if let messageId = chunk.messageId {
            let isFirstTouch = replayTouchedIdentities.insert(.text(kind, messageId)).inserted
            if let index = trailingIndex(of: kind, messageId: messageId) {
                if isFirstTouch { resetTextRow(at: index, kind: kind, messageId: messageId) }
                appendToTextRow(at: index, kind: kind, text: text, phase: chunk.phase, metadata: chunk.metadata)
                replayCursor = max(replayCursor, index + 1)
                return [index]
            }
            let index = insertRecovered(
                Self.makeTextMessage(
                    kind: kind, messageId: messageId, text: text,
                    phase: chunk.phase, metadata: chunk.metadata),
                at: timestamp)
            return [index]
        }
        if let openIndex = legacyOpenRun[kind], openIndex < messages.count {
            appendToTextRow(at: openIndex, kind: kind, text: text, phase: chunk.phase, metadata: chunk.metadata)
            replayCursor = max(replayCursor, openIndex + 1)
            return [openIndex]
        }
        let candidates = legacyTextCandidates(of: kind)
        let ordinal = legacyRunOrdinal[kind, default: 0]
        // A candidate strictly AHEAD of the replay cursor belongs to a
        // LATER chronological run than the one being reconciled right
        // now — consuming it here would reset a row that's already
        // correct, and leave THIS touch's actual row (never persisted)
        // unrecovered. Only consume a candidate at or behind the cursor;
        // otherwise insert, and leave the ordinal untouched so the
        // candidate stays available for the touch it actually belongs to.
        if ordinal < candidates.count, candidates[ordinal] <= replayCursor {
            legacyRunOrdinal[kind] = ordinal + 1
            let index = candidates[ordinal]
            resetTextRow(at: index, kind: kind, messageId: nil)
            appendToTextRow(at: index, kind: kind, text: text, phase: chunk.phase, metadata: chunk.metadata)
            legacyOpenRun[kind] = index
            replayCursor = max(replayCursor, index + 1)
            return [index]
        }
        let index = insertRecovered(
            Self.makeTextMessage(kind: kind, messageId: nil, text: text, phase: chunk.phase, metadata: chunk.metadata),
            at: timestamp)
        legacyOpenRun[kind] = index
        return [index]
    }

    private func resetTextRow(at index: Int, kind: StreamKind, messageId: String?) {
        switch (kind, messages[index]) {
        case (.agent, .agent(let id, _, _)):
            messages[index] = .agent(id: id, messageId: messageId, StreamingText())
        case (.thought, .thought(let id, _, _)):
            messages[index] = .thought(id: id, messageId: messageId, StreamingText())
        default:
            break
        }
    }

    private func appendToTextRow(
        at index: Int, kind: StreamKind, text: String, phase: ACPMessagePhase?, metadata: AnyCodable?
    ) {
        switch (kind, messages[index]) {
        case (.agent, .agent(_, _, let buffer)), (.thought, .thought(_, _, let buffer)):
            buffer.append(ACPSession.streamingSeparator(between: buffer.value, and: text) + text)
            buffer.adopt(phase: phase, metadata: metadata)
        default:
            break
        }
    }

    private static func makeTextMessage(
        kind: StreamKind, messageId: String?, text: String, phase: ACPMessagePhase?, metadata: AnyCodable?
    ) -> ACPMessage {
        let buffer = StreamingText(text, phase: phase, metadata: metadata)
        switch kind {
        case .agent: return .agent(id: UUID(), messageId: messageId, buffer)
        case .thought: return .thought(id: UUID(), messageId: messageId, buffer)
        }
    }

    /// Every id-less row of `kind`, in chronological (ascending) order —
    /// the candidate list a NEW id-less replay run picks its target from.
    private func legacyTextCandidates(of kind: StreamKind) -> [Int] {
        messages.indices.filter { index in
            guard !legacyRecoveredIndices.contains(index) else { return false }
            switch (kind, messages[index]) {
            case (.agent, .agent(_, nil, _)): return true
            case (.thought, .thought(_, nil, _)): return true
            default: return false
            }
        }
    }

    /// Replay of a child prompt. An identified prompt uses the SAME
    /// open-run/ordinal tracking id-less rows do (mirroring
    /// `applyReplayedTextChunk`), except keyed by the id itself rather than
    /// "trailing row of this kind": `openIdentifiedUserRun` extends further
    /// blocks of the SAME message, and `identifiedUserCandidates`/
    /// `replayIdentifiedUserOrdinal` pick the NEXT unconsumed occurrence of
    /// that id for a new (non-continuation) turn — a plain backward search
    /// would resolve two DIFFERENT turns reusing the same id to the same
    /// (newest) row every time. Id-less prompts use the equivalent
    /// `legacyOpenUserRun`/`legacyUserRunOrdinal` tracking.
    private func applyReplayedUserChunk(_ chunk: ACPTextChunk, at timestamp: Date) -> Set<Int> {
        if let directed = chunk.directed, let messageId = chunk.messageId {
            return applyDirectedMessage(chunk, messageId: messageId, directed: directed, replaying: true, at: timestamp)
        }
        let text = Self.text(of: chunk.content)
        let attachments = Self.attachments(of: chunk.content)
        guard !text.isEmpty || !attachments.isEmpty else { return [] }
        if let messageId = chunk.messageId {
            closeLegacyRuns(keepingIdentifiedUserRun: messageId)
            if let open = openIdentifiedUserRun, open.messageId == messageId, open.index < messages.count {
                appendToUserRow(at: open.index, messageId: messageId, text: text, attachments: attachments)
                replayCursor = max(replayCursor, open.index + 1)
                return [open.index]
            }
            // Not a continuation of the currently open row (a different,
            // or no, identity was open) — pick the NEXT unconsumed
            // occurrence of this specific id, chronologically, rather than
            // an unconditional backward search for the array's overall
            // newest match. Two turns can reuse the same `messageId`; an
            // unconditional search would resolve BOTH replayed occurrences
            // to the same (newest) row, combining both turns' prompts and
            // leaving the earlier row stale — exactly the bug
            // `legacyUserCandidates`/`legacyUserRunOrdinal` already avoid
            // for id-less rows, mirrored here for a reused id.
            let candidates = identifiedUserCandidates(withId: messageId)
            let ordinal = replayIdentifiedUserOrdinal[messageId, default: 0]
            // See the matching comment in `applyReplayedTextChunk`: a
            // candidate strictly ahead of the cursor belongs to a LATER
            // occurrence of this reused id than the one being reconciled
            // now — only consume one at or behind the cursor, and leave
            // the ordinal alone otherwise so it stays available for the
            // touch it actually belongs to, chronologically.
            if ordinal < candidates.count, candidates[ordinal] <= replayCursor {
                replayIdentifiedUserOrdinal[messageId] = ordinal + 1
                let index = candidates[ordinal]
                if case .user(let id, _, _, _, let source, _) = messages[index] {
                    messages[index] = .user(
                        id: id, messageId: messageId, text: "", attachments: [], delegatedSource: source)
                }
                appendToUserRow(at: index, messageId: messageId, text: text, attachments: attachments)
                openIdentifiedUserRun = (messageId, index)
                replayCursor = max(replayCursor, index + 1)
                return [index]
            }
            let index = insertRecovered(
                .user(id: UUID(), messageId: messageId, text: text, attachments: attachments), at: timestamp)
            openIdentifiedUserRun = (messageId, index)
            return [index]
        }
        closeLegacyRuns(keepingUserRun: true)
        if let openIndex = legacyOpenUserRun, openIndex < messages.count {
            appendToUserRow(at: openIndex, messageId: nil, text: text, attachments: attachments)
            replayCursor = max(replayCursor, openIndex + 1)
            return [openIndex]
        }
        let candidates = legacyUserCandidates()
        let ordinal = legacyUserRunOrdinal
        // See the matching comment in `applyReplayedTextChunk`: a
        // candidate strictly ahead of the cursor belongs to a later turn,
        // not the one being reconciled now — only consume one at or
        // behind the cursor, and leave the ordinal alone otherwise so it
        // stays available for the touch it actually belongs to.
        if ordinal < candidates.count, candidates[ordinal] <= replayCursor {
            legacyUserRunOrdinal += 1
            let index = candidates[ordinal]
            if case .user(let id, _, _, _, let source, _) = messages[index] {
                messages[index] = .user(id: id, messageId: nil, text: "", attachments: [], delegatedSource: source)
            }
            appendToUserRow(at: index, messageId: nil, text: text, attachments: attachments)
            legacyOpenUserRun = index
            replayCursor = max(replayCursor, index + 1)
            return [index]
        }
        let index = insertRecovered(
            .user(id: UUID(), messageId: nil, text: text, attachments: attachments), at: timestamp)
        legacyOpenUserRun = index
        return [index]
    }

    /// A revised-form `session_message` into or out of this child. Its id is
    /// unique (the tool use that sent it), so it addresses its row wherever
    /// that sits, and a whole-content upsert REPLACES the row: the adapter can
    /// resend a message (after a restart, or in `session/load` replay) and
    /// the RFD lets `session_message` rewrite or clear what chunks built.
    ///
    /// A message INTO the child is the task it was handed, a prompt row. One
    /// the child SENT (its handback to the parent, a SendMessage to a
    /// sibling) is the child speaking, an agent row: the root never shows it,
    /// so this row is the only place its text lives.
    private func applyDirectedMessage(
        _ chunk: ACPTextChunk,
        messageId: String,
        directed: ACPDirectedMessage,
        replaying: Bool,
        at timestamp: Date
    ) -> Set<Int> {
        if replaying { closeLegacyRuns() }
        if directed.isOutgoing {
            outgoingMessageIds.insert(messageId)
            return applyOutgoingMessage(chunk, messageId: messageId, directed: directed, replaying: replaying, at: timestamp)
        }
        let text = Self.text(of: chunk.content)
        let attachments = Self.attachments(of: chunk.content)
        let existing = messages.lastIndex { message in
            if case .user(_, let id, _, _, _, _) = message { return id == messageId }
            return false
        }
        // A `session_message_chunk` names neither side, so a continuation of
        // a message this child SENT arrives looking incoming: it extends the
        // agent row its `session_message` made, not a new prompt.
        // A message announced empty has no row yet, so its id is
        // remembered from the announcement.
        if existing == nil,
           outgoingMessageIds.contains(messageId) || trailingIndex(of: .agent, messageId: messageId) != nil {
            return applyOutgoingMessage(chunk, messageId: messageId, directed: directed, replaying: replaying, at: timestamp)
        }
        guard let index = existing,
              case .user(let id, _, let existingText, let existingAttachments, let source, _) = messages[index]
        else {
            guard !text.isEmpty || !attachments.isEmpty else { return [] }
            let row = ACPMessage.user(id: UUID(), messageId: messageId, text: text, attachments: attachments)
            return [replaying ? insertRecovered(row, at: timestamp) : append(row, at: timestamp)]
        }
        if replaying { replayCursor = max(replayCursor, index + 1) }
        if directed.replacesContent {
            guard text != existingText || attachments != existingAttachments else { return [] }
            messages[index] = .user(
                id: id, messageId: messageId, text: text, attachments: attachments, delegatedSource: source)
        } else {
            guard !text.isEmpty || !attachments.isEmpty else { return [] }
            appendToUserRow(at: index, messageId: messageId, text: text, attachments: attachments)
        }
        return [index]
    }

    private func applyOutgoingMessage(
        _ chunk: ACPTextChunk,
        messageId: String,
        directed: ACPDirectedMessage,
        replaying: Bool,
        at timestamp: Date
    ) -> Set<Int> {
        let text = Self.text(of: chunk.content)
        guard let index = trailingIndex(of: .agent, messageId: messageId),
              case .agent(_, _, let buffer) = messages[index]
        else {
            guard !text.isEmpty else { return [] }
            let row = Self.makeTextMessage(
                kind: .agent, messageId: messageId, text: text, phase: chunk.phase, metadata: chunk.metadata)
            return [replaying ? insertRecovered(row, at: timestamp) : append(row, at: timestamp)]
        }
        if replaying { replayCursor = max(replayCursor, index + 1) }
        if directed.replacesContent {
            guard text != buffer.value else { return [] }
            resetTextRow(at: index, kind: .agent, messageId: messageId)
        } else {
            guard !text.isEmpty else { return [] }
        }
        appendToTextRow(at: index, kind: .agent, text: text, phase: chunk.phase, metadata: chunk.metadata)
        return [index]
    }

    private func appendToUserRow(at index: Int, messageId: String?, text: String, attachments: [ACPMessage.Attachment]) {
        guard case .user(let id, _, let existingText, let existingAttachments, let source, _) = messages[index] else {
            return
        }
        messages[index] = .user(
            id: id,
            messageId: messageId,
            text: existingText + ACPSession.streamingSeparator(between: existingText, and: text) + text,
            attachments: existingAttachments + attachments.filter { !existingAttachments.contains($0) },
            delegatedSource: source)
    }

    /// Every `.user` row carrying `messageId`, in chronological (ascending)
    /// order — the candidate list a NEW (non-continuation) replay touch of
    /// that id picks its target from. See `openIdentifiedUserRun`.
    private func identifiedUserCandidates(withId messageId: String) -> [Int] {
        messages.indices.filter { index in
            guard !legacyRecoveredIndices.contains(index) else { return false }
            if case .user(_, let id, _, _, _, _) = messages[index] { return id == messageId }
            return false
        }
    }

    /// Every id-less `.user` row, in chronological (ascending) order.
    private func legacyUserCandidates() -> [Int] {
        messages.indices.filter {
            guard !legacyRecoveredIndices.contains($0) else { return false }
            if case .user(_, nil, _, _, _, _) = messages[$0] { return true }
            return false
        }
    }

    private func lastPlanIndex() -> Int? {
        messages.lastIndex {
            if case .plan = $0 { return true }
            return false
        }
    }

    /// A checklist overwrites the current turn's checklist in place (one
    /// after the latest prompt), mirroring `ACPTranscript.currentPlanMessageIndex`;
    /// otherwise a second turn's checklist would overwrite the first turn's.
    /// A `plan_update` checklist (`planId`) overwrites only the current turn's
    /// row of its own id, as in the parent transcript.
    private func applyChecklist(_ entries: [ACPPlanEntry], planId: String? = nil, at timestamp: Date) -> Set<Int> {
        let items = entries.map { ACPMessage.PlanItem(content: $0.content, status: $0.status) }
        let index = planId.map { messages.checklistIndex(rowId: checklistRowIds[$0]) } ?? lastPlanIndex()
        if let index, index > (lastUserIndex() ?? -1), case .plan(let existingId, _) = messages[index] {
            messages[index] = .plan(id: existingId, items)
            return [index]
        }
        let rowId = UUID()
        if let planId { checklistRowIds[planId] = rowId }
        return [append(.plan(id: rowId, items), at: timestamp)]
    }

    /// `plan_removed` empties the id's checklist row; a later snapshot refills it.
    private func clearChecklist(planId: String) -> Set<Int> {
        guard let index = messages.checklistIndex(rowId: checklistRowIds[planId]),
              case .plan(let id, let items) = messages[index], !items.isEmpty else { return [] }
        messages[index] = .plan(id: id, [])
        return [index]
    }

    /// A Markdown or file snapshot empties the id's checklist and releases it.
    private func dropChecklist(planId: String) -> Set<Int> {
        let cleared = clearChecklist(planId: planId)
        checklistRowIds[planId] = nil
        return cleared
    }

    /// The newest `.planDocument` row for `planId`, at any position. When
    /// replaying, Claude's shared id, reused by a row in each turn, resolves to
    /// the row of the turn being replayed (from the last user row the cursor
    /// passed up to the next one), else the first row at or after `cursor`, so
    /// every snapshot of an older turn lands on that turn's row, never a later one.
    private func planDocumentIndex(planId: String, replayingAt cursor: Int? = nil) -> Int? {
        func isMatch(_ message: ACPMessage) -> Bool {
            if case .planDocument(_, let document) = message { return document.planId == planId }
            return false
        }
        if let cursor, planId == ACPPlanDocumentPlacement.sharedClaudePlanId {
            if let turn = messages.replayedTurnRange(before: cursor),
               let index = messages[turn].firstIndex(where: isMatch) { return index }
            if let index = messages[min(max(cursor, 0), messages.count)...].firstIndex(where: isMatch) { return index }
        }
        return messages.lastIndex(where: isMatch)
    }

    private func replacePlanDocument(at index: Int, with document: ACPPlanDocument) -> Set<Int> {
        guard case .planDocument(let id, let current) = messages[index], current != document else { return [] }
        messages[index] = .planDocument(id: id, document)
        return [index]
    }

    /// `plan_removed` hides every row of the plan; none is deleted.
    private func hidePlanDocuments(planId: String) -> Set<Int> {
        var touched: Set<Int> = []
        for index in messages.indices {
            guard case .planDocument(let id, var document) = messages[index],
                  document.planId == planId, !document.hidden else { continue }
            document.hidden = true
            messages[index] = .planDocument(id: id, document)
            touched.insert(index)
        }
        return touched
    }

    private func lastUserIndex() -> Int? {
        messages.lastIndex {
            if case .user = $0 { return true }
            return false
        }
    }

    /// Replay of a per-turn plan. A plan has no stable identity to match
    /// on — only a turn-boundary position, exactly like the live path's own
    /// `apply(_:at:)` bound (`lastPlanIndex()` after `lastUserIndex()`) —
    /// but that live bound is relative to the array's OVERALL newest rows,
    /// which during replay can already include turns chronologically AFTER
    /// the one being replayed right now. So instead this finds the plan
    /// row (if any) belonging to the turn that STARTED most recently at or
    /// before the current replay position: the nearest `.user` row at or
    /// before `replayCursor`, then the first `.plan` row after it and
    /// before the next `.user` row (if any) — reconciling in place when
    /// found, or recovering a plan that never reached storage at all via
    /// `insertRecovered`, exactly like every other row kind already does.
    ///
    /// An identified checklist (`planId`) rewrites the row its id already
    /// holds in this turn; otherwise it takes the next plan row the cursor has
    /// not passed, so a second id in the turn never claims the first id's row.
    private func applyReplayedPlan(_ entries: [ACPPlanEntry], planId: String? = nil,
                                   at timestamp: Date) -> Set<Int> {
        // A plan closes whatever prompt run is open, exactly like the live
        // path (an intervening plan makes the prior user row non-trailing,
        // so `userIndex`/`legacyTrailingUserIndex` stop matching it) —
        // without this, a LATER prompt replayed after the plan (reusing the
        // same id, or id-less) would wrongly extend the earlier, already-
        // closed prompt bubble instead of starting its own. Deliberately
        // NOT `closeLegacyRuns()`: that would also close an in-progress
        // agent/thought run, but a plan can legitimately appear mid-turn
        // while output is still streaming (see `kindsToFlush`), so those
        // stay open.
        legacyOpenUserRun = nil
        openIdentifiedUserRun = nil
        let items = entries.map { ACPMessage.PlanItem(content: $0.content, status: $0.status) }
        let turnStart = (lastUserIndex(before: replayCursor) ?? -1) + 1
        if let planId, let mapped = messages.checklistIndex(rowId: checklistRowIds[planId]),
           messages.replayedTurnRange(before: replayCursor)?.contains(mapped) == true,
           case .plan(let existingId, _) = messages[mapped] {
            messages[mapped] = .plan(id: existingId, items)
            replayCursor = max(replayCursor, mapped + 1)
            return [mapped]
        }
        func recover() -> Set<Int> {
            let rowId = UUID()
            if let planId { checklistRowIds[planId] = rowId }
            return [insertRecovered(.plan(id: rowId, items), at: timestamp)]
        }
        let start = planId == nil ? turnStart : max(turnStart, min(replayCursor, messages.count))
        for index in start..<messages.count {
            switch messages[index] {
            case .user:
                return recover()
            case .plan(let existingId, _):
                messages[index] = .plan(id: existingId, items)
                replayCursor = max(replayCursor, index + 1)
                if let planId { checklistRowIds[planId] = existingId }
                return [index]
            default:
                continue
            }
        }
        return recover()
    }

    /// The nearest `.user` row strictly before `limit`, if any.
    private func lastUserIndex(before limit: Int) -> Int? {
        let upper = min(max(limit, 0), messages.count)
        for index in stride(from: upper - 1, through: 0, by: -1) {
            if case .user = messages[index] { return index }
        }
        return nil
    }

    /// A tool-call row for `id`, at any position — unlike the merge lookups
    /// above, a replayed (or updated) tool call must be found regardless of
    /// what has been appended after it.
    private func toolCallIndex(id: String) -> Int? {
        messages.lastIndex {
            if case .toolCall(let tc) = $0 { return tc.toolCallId == id }
            return false
        }
    }

    /// Closes every id-less (and identified-user) run boundary-closed by
    /// replaying an update of the given shape, mirroring
    /// `legacyTrailingIndex`'s own boundary set: a tool call, a user chunk,
    /// and — for a text run — the OTHER text kind's chunk (an agent chunk
    /// closes an open thought run live, and vice versa). Called at the top
    /// of every replay handler with whichever run (if any) that update
    /// itself might continue.
    private func closeLegacyRuns(
        keepingTextRun kind: StreamKind? = nil,
        keepingUserRun: Bool = false,
        keepingIdentifiedUserRun messageId: String? = nil
    ) {
        for candidate: StreamKind in [.agent, .thought] where candidate != kind {
            legacyOpenRun[candidate] = nil
        }
        if !keepingUserRun { legacyOpenUserRun = nil }
        if openIdentifiedUserRun?.messageId != messageId { openIdentifiedUserRun = nil }
    }

    /// Inserts a row recovered because it's genuinely missing from what
    /// hydration restored, at `replayCursor` — its chronological position —
    /// with a `seq` strictly between its new neighbours when there's room
    /// for one (there always is when the gap is exactly this one row), so
    /// persistence keeps it in the right place too instead of only the
    /// in-memory array being briefly correct. Shifts any open legacy run
    /// tracked at or after the insertion point, since inserting moves it.
    private func insertRecovered(_ message: ACPMessage, at timestamp: Date) -> Int {
        let index = min(max(replayCursor, 0), messages.count)
        let before: Int64? = index > 0 ? seqs[index - 1] : nil
        let after: Int64? = index < seqs.count ? seqs[index] : nil
        let seq: Int64
        switch (before, after) {
        case let (b?, a?) where a > b + 1:
            seq = b + 1
        case let (nil, a?):
            // No lower neighbor at all — this could be the first of SEVERAL
            // consecutive missing prefix rows (e.g. seq 0 and 1 both never
            // persisted, only seq 2 did). Reserving just `a - 1` leaves no
            // room for a second one: its own neighbors would then be
            // exactly adjacent (`a - 1` and `a`), fall through to `nextSeq`
            // below, and reload AFTER `a` even though it sits before it in
            // memory, since SQLite orders by seq. Reserve a wide block
            // instead, so any realistic run of consecutive prefix recoveries
            // still lands in strictly increasing, gap-preserving order.
            seq = a - Self.prefixRecoverySeqReserve
        default:
            seq = nextSeq
        }
        messages.insert(message, at: index)
        createdAts.insert(Int(timestamp.timeIntervalSince1970), at: index)
        seqs.insert(seq, at: index)
        if seq >= nextSeq { nextSeq = seq + 1 }
        for kind: StreamKind in [.agent, .thought] {
            if let open = legacyOpenRun[kind], open >= index { legacyOpenRun[kind] = open + 1 }
        }
        if let open = legacyOpenUserRun, open >= index { legacyOpenUserRun = open + 1 }
        if let open = openIdentifiedUserRun, open.index >= index {
            openIdentifiedUserRun = (open.messageId, open.index + 1)
        }
        legacyRecoveredIndices = Set(legacyRecoveredIndices.map { $0 >= index ? $0 + 1 : $0 })
        legacyRecoveredIndices.insert(index)
        replayCursor = index + 1
        return index
    }

    private func legacyTrailingIndex(of kind: StreamKind) -> Int? {
        for index in stride(from: messages.count - 1, through: 0, by: -1) {
            switch messages[index] {
            case .agent:
                return kind == .agent ? index : nil
            case .thought:
                return kind == .thought ? index : nil
            case .toolCall, .user, .fileEdit, .visualAid, .artifact, .questionAnswer, .outcomeCard:
                return nil
            case .plan, .planDocument, .systemNotice, .failureIncident:
                continue
            }
        }
        return nil
    }

    /// The trailing id-less `.user` row still open for continuation.
    /// Bound to the literal last message, exactly like `userIndex(messageId:)`
    /// is for an identified prompt — NOT `legacyTrailingIndex`'s "skip past
    /// a plan or notice" rule, which exists for agent/thought text
    /// streaming, a different concern. A plan between two id-less prompts
    /// closes the first turn just as surely as a tool call or agent reply
    /// would: without this, a second turn's id-less prompt following its
    /// predecessor's plan would silently concatenate into the FIRST
    /// turn's bubble instead of starting its own.
    private func legacyTrailingUserIndex() -> Int? {
        guard case .user(_, nil, _, _, _, _) = messages.last else { return nil }
        return messages.count - 1
    }

    package func append(_ message: ACPMessage, at timestamp: Date) -> Int {
        messages.append(message)
        createdAts.append(Int(timestamp.timeIntervalSince1970))
        seqs.append(nextSeq)
        nextSeq += 1
        return messages.count - 1
    }

    private static func text(of block: ACPContentBlock) -> String {
        if case .text(let value) = block { return value }
        return ""
    }

    /// `ACPSessionRunner.attachments(of:)` only materializes an image block
    /// with a `uri` — right for the parent composer, which always resolves
    /// an image to a file/resource link before it reaches a content block,
    /// but a child prompt can carry an inline base64 `data` payload with no
    /// `uri` at all. Without this, such a block has neither text nor a
    /// matched attachment and the whole prompt update is silently dropped.
    private static func attachments(of block: ACPContentBlock) -> [ACPMessage.Attachment] {
        var attachments = ACPSessionReference.agentSentAttachments(ACPSessionRunner.attachments(of: [block]))
        if case .image(let data, let uri, let mimeType) = block, uri == nil,
           let data, !data.isEmpty {
            let mime = mimeType ?? "image/png"
            attachments.append(.init(uri: "data:\(mime);base64,\(data)", name: nil, mimeType: mime))
        }
        return attachments
    }
}
