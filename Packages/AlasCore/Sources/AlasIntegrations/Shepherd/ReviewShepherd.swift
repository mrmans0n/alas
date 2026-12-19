import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform

private let shepherdLogger = Logger(subsystem: "io.nlopez.alas", category: "ReviewShepherd")

/// The shepherd's records on disk, at `Paths.reviewShepherdsFile`. Decoded
/// per record, like `RunSchedulesFile`: one record written by a newer build
/// (an unknown phase, say) must not read as "no records" and then be
/// persisted over the ones that still decode.
public struct ReviewShepherdsFile: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var records: [ShepherdRecord] = []

    public enum CodingKeys: String, CodingKey, Sendable {
        case version, records
    }

    public init(records: [ShepherdRecord] = []) {
        self.records = records
    }

    private struct LenientRecord: Decodable {
        let record: ShepherdRecord?

        init(from decoder: Decoder) throws {
            record = try? ShepherdRecord(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        records = ((try? c.decode([LenientRecord].self, forKey: .records)) ?? []).compactMap(\.record)
    }
}

extension Paths {
    public static var reviewShepherdsFile: URL {
        appSupportRoot.appendingPathComponent("review-shepherds.json")
    }
}

/// How long merged and closed records stay, so the toolbar button and the
/// Changes drawer can still show the outcome.
public enum ShepherdRecordRetention {
    public static let finishedLifetime: TimeInterval = 7 * 24 * 60 * 60

    /// Drops finished records older than `finishedLifetime`, counted from
    /// `finishedAt` (`updatedAt` for one finished without it). Records still
    /// being shepherded are kept however old they are.
    public static func prune(_ records: [ShepherdRecord], now: Date) -> [ShepherdRecord] {
        records.filter { record in
            guard record.phase.isTerminal else { return true }
            return now.timeIntervalSince(record.finishedAt ?? record.updatedAt) < finishedLifetime
        }
    }
}

/// Watches every bound pull or merge request while Alas runs. It owns the
/// records, their timing and the provider fetches; `ShepherdPolicy` decides
/// what each fetch means, and `effects` (installed by AppState) reach the
/// sessions, notifications, panes and the archive path. Same split as
/// `RunScheduler`, and like it nothing here runs while the app is quit.
///
/// One 30 s timer starts whichever records are due, at most
/// `ShepherdSchedule.maxConcurrentFetches` at a time. `start()` and waking
/// the machine make every active record due at once. Due times and failure
/// counts live in memory only.
@MainActor
@Observable
public final class ReviewShepherd {
    public struct WorktreeContext: Equatable, Sendable {
        public let worktreeID: String
        public let projectID: String
        public let path: URL
        /// The base the Changes pane reviews against. Informational: each
        /// record keeps the base of its own request, which the branch lookup
        /// filters on.
        public let baseBranch: String
        /// A local worktree outside every Workspace checkout.
        public let isEligible: Bool

        public init(worktreeID: String, projectID: String, path: URL, baseBranch: String, isEligible: Bool) {
            self.worktreeID = worktreeID
            self.projectID = projectID
            self.path = path
            self.baseBranch = baseBranch
            self.isEligible = isEligible
        }
    }

    /// What the app turns into notifications and attention.
    public enum Event: Equatable, Sendable {
        case ready(ShepherdRecord, title: String)
        case merged(ShepherdRecord, title: String)
        case queued(ShepherdRecord, title: String)
        case closed(ShepherdRecord, title: String)
        case escalated(ShepherdRecord, ShepherdEscalation, title: String?)
        /// Feedback has waited `ShepherdPolicy.heldNotifyAfter` on a busy owner.
        case held(ShepherdRecord, since: Date, title: String)
    }

    /// How a prompt delivery ended.
    public enum Delivery: Equatable, Sendable {
        case delivered
        /// The prompt could not be queued on the session.
        case failed
        /// `isStillWanted` turned false before the prompt was queued: the
        /// record was stopped, rebound or changed meanwhile. Nothing was sent.
        case superseded
    }

    /// How an archive-after-merge attempt ended.
    public enum ArchiveResult: Equatable, Sendable {
        case archived
        /// The owner session is still working; tried again when its turn
        /// ends or on the next launch.
        case deferredBusy
        /// The setting is off, the worktree is gone or can't be archived.
        case declined
    }

    public struct Effects {
        /// Nil when the worktree is gone or archived; its records are dropped.
        public var worktreeContext: @MainActor (_ worktreeID: String) -> WorktreeContext?
        public var sessionState: @MainActor (_ sessionID: String, _ worktreeID: String) async -> ShepherdSessionState
        /// Queues `prompt` on the session. `isStillWanted` is checked right
        /// before the session's queue changes, after any suspension.
        public var deliverPrompt: @MainActor (
            _ sessionID: String,
            _ worktreeID: String,
            _ prompt: ShepherdPrompt,
            _ isStillWanted: @escaping @MainActor () -> Bool
        ) async -> Delivery
        public var rules: @MainActor (_ worktreeID: String) async throws -> ShepherdRules
        public var notify: @MainActor (Event) -> Void
        public var refreshPaneIfCached: @MainActor (_ worktreeID: String) -> Void
        /// Checks the archive-after-merge setting and the finished record's
        /// owner session (`sessionID`) itself.
        /// `isStillWanted` is checked right before archiving, after any
        /// suspension; false declines.
        public var archiveWorktreeIfAllowed: @MainActor (
            _ worktreeID: String,
            _ sessionID: String,
            _ isStillWanted: @escaping @MainActor () -> Bool
        ) async -> ArchiveResult
        /// False when the worktree is served by another instance (the app,
        /// for a headless host): its records are that instance's, so this
        /// one never changes, escalates, archives or removes them.
        public var servesWorktree: @MainActor (_ worktreeID: String) -> Bool
        /// Review before push state for the record; nil when the lever is off.
        public var reviewGate: @MainActor (_ record: ShepherdRecord) -> ShepherdReviewGate? = { _ in nil }
        /// The open request's head is neither clean nor allowed and no review
        /// runs: review before push reviews it when it is local HEAD.
        public var unreviewedHead: @MainActor (_ record: ShepherdRecord, _ headSHA: String) -> Void = { _, _ in }

        public init(
            worktreeContext: @escaping @MainActor (_ worktreeID: String) -> WorktreeContext?,
            sessionState: @escaping @MainActor (_ sessionID: String, _ worktreeID: String) async -> ShepherdSessionState,
            deliverPrompt: @escaping @MainActor (
                _ sessionID: String,
                _ worktreeID: String,
                _ prompt: ShepherdPrompt,
                _ isStillWanted: @escaping @MainActor () -> Bool
            ) async -> Delivery,
            rules: @escaping @MainActor (_ worktreeID: String) async throws -> ShepherdRules,
            notify: @escaping @MainActor (Event) -> Void,
            refreshPaneIfCached: @escaping @MainActor (_ worktreeID: String) -> Void,
            archiveWorktreeIfAllowed: @escaping @MainActor (
                _ worktreeID: String,
                _ sessionID: String,
                _ isStillWanted: @escaping @MainActor () -> Bool
            ) async -> ArchiveResult,
            servesWorktree: @escaping @MainActor (_ worktreeID: String) -> Bool = { _ in true },
            reviewGate: @escaping @MainActor (_ record: ShepherdRecord) -> ShepherdReviewGate? = { _ in nil },
            unreviewedHead: @escaping @MainActor (_ record: ShepherdRecord, _ headSHA: String) -> Void = { _, _ in }
        ) {
            self.worktreeContext = worktreeContext
            self.sessionState = sessionState
            self.deliverPrompt = deliverPrompt
            self.rules = rules
            self.notify = notify
            self.refreshPaneIfCached = refreshPaneIfCached
            self.archiveWorktreeIfAllowed = archiveWorktreeIfAllowed
            self.servesWorktree = servesWorktree
            self.reviewGate = reviewGate
            self.unreviewedHead = unreviewedHead
        }
    }

    /// Posted when the machine wakes, so every active record is evaluated at
    /// once. Nil leaves wake-ups to the next timer tick.
    public static var wakeNotification: (center: NotificationCenter, name: Notification.Name)?

    @ObservationIgnored public var effects: Effects?
    public private(set) var records: [ShepherdRecordID: ShepherdRecord] = [:]
    /// The latest successful fetch per record, for the toolbar and drawer.
    public private(set) var snapshots: [ShepherdRecordID: ReviewLoopSnapshot] = [:]
    /// `ShepherdPolicy.mergeGatePasses` from the latest decision per record,
    /// on the same observation the policy decided on (rules, reviewers on the
    /// head, head stability), so ready badges agree with what it would do.
    public private(set) var gatePasses: [ShepherdRecordID: Bool] = [:]
    /// What the last polls decided per record, oldest first, repeats skipped.
    // ponytail: in memory, so a relaunch starts empty; persist next to the
    // records if the history has to survive one.
    public private(set) var activity: [ShepherdRecordID: [ShepherdActivityEntry]] = [:]
    /// Since when feedback has waited on a busy owner, per record.
    public private(set) var heldSince: [ShepherdRecordID: Date] = [:]
    @ObservationIgnored private var heldNotified: Set<ShepherdRecordID> = []

    @ObservationIgnored private let store: any PersistenceStoreProtocol
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let providerRegistry: CodeHostProviderRegistry
    @ObservationIgnored private let localProbe: ReviewLoopLocalProbe
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    /// One headless review loop per record, reused across polls.
    @ObservationIgnored private var loops: [ShepherdRecordID: ReviewLoopState] = [:]
    @ObservationIgnored private var dueAt: [ShepherdRecordID: Date] = [:]
    @ObservationIgnored private var failureCounts: [ShepherdRecordID: Int] = [:]
    @ObservationIgnored private var inFlight: Set<ShepherdRecordID> = []
    @ObservationIgnored private var archivesInFlight: Set<ShepherdRecordID> = []
    /// Bumped by every change made outside an evaluation and by every
    /// committed decision. An action that suspends (delivery, merge) goes on
    /// only while its record keeps the generation captured when the decision
    /// was committed, so a stop, rebind or toggle made meanwhile wins. Values
    /// never repeat, so a deleted and rebound record can't match a stale one.
    @ObservationIgnored private var generations: [ShepherdRecordID: Int] = [:]
    @ObservationIgnored private var lastGeneration = 0
    /// Records whose fix prompt is being prepared or delivered, with the
    /// generation of the dispatch. A turn the owner ends meanwhile is not the
    /// fix's turn, so `turnCompleted` leaves these records alone.
    @ObservationIgnored private var deliveringFix: [ShepherdRecordID: Int] = [:]
    @ObservationIgnored private var deliveringBind: [ShepherdRecordID: UUID] = [:]

    public init(
        store: any PersistenceStoreProtocol,
        fileURL: URL = Paths.reviewShepherdsFile,
        providerRegistry: CodeHostProviderRegistry = .live(),
        localProbe: ReviewLoopLocalProbe = .live,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.store = store
        self.fileURL = fileURL
        self.providerRegistry = providerRegistry
        self.localProbe = localProbe
        self.now = now
        load()
    }

    // MARK: - Lifecycle

    public func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: ShepherdSchedule.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pump()
            }
        }
        timer.tolerance = ShepherdSchedule.tick / 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        makeAllDue()
        retryPendingArchives { _ in true }
        guard let wake = Self.wakeNotification else { return }
        wakeObserver = wake.center.addObserver(
            forName: wake.name,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.makeAllDue()
            }
        }
    }

    /// Stops the clock. Evaluations in flight finish; records are persisted
    /// on every change, so there is nothing to flush.
    public func stop() {
        timer?.invalidate()
        timer = nil
        if let wakeObserver, let wake = Self.wakeNotification {
            wake.center.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    // MARK: - Queries

    /// The session's newest record still being shepherded, else its newest
    /// finished one.
    public func record(forSession sessionID: String) -> ShepherdRecord? {
        Self.preferred(records.values.filter { $0.sessionID == sessionID })
    }

    /// Every record the session owns, those still being shepherded first,
    /// newest first within each.
    public func records(forSession sessionID: String) -> [ShepherdRecord] {
        records.values
            .filter { $0.sessionID == sessionID }
            .sorted { ($0.phase.isTerminal ? 1 : 0, $1.updatedAt) < ($1.phase.isTerminal ? 1 : 0, $0.updatedAt) }
    }

    /// The session's record for the worktree's checked-out `branch`: the
    /// live one, else the newest finished one.
    public func record(forSession sessionID: String, worktreeID: String, branch: String) -> ShepherdRecord? {
        Self.preferred(records.values.filter {
            $0.sessionID == sessionID && $0.id.worktreeID == worktreeID && isRequest($0, onCheckedOut: branch)
        })
    }

    /// Whether `record`'s request is the one for the worktree's checked-out
    /// `branch`: its head branch has that name, or the last poll found the
    /// checkout, under that local name, tracking it.
    public func isRequest(_ record: ShepherdRecord, onCheckedOut branch: String) -> Bool {
        if record.branch == branch { return true }
        guard let local = snapshots[record.id]?.local else { return false }
        return local.branchName == branch && local.upstreamBranchName == record.branch
    }

    /// The live record, of any session, for the worktree's checked-out `branch`.
    public func liveRecord(forWorktree worktreeID: String, checkedOut branch: String) -> ShepherdRecord? {
        Self.preferred(records.values.filter {
            $0.id.worktreeID == worktreeID && !$0.phase.isTerminal && isRequest($0, onCheckedOut: branch)
        })
    }

    /// `record`'s pill state from what its last poll saw.
    public func presentation(of record: ShepherdRecord) -> ShepherdPresentation {
        // A snapshot of another request on the branch doesn't describe this record.
        let request = snapshots[record.id]?.reviewRequest
            .flatMap { ShepherdRecordID(worktreeID: record.id.worktreeID, request: $0) == record.id ? $0 : nil }
        return ShepherdPresentation.make(
            record: record, request: request, mergeGatePasses: gatePasses[record.id] ?? false,
            heldSince: heldSince[record.id]
        )
    }

    /// The record that stands for a session that may ship several branches:
    /// its live one for the worktree's checked-out `branch`, else its live
    /// one that needs the user soonest, else its newest finished one. With
    /// it, the session's other live records, most urgent first.
    public func leadRecord(
        forSession sessionID: String, checkedOut branch: String?
    ) -> (record: ShepherdRecord, others: [ShepherdRecord])? {
        let live = records.values
            .filter { $0.sessionID == sessionID && !$0.phase.isTerminal }
            .sorted { lhs, rhs in
                let left = presentation(of: lhs).badge.urgency, right = presentation(of: rhs).badge.urgency
                return left == right ? lhs.id.requestNumber < rhs.id.requestNumber : left < right
            }
        let checkedOut = branch.flatMap { branch in live.first { isRequest($0, onCheckedOut: branch) } }
        guard let lead = checkedOut ?? live.first ?? record(forSession: sessionID) else { return nil }
        return (lead, live.filter { $0.id != lead.id })
    }

    /// The worktree's live record that needs the user soonest, whichever
    /// session owns it, with how many other live records the worktree has.
    public func leadRecord(forWorktree worktreeID: String) -> (record: ShepherdRecord, others: Int)? {
        let live = records.values.filter { $0.id.worktreeID == worktreeID && !$0.phase.isTerminal }
        let lead = live.min { lhs, rhs in
            let left = presentation(of: lhs).badge.urgency, right = presentation(of: rhs).badge.urgency
            return left == right ? lhs.updatedAt > rhs.updatedAt : left < right
        }
        return lead.map { ($0, live.count - 1) }
    }

    public func record(forWorktree worktreeID: String) -> ShepherdRecord? {
        Self.preferred(records.values.filter { $0.id.worktreeID == worktreeID })
    }

    private static func preferred(_ candidates: [ShepherdRecord]) -> ShepherdRecord? {
        let newestFirst = candidates.sorted { $0.updatedAt > $1.updatedAt }
        return newestFirst.first { !$0.phase.isTerminal } ?? newestFirst.first
    }

    // MARK: - Binding and controls

    /// Binds `request` to `sessionID`, creating the record or moving an
    /// existing one. A new owner starts fresh; republishing from the current
    /// owner preserves its outstanding fix and retry allowance. A session can
    /// ship several branches of its worktree, one live record each: only its
    /// other records for this request's branch are deleted (their requests
    /// are untouched). No other session's record moves.
    /// With `contextRules`, the session is also sent the context prompt built
    /// with them; the caller reads them first, so an unreadable rules file
    /// stops the bind before anything changes.
    @discardableResult
    public func bind(
        sessionID: String,
        worktreeID: String,
        request: ReviewRequest,
        baseBranch: String,
        autoFix: Bool,
        autoMerge: Bool,
        maxFixAttempts: Int = ShepherdDefaults.defaultMaxFixAttempts,
        contextRules: ShepherdRules?
    ) async -> ShepherdRecord {
        let id = ShepherdRecordID(worktreeID: worktreeID, request: request)
        let now = self.now()
        for other in records.values
            where other.id != id && other.sessionID == sessionID && other.id.worktreeID == worktreeID
            && other.branch == request.headRefName && !other.phase.isTerminal && isServedHere(worktreeID) {
            remove(other.id)
        }
        let existing = records[id].flatMap { $0.phase.isTerminal ? nil : $0 }
        let startsFresh = existing == nil || existing?.sessionID != sessionID
        var record = existing
            ?? ShepherdRecord(
                id: id,
                sessionID: sessionID,
                remote: request.remote,
                branch: request.headRefName,
                baseBranch: baseBranch,
                autoFix: autoFix,
                autoMerge: autoMerge,
                maxFixAttempts: maxFixAttempts,
                now: now
            )
        if record.sessionID != sessionID {
            // The new owner has not seen the replies its predecessor made, so
            // every actionable trusted thread is its to answer.
            record.handledThreadRevisions = nil
        }
        record.sessionID = sessionID
        record.remote = request.remote
        record.branch = request.headRefName
        record.baseBranch = baseBranch
        record.autoFix = autoFix
        record.autoMerge = autoMerge
        record.maxFixAttempts = ShepherdDefaults.clampedFixAttempts(maxFixAttempts)
        if startsFresh {
            record.phase = .watching
            record.resetFixTracking()
            record.pendingBindDelivery = nil
        }
        if contextRules != nil { record.pendingBindDelivery = ShepherdBindDelivery(now: now) }
        record.updatedAt = now
        put(record)
        let generation = bumpGeneration(id)
        deliveringFix[id] = nil
        failureCounts[id] = nil
        dueAt[id] = now
        if let contextRules {
            await deliverBindPrompt(id, generation: generation, request: request, rules: contextRules)
        }
        pump()
        return records[id] ?? record
    }

    private func deliverBindPrompt(
        _ id: ShepherdRecordID, generation: Int, request: ReviewRequest, rules: ShepherdRules
    ) async {
        guard isCurrent(id, generation, before: "bind delivery"),
              let effects, let record = records[id], let pending = record.pendingBindDelivery,
              deliveringBind[id] != pending.id
        else { return }
        deliveringBind[id] = pending.id
        defer { if deliveringBind[id] == pending.id { deliveringBind[id] = nil } }
        let prompt = ShepherdPromptBuilder.bindPrompt(
            request: request,
            fix: ShepherdPolicy.problems(in: request, handled: record.handledThreadRevisions ?? []), rules: rules,
            reviewBeforePush: effects.reviewGate(record) != nil)
        let delivery = await effects.deliverPrompt(record.sessionID, id.worktreeID, prompt) { [weak self] in
            self?.records[id]?.pendingBindDelivery?.id == pending.id
                && self?.isCurrent(id, generation, before: "the bind delivery") == true
        }
        // A toggle can supersede delivery without replacing this bind. Match
        // its identity so a late result cannot clear a newer owner's context.
        guard var current = records[id], current.sessionID == record.sessionID,
              current.pendingBindDelivery?.id == pending.id else { return }
        switch delivery {
        case .delivered: current.pendingBindDelivery = nil
        case .failed: current.pendingBindDelivery?.failed(at: now())
        case .superseded: break
        }
        current.updatedAt = now()
        put(current)
    }

    public func setAutoFix(_ on: Bool, for id: ShepherdRecordID) {
        update(id) { $0.autoFix = on }
    }

    public func setAutoMerge(_ on: Bool, for id: ShepherdRecordID) {
        update(id) { $0.autoMerge = on }
    }

    /// The budget only gates the next dispatch, so a fix prompt already on
    /// its way stays current. Only a record the change puts back to watching
    /// is re-evaluated, and an escalated record has no prompt in flight.
    public func setMaxFixAttempts(_ budget: Int, for id: ShepherdRecordID) {
        guard let current = records[id], !current.phase.isTerminal else { return }
        var record = current
        record.setFixAttemptBudget(budget)
        guard record != current else { return }
        guard record.phase == current.phase else {
            update(id) { $0 = record }
            return
        }
        record.updatedAt = now()
        put(record)
    }

    /// Escalated or paused back to watching with a full attempt budget. The
    /// dispatched fingerprint is cleared too: a no-progress escalation leaves
    /// the same problems as the last prompt, which the policy would otherwise
    /// keep waiting on.
    public func resume(_ id: ShepherdRecordID) {
        guard let record = records[id] else { return }
        switch record.phase {
        case .escalated, .paused:
            break
        default:
            return
        }
        failureCounts[id] = nil
        update(id) {
            $0.phase = .watching
            $0.resetFixTracking()
        }
    }

    /// Deletes the record. The request itself is left alone.
    public func stopShepherding(_ id: ShepherdRecordID) {
        guard records[id] != nil else { return }
        remove(id)
    }

    /// A turn of `sessionID` ended. Any fix it was working on now waits for
    /// the push to show up on the provider, starting with the next poll, and
    /// an archive held back while it worked is tried again. A record whose
    /// fix prompt is still on its way is left fixing: the turn that ended
    /// is not the one working on that fix.
    public func turnCompleted(sessionID: String) {
        let now = self.now()
        for record in records.values where record.sessionID == sessionID && isServedHere(record.id.worktreeID) {
            guard case .fixing = record.phase, !isDeliveringFix(record.id) else { continue }
            var next = record
            next.phase = .awaitingPush(turnEndedAt: now, pollsWithoutProgress: 0)
            next.updatedAt = now
            put(next)
            bumpGeneration(record.id)
            dueAt[record.id] = now
        }
        retryPendingArchives { $0.sessionID == sessionID }
        pump()
    }

    // MARK: - Fetching

    /// Fetches, decides and acts for one record now, ignoring its due time
    /// and the concurrency cap. A record already being evaluated is skipped;
    /// that evaluation is just as fresh.
    public func evaluateNow(_ id: ShepherdRecordID) async {
        guard records[id] != nil, !inFlight.contains(id) else { return }
        inFlight.insert(id)
        await evaluate(id)
        inFlight.remove(id)
        pump()
    }

    /// A fresh provider fetch for any worktree, bypassing every throttle.
    /// Nil when the worktree's git state cannot be read.
    public func fetchSnapshot(worktreePath: URL, baseBranch: String) async -> ReviewLoopSnapshot? {
        guard let probed = try? await localProbe.probe(worktreePath, baseBranch) else { return nil }
        let loop = ReviewLoopState(worktreePath: worktreePath, baseBranch: baseBranch, providerRegistry: providerRegistry)
        await loop.refresh(local: probed.local, remotes: probed.remotes)
        return loop.snapshot
    }

    /// A fresh fetch of the record's own request, for `pr_status`. Read-only:
    /// no policy, no record change, no scheduling. The branch lookup is used
    /// when it finds this record's request; otherwise (the worktree moved to
    /// another branch, or the request is merged or closed) the request and
    /// its checks are read by number on the record's remote. A missing or
    /// signed-out provider CLI clears the matching provider flag; any other
    /// failure sets `errorMessage`. Either way the request is left out. Nil
    /// when the record or its worktree is gone or the worktree's git state
    /// cannot be read.
    public func statusSnapshot(for id: ShepherdRecordID) async -> ReviewLoopSnapshot? {
        guard let record = records[id],
              let context = effects?.worktreeContext(id.worktreeID),
              context.isEligible,
              let snapshot = await fetchSnapshot(worktreePath: context.path, baseBranch: record.baseBranch)
        else { return nil }
        if let request = snapshot.reviewRequest,
           ShepherdRecordID(worktreeID: id.worktreeID, request: request) == id {
            return snapshot
        }
        func onRecordRemote(
            _ request: ReviewRequest?,
            available: Bool = true,
            authenticated: Bool = true,
            capabilities: CodeHostProviderCapabilities = .readOnly,
            error: String? = nil
        ) -> ReviewLoopSnapshot {
            ReviewLoopSnapshot(
                local: snapshot.local,
                remote: record.remote,
                reviewRequest: request,
                providerAvailable: available,
                providerAuthenticated: authenticated,
                providerCapabilities: capabilities,
                errorMessage: error
            )
        }
        guard let provider = providerRegistry.provider(for: id.providerKind) else {
            return onRecordRemote(
                nil, available: false, authenticated: false,
                error: CodeHostProviderError.unsupportedProvider(id.providerKind).localizedDescription
            )
        }
        do {
            let request = try await requestByNumber(record, provider: provider, worktreePath: context.path)
            return onRecordRemote(request, capabilities: provider.capabilities)
        } catch CodeHostProviderError.cliMissing(let message) {
            return onRecordRemote(nil, available: false, authenticated: false, error: message)
        } catch CodeHostProviderError.unauthenticated(let message) {
            return onRecordRemote(nil, authenticated: false, error: message)
        } catch {
            return onRecordRemote(nil, capabilities: provider.capabilities, error: error.localizedDescription)
        }
    }

    /// The record's request read by number on its own remote, with its checks,
    /// as `ReviewLoopState` loads a branch's request. A checks failure fails
    /// the read, as it fails a review loop refresh.
    private func requestByNumber(
        _ record: ShepherdRecord,
        provider: any CodeHostProvider,
        worktreePath: URL
    ) async throws -> ReviewRequest {
        let request = try await provider.reviewRequest(remote: record.remote, number: record.id.requestNumber, cwd: worktreePath)
        let checks = try await provider.checks(remote: record.remote, request: request, cwd: worktreePath)
        return request.withChecks(checks)
    }

    /// Lowercased logins that reviewed the request's current head. Nil when
    /// the provider could not say, which keeps a required-reviewer gate closed.
    /// `notBefore` is when Alas first saw this head
    /// (`ShepherdRecord.headFirstSeenAt(of:)`); comments, reactions and dated
    /// approvals older than it don't count, and with nil none of them do.
    /// See `CodeHostProvider.reviewersOnHead`.
    public func headReviewers(
        for snapshot: ReviewLoopSnapshot,
        worktreePath: URL,
        notBefore: Date? = nil
    ) async -> Set<String>? {
        guard let remote = snapshot.remote,
              let request = snapshot.reviewRequest,
              let provider = providerRegistry.provider(for: remote.kind)
        else { return nil }
        return try? await provider.reviewersOnHead(
            remote: remote,
            request: request,
            notBefore: notBefore,
            cwd: worktreePath
        )
    }

    // MARK: - Scheduling

    private func makeAllDue() {
        let now = self.now()
        for record in records.values where !record.phase.isTerminal {
            dueAt[record.id] = now
        }
        pump()
    }

    /// Starts due evaluations, earliest due first, while fewer than
    /// `ShepherdSchedule.maxConcurrentFetches` are in flight.
    private func pump() {
        guard timer != nil, effects != nil else { return }
        let now = self.now()
        let due = records.values
            .filter { !$0.phase.isTerminal && !inFlight.contains($0.id) && (dueAt[$0.id] ?? now) <= now }
            .sorted { (dueAt[$0.id] ?? now) < (dueAt[$1.id] ?? now) }
        for record in due.prefix(max(0, ShepherdSchedule.maxConcurrentFetches - inFlight.count)) {
            let id = record.id
            inFlight.insert(id)
            Task { @MainActor [weak self] in
                await self?.evaluate(id)
                self?.inFlight.remove(id)
                self?.pump()
            }
        }
    }

    private func scheduleNext(_ record: ShepherdRecord, checksPending: Bool) {
        dueAt[record.id] = ShepherdSchedule.interval(for: record, checksPending: checksPending)
            .map { now().addingTimeInterval($0) }
    }

    private func noteFailure(_ id: ShepherdRecordID, _ message: String) {
        let count = (failureCounts[id] ?? 0) + 1
        failureCounts[id] = count
        dueAt[id] = now().addingTimeInterval(ShepherdSchedule.backoff(afterFailures: count))
        note(id, "couldn't read the request; retrying")
        shepherdLogger.notice(
            "PR shepherd fetch for \(id.storageKey, privacy: .private) failed (\(count, privacy: .public) in a row): \(message, privacy: .public)"
        )
    }

    // MARK: - Evaluation

    /// Git state for one record's decision.
    private struct Probed {
        /// The record's branch: the checkout when it is on that branch, else
        /// the branch's own ref.
        let local: ReviewLoopLocalState
        let remotes: [GitRemote]
        let checkout: ShepherdCheckout
        /// The branch the worktree is on; empty on a detached HEAD.
        let checkedOutBranch: String

        /// The branch a fix turn has to leave, when it isn't the record's.
        var branchToSwitchFrom: String? { checkout == .onBranch ? nil : checkedOutBranch }
    }

    /// Reads the worktree and, when it has another branch checked out, the
    /// record's branch from its own ref, so a session's other requests are
    /// still decided. That is skipped, and the record waits for its branch
    /// to be checked out again, when the probe can't read a branch or the
    /// local branch is gone.
    private func probe(_ record: ShepherdRecord, path: URL) async throws -> Probed {
        let probed = try await localProbe.probe(path, record.baseBranch)
        let checkout = probed.local
        let onBranch = checkout.branchName == record.branch || checkout.upstreamBranchName == record.branch
        var branch: ReviewLoopLocalState?
        if !onBranch, let branchProbe = localProbe.branchProbe {
            branch = try await branchProbe(path, record.branch, record.baseBranch)
        }
        return Probed(
            local: branch ?? checkout,
            remotes: probed.remotes,
            checkout: onBranch
                ? .onBranch
                : .elsewhere(isDirty: checkout.hasWorkingTreeChanges || checkout.hasStagedChanges),
            checkedOutBranch: checkout.branchName
        )
    }

    /// Whether a fix turn is out, or on its way, for another record in
    /// `id`'s worktree. Other sessions' count too: their fix turns switch the
    /// same checkout. With review before push a fix is not done when its
    /// turn ends: Alas reviews and pushes what is checked out, so the
    /// checkout stays put until the fix shows up on the request, and while a
    /// review of the checked-out branch runs.
    private func hasOtherFix(besides id: ShepherdRecordID, checkout: ShepherdCheckout) -> Bool {
        records.values.contains { other in
            guard other.id.worktreeID == id.worktreeID, !other.phase.isTerminal else { return false }
            let gate = effects?.reviewGate(other)
            if checkout != .onBranch, gate?.reviewing == true { return true }
            guard other.id != id else { return false }
            switch other.phase {
            case .fixing: return true
            case .awaitingPush where gate != nil: return true
            default: return deliveringFix[other.id] != nil
            }
        }
    }

    /// The review before push state `record` is decided with. A review is of
    /// the checked-out branch, so one in flight says nothing about a record
    /// on another branch; the heads that passed count for any.
    private func reviewGate(_ record: ShepherdRecord, checkout: ShepherdCheckout) -> ShepherdReviewGate? {
        guard var gate = effects?.reviewGate(record) else { return nil }
        if checkout != .onBranch { gate.reviewing = false }
        return gate
    }

    private func evaluate(_ id: ShepherdRecordID) async {
        guard let effects, let record = records[id], !record.phase.isTerminal else { return }
        guard effects.servesWorktree(id.worktreeID) else {
            dueAt[id] = .distantFuture
            return
        }
        // A floor, so no early exit below can make the record due again at once.
        dueAt[id] = now().addingTimeInterval(ShepherdSchedule.tick)
        if let pending = record.pendingBindDelivery, deliveringBind[id] == pending.id { return }
        guard let context = effects.worktreeContext(id.worktreeID), context.isEligible else {
            shepherdLogger.notice("Dropping PR shepherd record \(id.storageKey, privacy: .private): its worktree is gone or not eligible")
            remove(id)
            return
        }
        let probed: Probed
        do {
            probed = try await probe(record, path: context.path)
        } catch {
            noteFailure(id, String(describing: error))
            return
        }
        let loop = reviewLoop(for: record, path: context.path)
        await loop.refresh(local: probed.local, remotes: probed.remotes)
        guard records[id] != nil else { return }
        guard let snapshot = loop.snapshot else {
            noteFailure(id, "The review loop produced no snapshot.")
            return
        }
        if let message = snapshot.errorMessage {
            noteFailure(id, message)
            return
        }
        guard snapshot.remote != nil else {
            noteFailure(id, "The worktree has no GitHub or GitLab remote.")
            return
        }
        guard snapshot.providerAvailable, snapshot.providerAuthenticated else {
            pauseForAuth(id)
            return
        }
        endAuthPause(id)
        guard let observed = await snapshotCarryingRequest(id, from: snapshot, worktreePath: context.path) else { return }
        // Deciding without the rules could merge past required reviewers.
        let rules: ShepherdRules
        do {
            rules = try await effects.rules(id.worktreeID)
        } catch {
            noteFailure(id, "Could not read the shepherd rules: \(error.localizedDescription)")
            return
        }
        let reviewers: Set<String>?
        if rules.requiredReviewers.isEmpty || observed.reviewRequest?.state != .open {
            reviewers = nil
        } else {
            reviewers = await headReviewers(
                for: observed,
                worktreePath: context.path,
                notBefore: records[id]?.headFirstSeenAt(of: observed.reviewRequest?.headSHA)
            )
        }
        guard let owner = records[id]?.sessionID else { return }
        let session = await effects.sessionState(owner, id.worktreeID)
        // Toggles, a rebind or a finished turn may have changed the record
        // while this evaluation waited: decide on the current one, and not at
        // all when it now belongs to another session.
        guard let current = records[id], current.sessionID == owner, !current.phase.isTerminal else { return }
        failureCounts[id] = nil
        snapshots[id] = observed
        let reviewGate = reviewGate(current, checkout: probed.checkout)
        let observation = ShepherdObservation(
            snapshot: observed,
            headReviewers: reviewers,
            session: session,
            rules: rules,
            now: now(),
            reviewGate: reviewGate,
            checkout: probed.checkout,
            worktreeHasOtherFix: hasOtherFix(besides: id, checkout: probed.checkout)
        )
        let decision = ShepherdPolicy.decide(current, observation)
        // A fix turn is noted once its delivery is known.
        if case .dispatchFix = decision.action {} else {
            note(id, ShepherdPresentation.activityLine(before: current, decision: decision, request: observed.reviewRequest))
        }
        trackHold(id, decision, title: observed.reviewRequest?.title ?? "")
        gatePasses[id] = ShepherdPolicy.mergeGatePasses(decision.record, observation)
        var next = decision.record
        if next.phase.isTerminal, next.finishedAt == nil {
            next.finishedAt = now()
        }
        if next != current {
            next.updatedAt = now()
            put(next)
        }
        // Only the checked-out branch's head can be reviewed.
        if probed.checkout == .onBranch,
           let reviewGate, !reviewGate.reviewing, let request = observed.reviewRequest, request.state == .open,
           let head = request.headSHA, !head.isEmpty, !reviewGate.passedSHAs.contains(head) {
            effects.unreviewedHead(current, head)
        }
        let generation = bumpGeneration(id)
        await execute(
            decision.action, for: id, generation: generation, before: current,
            snapshot: observed, rules: rules, context: context, probed: probed
        )
        if let pending = records[id]?.pendingBindDelivery, pending.retryAt <= now(),
           let request = observed.reviewRequest {
            await deliverBindPrompt(id, generation: generation, request: request, rules: rules)
        }
        if let latest = records[id] {
            scheduleNext(latest, checksPending: observed.reviewRequest?.checks.contains { $0.bucket == .pending } ?? false)
        }
        effects.refreshPaneIfCached(id.worktreeID)
    }

    /// The snapshot to decide on, carrying this record's request. The branch
    /// lookup only finds open requests on the worktree's current branch, so
    /// when it returns another request or none, the request is read by
    /// number on the record's remote. Merged or closed there is decided on
    /// (the policy finishes the record before looking at checks, so they are
    /// not read and a checks failure can't keep it from finishing). Still
    /// open means the worktree moved to another branch or the request was
    /// retargeted: nothing is decided until the branch lookup finds it again,
    /// and a new base is adopted so it can.
    private func snapshotCarryingRequest(
        _ id: ShepherdRecordID,
        from snapshot: ReviewLoopSnapshot,
        worktreePath: URL
    ) async -> ReviewLoopSnapshot? {
        if let request = snapshot.reviewRequest,
           ShepherdRecordID(worktreeID: id.worktreeID, request: request) == id {
            return snapshot
        }
        guard let record = records[id], let provider = providerRegistry.provider(for: id.providerKind) else { return nil }
        let request: ReviewRequest
        do {
            request = try await provider.reviewRequest(remote: record.remote, number: id.requestNumber, cwd: worktreePath)
        } catch {
            noteFailure(id, String(describing: error))
            return nil
        }
        guard request.state == .open else {
            return ReviewLoopSnapshot(
                local: snapshot.local,
                remote: record.remote,
                reviewRequest: request,
                providerAvailable: true,
                providerAuthenticated: true,
                providerCapabilities: provider.capabilities,
                errorMessage: nil
            )
        }
        guard var current = records[id] else { return nil }
        failureCounts[id] = nil
        if request.baseRefName != current.baseBranch {
            current.baseBranch = request.baseRefName
            current.updatedAt = now()
            put(current)
            dueAt[id] = now()
        } else {
            scheduleNext(current, checksPending: false)
        }
        return nil
    }

    private func execute(
        _ action: ShepherdAction,
        for id: ShepherdRecordID,
        generation: Int,
        before: ShepherdRecord,
        snapshot: ReviewLoopSnapshot,
        rules: ShepherdRules,
        context: WorktreeContext,
        probed: Probed
    ) async {
        guard let effects, let record = records[id], let request = snapshot.reviewRequest else { return }
        switch action {
        case .wait:
            return
        case .dispatchFix(let fix):
            deliveringFix[id] = generation
            defer {
                if deliveringFix[id] == generation { deliveringFix[id] = nil }
            }
            let logs = await checkLogs(for: fix, request: request, remote: record.remote, worktreePath: context.path)
            guard isCurrent(id, generation, before: "fix delivery") else {
                discardUndeliveredFix(id, dispatched: record, before: before)
                return
            }
            let prompt = ShepherdPromptBuilder.fixPrompt(
                request: request, fix: fix, logs: logs, rules: rules,
                reviewBeforePush: effects.reviewGate(record) != nil,
                checkedOutBranch: probed.branchToSwitchFrom)
            let delivery = await effects.deliverPrompt(record.sessionID, id.worktreeID, prompt) { [weak self] in
                self?.isCurrent(id, generation, before: "fix delivery") ?? false
            }
            if delivery == .superseded {
                discardUndeliveredFix(id, dispatched: record, before: before)
                return
            }
            // A superseded delivery sent nothing and its record changed; the
            // next poll decides again on the current one.
            guard isCurrent(id, generation, before: "the delivery result"),
                  var delivered = records[id]
            else {
                if delivery == .failed { discardUndeliveredFix(id, dispatched: record, before: before) }
                return
            }
            if delivery == .failed {
                delivered.retryFixDelivery(restoring: before, now: now())
                note(id, "couldn't deliver the fix turn; retrying")
            } else {
                note(id, ShepherdPresentation.activityLine(
                    before: before, decision: ShepherdDecision(record: record, action: .dispatchFix(fix)), request: request))
                delivered.deliveryFailures = nil
                delivered.deliveryRetryAt = nil
            }
            put(delivered)
        case .merge:
            let attempt = await merge(id, generation: generation, snapshot: snapshot, worktreePath: context.path)
            let outcome: ReviewMergeOutcome?
            switch attempt {
            case .abandoned:
                return
            case .redecided(let decision, let previous, let fresh, let freshRules, let freshProbe):
                // The fresh observation no longer says merge. Commit what the
                // policy said instead and act on it like any poll's decision.
                var next = decision.record
                if next.phase.isTerminal, next.finishedAt == nil {
                    next.finishedAt = now()
                }
                if next != previous {
                    next.updatedAt = now()
                    put(next)
                }
                snapshots[id] = fresh
                let redecided = bumpGeneration(id)
                await execute(
                    decision.action, for: id, generation: redecided, before: previous,
                    snapshot: fresh, rules: freshRules, context: context, probed: freshProbe
                )
                return
            case .finished(let result):
                outcome = result == .merged
                    ? await confirmedMergeOutcome(id, worktreePath: context.path)
                    : result
            }
            if outcome == nil {
                // No merge happened: the gate that said merge no longer holds
                // until the next decision re-proves it.
                gatePasses[id] = false
            }
            guard let latest = records[id] else { return }
            // A merge or queue entry happened whatever changed meanwhile, so
            // it is recorded on the current record. "Not merged" only puts
            // the record back to watching when nothing changed it.
            guard outcome != nil || generations[id] == generation else {
                shepherdLogger.debug("PR shepherd \(id.storageKey, privacy: .private) changed during a merge that did not happen")
                return
            }
            var next = ShepherdPolicy.applyMergeOutcome(outcome, to: latest, now: now())
            if next.phase.isTerminal, next.finishedAt == nil {
                next.finishedAt = now()
            }
            next.updatedAt = now()
            put(next)
            // Merged or queued: the next decision (if any) recomputes the gate.
            if outcome != nil {
                gatePasses[id] = nil
            }
            switch next.phase {
            case .merged:
                effects.notify(.merged(next, title: request.title))
                loops[id] = nil
                if probed.checkout == .onBranch { await archiveAfterMerge(id) }
            case .queued:
                effects.notify(.queued(next, title: request.title))
            default:
                let reason = loops[id]?.lastError ?? "the merge gate closed before merging"
                shepherdLogger.notice("PR shepherd did not merge \(id.storageKey, privacy: .private): \(reason, privacy: .public)")
            }
        case .notifyReady:
            effects.notify(.ready(record, title: request.title))
        case .finish(let outcome):
            loops[id] = nil
            switch outcome {
            case .merged:
                effects.notify(.merged(record, title: request.title))
                if probed.checkout == .onBranch { await archiveAfterMerge(id) }
            case .closed:
                effects.notify(.closed(record, title: request.title))
            }
        case .escalate(let reason):
            effects.notify(.escalated(record, reason, title: request.title))
        }
    }

    private func discardUndeliveredFix(_ id: ShepherdRecordID, dispatched: ShepherdRecord, before: ShepherdRecord) {
        guard var current = records[id], current.discardUndeliveredFix(dispatched, restoring: before, now: now()) else { return }
        put(current)
    }

    private enum MergeAttempt {
        /// The record was stopped, rebound or toggled while git was read:
        /// nothing was merged and nothing is recorded.
        case abandoned
        /// The policy, run again on fresh data, decided something other than
        /// merging. Nothing was merged; the decision is still to be committed.
        /// Never carries `.merge`.
        case redecided(
            ShepherdDecision, before: ShepherdRecord, snapshot: ReviewLoopSnapshot, rules: ShepherdRules, probed: Probed
        )
        /// Nil when the final checks or the provider declined the merge.
        case finished(ReviewMergeOutcome?)
    }

    /// Reads git again right before merging, as `RightPaneState.performMerge`
    /// does, so a commit or edit made since the probe can't slip through.
    /// Then fetches the request again and asks the policy once more on that
    /// fresh data (rules, reviewers on the head, the owner's state), since
    /// any of it may have changed since the decision; only a fresh `.merge`
    /// merges. `ReviewLoopState.merge` then re-reads the provider and re-runs
    /// the readiness gate.
    private func merge(
        _ id: ShepherdRecordID,
        generation: Int,
        snapshot: ReviewLoopSnapshot,
        worktreePath: URL
    ) async -> MergeAttempt {
        guard let loop = loops[id], let reviewedHead = snapshot.reviewRequest?.headSHA,
              let probing = records[id]
        else { return .finished(nil) }
        let fresh = try? await probe(probing, path: worktreePath)
        guard mayStillMerge(id, generation) else { return .abandoned }
        guard let fresh,
              fresh.local.branchName == snapshot.local.branchName,
              fresh.local.headSHA == reviewedHead,
              !fresh.local.hasWorkingTreeChanges,
              !fresh.local.hasStagedChanges,
              !fresh.local.needsPush
        else { return .finished(nil) }
        await loop.refresh(local: fresh.local, remotes: fresh.remotes)
        guard mayStillMerge(id, generation) else { return .abandoned }
        guard let effects,
              let latest = loop.snapshot,
              latest.errorMessage == nil,
              latest.providerAvailable,
              latest.providerAuthenticated,
              let request = latest.reviewRequest,
              ShepherdRecordID(worktreeID: id.worktreeID, request: request) == id
        else { return .finished(nil) }
        guard let rules = try? await effects.rules(id.worktreeID) else { return .finished(nil) }
        let reviewers = rules.requiredReviewers.isEmpty || request.state != .open
            ? nil
            : await headReviewers(
                for: latest,
                worktreePath: worktreePath,
                notBefore: records[id]?.headFirstSeenAt(of: request.headSHA)
            )
        guard mayStillMerge(id, generation), let owner = records[id]?.sessionID else { return .abandoned }
        let session = await effects.sessionState(owner, id.worktreeID)
        guard mayStillMerge(id, generation), let record = records[id] else { return .abandoned }
        // `decide` moves a `.merging` record back to watching before running
        // the rules, so it can return `.merge` again for this record.
        let observation = ShepherdObservation(
            snapshot: latest,
            headReviewers: reviewers,
            session: session,
            rules: rules,
            now: now(),
            reviewGate: reviewGate(record, checkout: fresh.checkout),
            checkout: fresh.checkout,
            worktreeHasOtherFix: hasOtherFix(besides: id, checkout: fresh.checkout)
        )
        let decision = ShepherdPolicy.decide(record, observation)
        gatePasses[id] = ShepherdPolicy.mergeGatePasses(decision.record, observation)
        guard decision.action == .merge else {
            return .redecided(decision, before: record, snapshot: latest, rules: rules, probed: fresh)
        }
        if decision.record != record {
            put(decision.record)
        }
        snapshots[id] = latest
        return .finished(await loop.merge(snapshot: latest) { [weak self] in
            self?.mayStillMerge(id, generation) ?? false
        })
    }

    /// A merge command that succeeded does not prove the request merged: a
    /// GitLab merge train accepts it and merges later. Only the provider
    /// reporting it merged finishes the record; still open or an unreadable
    /// request keeps it queued, polling until the provider says merged.
    private func confirmedMergeOutcome(_ id: ShepherdRecordID, worktreePath: URL) async -> ReviewMergeOutcome {
        guard let record = records[id], let provider = providerRegistry.provider(for: id.providerKind) else {
            return .queued
        }
        let request = try? await provider.reviewRequest(remote: record.remote, number: id.requestNumber, cwd: worktreePath)
        return request?.state == .merged ? .merged : .queued
    }

    /// The decision to merge still stands: same generation, still merging,
    /// auto-merge still on.
    private func mayStillMerge(_ id: ShepherdRecordID, _ generation: Int) -> Bool {
        guard isCurrent(id, generation, before: "merge"), let record = records[id] else { return false }
        return record.phase == .merging && record.autoMerge
    }

    /// Logs for at most `ShepherdPromptBuilder.maxCheckLogs` failing checks.
    /// A check whose log can't be read is left to the prompt's list of names.
    private func checkLogs(
        for fix: ShepherdFixRequest,
        request: ReviewRequest,
        remote: CodeHostRemote,
        worktreePath: URL
    ) async -> [ShepherdCheckLog] {
        guard !fix.failingChecks.isEmpty,
              let provider = providerRegistry.provider(for: remote.kind),
              let items = try? await provider.failedCheckEvidence(remote: remote, request: request, cwd: worktreePath)
        else { return [] }
        var logs: [ShepherdCheckLog] = []
        for check in fix.failingChecks.prefix(ShepherdPromptBuilder.maxCheckLogs) {
            // CI evidence items carry their check's id.
            guard let item = items.first(where: { $0.id == check.id }),
                  let detail = try? await provider.checkEvidenceDetail(
                      remote: remote, request: request, item: item, cwd: worktreePath
                  )
            else { continue }
            logs.append(ShepherdCheckLog(
                checkID: check.id,
                body: detail.body,
                isTruncated: detail.isTruncated,
                url: check.detailURL ?? item.providerURL
            ))
        }
        return logs
    }

    // MARK: - Transitions outside the policy

    /// Runs the archive-after-merge step for a merged record, unless the
    /// worktree still carries a request being shipped. Callers skip it when
    /// the merged branch is not the one checked out. A busy owner
    /// marks it pending so `turnCompleted` or the next `start()` tries again;
    /// archiving or any other answer (setting off, worktree gone) clears it.
    /// The app re-checks that the record is still this merged one right
    /// before archiving, since the owner's state is read asynchronously.
    private func archiveAfterMerge(_ id: ShepherdRecordID) async {
        guard let effects, let record = records[id], record.phase == .merged,
              !archivesInFlight.contains(id), effects.servesWorktree(id.worktreeID),
              // The worktree still carries another request being shipped.
              !records.values.contains(where: { $0.id.worktreeID == id.worktreeID && !$0.phase.isTerminal })
        else { return }
        archivesInFlight.insert(id)
        defer { archivesInFlight.remove(id) }
        let generation = generations[id]
        let isStillWanted: @MainActor () -> Bool = { [weak self] in
            guard let self, self.records[id]?.phase == .merged, self.generations[id] == generation else {
                shepherdLogger.debug("Abandoning the archive for PR shepherd \(id.storageKey, privacy: .private): the record changed")
                return false
            }
            return true
        }
        let result = await effects.archiveWorktreeIfAllowed(id.worktreeID, record.sessionID, isStillWanted)
        guard isStillWanted(), var latest = records[id] else { return }
        let pending: Bool? = result == .deferredBusy ? true : nil
        guard latest.archivePending != pending else { return }
        latest.archivePending = pending
        latest.updatedAt = now()
        put(latest)
    }

    private func retryPendingArchives(where matches: (ShepherdRecord) -> Bool) {
        guard effects != nil else { return }
        for record in records.values where record.archivePending == true && matches(record) {
            let id = record.id
            Task { @MainActor [weak self] in
                await self?.archiveAfterMerge(id)
            }
        }
    }

    /// The provider answered signed in, so a sign-in pause is over, even when
    /// this poll decides nothing (the worktree is on another branch, say).
    /// Other reasons are re-evaluated by the policy on the next good fetch.
    private func endAuthPause(_ id: ShepherdRecordID) {
        guard var record = records[id], record.phase == .paused else { return }
        record.phase = .watching
        record.updatedAt = now()
        put(record)
    }

    /// The provider CLI is missing or signed out. Pauses once, with one
    /// escalation; `endAuthPause` resumes the record on the next good fetch.
    private func pauseForAuth(_ id: ShepherdRecordID) {
        guard var record = records[id] else { return }
        failureCounts[id] = nil
        if case .escalated = record.phase {
            scheduleNext(record, checksPending: false)
            return
        }
        if record.phase != .paused {
            record.phase = .paused
            record.updatedAt = now()
            put(record)
            effects?.notify(.escalated(record, .authFailed, title: snapshots[id]?.reviewRequest?.title))
        }
        scheduleNext(record, checksPending: false)
    }

    private func update(_ id: ShepherdRecordID, _ change: (inout ShepherdRecord) -> Void) {
        guard var record = records[id], !record.phase.isTerminal else { return }
        change(&record)
        guard record != records[id] else { return }
        record.updatedAt = now()
        put(record)
        bumpGeneration(id)
        dueAt[id] = now()
        pump()
    }

    @discardableResult
    private func bumpGeneration(_ id: ShepherdRecordID) -> Int {
        lastGeneration += 1
        generations[id] = lastGeneration
        return lastGeneration
    }

    /// Whether an action captured at `generation` may still run. Logs at
    /// debug when it may not; the next poll re-evaluates the record.
    private func isCurrent(_ id: ShepherdRecordID, _ generation: Int, before step: String) -> Bool {
        guard records[id] != nil, generations[id] == generation else {
            shepherdLogger.debug("Abandoning \(step, privacy: .public) for PR shepherd \(id.storageKey, privacy: .private): the record changed")
            return false
        }
        return true
    }

    /// Appends `line` to the record's activity unless it repeats the last one.
    private func note(_ id: ShepherdRecordID, _ line: String?) {
        guard let line, activity[id]?.last?.text != line else { return }
        activity[id] = Array(((activity[id] ?? []) + [ShepherdActivityEntry(at: now(), text: line)])
            .suffix(ShepherdActivityEntry.limit))
        shepherdLogger.notice("PR shepherd \(id.storageKey, privacy: .private): \(line, privacy: .public)")
    }

    /// Starts or clears the record's hold clock, and notifies once when
    /// feedback has waited `ShepherdPolicy.heldNotifyAfter` on a busy owner.
    private func trackHold(_ id: ShepherdRecordID, _ decision: ShepherdDecision, title: String) {
        guard decision.hold == .ownerBusy else {
            heldSince[id] = nil
            heldNotified.remove(id)
            return
        }
        let since = heldSince[id] ?? now()
        if heldSince[id] == nil { heldSince[id] = since }
        guard now().timeIntervalSince(since) >= ShepherdPolicy.heldNotifyAfter,
              heldNotified.insert(id).inserted
        else { return }
        note(id, "still held after \(Int(ShepherdPolicy.heldNotifyAfter / 60)) min; notified you")
        effects?.notify(.held(decision.record, since: since, title: title))
    }

    // MARK: - Storage

    private func reviewLoop(for record: ShepherdRecord, path: URL) -> ReviewLoopState {
        if let loop = loops[record.id], loop.currentBaseBranch == record.baseBranch {
            return loop
        }
        let loop = ReviewLoopState(worktreePath: path, baseBranch: record.baseBranch, providerRegistry: providerRegistry)
        loops[record.id] = loop
        return loop
    }

    /// Whether this instance may change the worktree's records. Without
    /// effects nothing is decided, so everything counts as served.
    private func isServedHere(_ worktreeID: String) -> Bool {
        effects?.servesWorktree(worktreeID) ?? true
    }

    private func put(_ record: ShepherdRecord) {
        records[record.id] = record
        persist()
    }

    private func remove(_ id: ShepherdRecordID) {
        records[id] = nil
        snapshots[id] = nil
        gatePasses[id] = nil
        activity[id] = nil
        heldSince[id] = nil
        heldNotified.remove(id)
        loops[id] = nil
        dueAt[id] = nil
        failureCounts[id] = nil
        generations[id] = nil
        deliveringFix[id] = nil
        deliveringBind[id] = nil
        persist()
    }

    /// A fix prompt for `id` is still being prepared or delivered under the
    /// record's current generation.
    private func isDeliveringFix(_ id: ShepherdRecordID) -> Bool {
        guard let generation = deliveringFix[id] else { return false }
        return generations[id] == generation
    }

    private func load() {
        do {
            let result = try store.readIfExistsReportingRecovery(ReviewShepherdsFile.self, from: fileURL)
            if let recoveryError = result.recoveryError {
                // The store has already moved the unreadable file aside
                // (`review-shepherds.json.broken-<time>`) so it can be inspected.
                shepherdLogger.error(
                    "PR shepherd records were unreadable and were set aside: \(String(describing: recoveryError), privacy: .public)"
                )
            }
            guard let file = result.value else { return }
            let kept = ShepherdRecordRetention.prune(file.records, now: now())
            records = Dictionary(kept.map { ($0.id, $0) }) { lhs, rhs in lhs.updatedAt >= rhs.updatedAt ? lhs : rhs }
            if kept.count != file.records.count {
                persist()
            }
        } catch {
            shepherdLogger.error("Could not read PR shepherd records: \(String(describing: error), privacy: .public)")
        }
    }

    private func persist() {
        let file = ReviewShepherdsFile(records: records.values.sorted { $0.createdAt < $1.createdAt })
        do {
            try store.write(file, to: fileURL)
        } catch {
            shepherdLogger.error("Could not save PR shepherd records: \(String(describing: error), privacy: .public)")
        }
    }
}
