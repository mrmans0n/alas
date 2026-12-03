import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures

private let tabReviewLogger = Logger(subsystem: "io.nlopez.alas", category: "ReviewTabReviewer")

/// Agent reviews started from review tabs. Owns one `ReviewTabReviewRecord`
/// per review session, persisted in `tab-reviews.json`, and runs its rounds:
/// read the tab's target, run a read-only reviewer on it, and file the
/// findings and verdict in the tab's own session. `effects` (installed by
/// `AlasCoreContext`) reach git, the reviewer and the review stores.
@MainActor
@Observable
public final class ReviewTabReviewer {
    public struct Context: Sendable {
        public let worktreePath: URL
        public let isRemote: Bool
        public let projectSettings: ProjectCodeReviewSettings?

        public init(worktreePath: URL, isRemote: Bool, projectSettings: ProjectCodeReviewSettings?) {
            self.worktreePath = worktreePath
            self.isRemote = isRemote
            self.projectSettings = projectSettings
        }
    }

    /// One reviewer turn.
    public struct Run: Sendable {
        public let sessionID: ReviewSessionID
        public let worktreeID: String
        public let reviewer: ResolvedReviewer
        public let code: CodeReviewSubject.Code
        public let prompt: String
        /// Called with the reviewer's session once it runs, so "Open session"
        /// can show the review in progress.
        public let sessionStarted: @MainActor @Sendable (_ sessionID: String) -> Void
    }

    /// A round's result for the tab's session.
    public struct Filing: Sendable {
        public let sessionID: ReviewSessionID
        public let reviewerLabel: String
        public let result: CodeReviewResult
        public let findingIDs: [String]
        public let namespace: CodeReviewFileNamespace
    }

    public struct Effects {
        /// Nil when the worktree is gone.
        public var context: @MainActor (_ worktreeID: String) -> Context?
        public var settings: @MainActor () -> CodeReviewSettings
        /// Nil when the agent isn't installed, enabled or ACP-capable; else
        /// "Codex · gpt-5.2", or "Codex" for its default model.
        public var agentLabel: @MainActor (_ reviewer: ResolvedReviewer) -> String?
        public var reviewSession: @MainActor (_ id: ReviewSessionID) -> ReviewSessionRecord?
        public var comments: @MainActor (_ id: ReviewSessionID) -> [ReviewDraftComment]
        public var subject: @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> CodeReviewSubject
        public var revision: @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> String
        /// Throws when a file exists but can't be read.
        public var instructions: @MainActor (_ path: URL, _ project: String?) async throws -> CodeReviewInstructions
        public var runReviewer: @MainActor (Run) async -> CodeReviewTurnOutcome
        public var discardReviewer: @MainActor (_ worktreeID: String, _ sessionID: String) async -> Void
        public var removeCheckout: @MainActor (_ id: ReviewSessionID) async -> Void
        public var file: @MainActor (Filing) throws -> Void

        public init(
            context: @escaping @MainActor (_ worktreeID: String) -> Context?,
            settings: @escaping @MainActor () -> CodeReviewSettings,
            agentLabel: @escaping @MainActor (_ reviewer: ResolvedReviewer) -> String?,
            reviewSession: @escaping @MainActor (_ id: ReviewSessionID) -> ReviewSessionRecord?,
            comments: @escaping @MainActor (_ id: ReviewSessionID) -> [ReviewDraftComment],
            subject: @escaping @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> CodeReviewSubject,
            revision: @escaping @MainActor (_ target: ReviewSessionTarget, _ worktreePath: URL) async throws -> String,
            instructions: @escaping @MainActor (_ path: URL, _ project: String?) async throws -> CodeReviewInstructions,
            runReviewer: @escaping @MainActor (Run) async -> CodeReviewTurnOutcome,
            discardReviewer: @escaping @MainActor (_ worktreeID: String, _ sessionID: String) async -> Void,
            removeCheckout: @escaping @MainActor (_ id: ReviewSessionID) async -> Void,
            file: @escaping @MainActor (Filing) throws -> Void
        ) {
            self.context = context
            self.settings = settings
            self.agentLabel = agentLabel
            self.reviewSession = reviewSession
            self.comments = comments
            self.subject = subject
            self.revision = revision
            self.instructions = instructions
            self.runReviewer = runReviewer
            self.discardReviewer = discardReviewer
            self.removeCheckout = removeCheckout
            self.file = file
        }
    }

    @ObservationIgnored public var effects: Effects?
    public private(set) var records: [ReviewSessionID: ReviewTabReviewRecord] = [:]

    @ObservationIgnored private let store: any PersistenceStoreProtocol
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var started = false
    /// Bumped by every run and cancel; a round's result counts only while
    /// its record keeps the generation it started with.
    @ObservationIgnored private var generations: [ReviewSessionID: Int] = [:]
    @ObservationIgnored private var lastGeneration = 0
    @ObservationIgnored private var roundTasks: [ReviewSessionID: Task<Void, Never>] = [:]
    /// Rounds and reviewer cleanups in flight, for `settle()`.
    @ObservationIgnored private var inFlight: [UUID: Task<Void, Never>] = [:]

    public init(
        store: any PersistenceStoreProtocol,
        fileURL: URL = Paths.tabReviewsFile,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.store = store
        self.fileURL = fileURL
        self.now = now
        load()
    }

    public func record(for id: ReviewSessionID) -> ReviewTabReviewRecord? {
        records[id]
    }

    /// The checkouts a tab reviewer may still be using, for Ship's prune to keep.
    public var liveCheckoutKeys: Set<ReviewCheckoutKey> {
        Set(records.values.filter { $0.phase.isReviewing || $0.reviewerSessionID != nil }.map { .tab($0.sessionID) })
    }

    // MARK: - Lifecycle

    /// Once per run, from the app only: a run Alas quit during is stopped,
    /// not restarted, and a record whose review session is gone is dropped.
    /// Reviewer sessions from before do not survive a restart. A round
    /// started in this run before `start()` is left running.
    public func start() {
        guard !started else { return }
        started = true
        let current = now()
        for (id, var record) in records where roundTasks[id] == nil {
            if effects?.reviewSession(id) == nil {
                records[id] = nil
                continue
            }
            if record.phase.isReviewing {
                record.phase = .stopped(.interrupted)
                record.updatedAt = current
            }
            record.reviewerSessionID = nil
            records[id] = record
        }
        persist()
    }

    public func stop() {
        started = false
        for id in Array(roundTasks.keys) {
            endRound(id)
        }
    }

    public func settle() async {
        while let task = inFlight.values.first {
            await task.value
        }
    }

    // MARK: - Controls

    /// Runs a round; does nothing while one runs. `fallbackAgentID` is
    /// what `.sameAsSession` resolves to now.
    public func review(_ id: ReviewSessionID, worktreeID: String, fallbackAgentID: String) {
        var record = records[id] ?? ReviewTabReviewRecord(sessionID: id, worktreeID: worktreeID, now: now())
        guard !record.phase.isReviewing else { return }
        record.fallbackAgentID = fallbackAgentID
        run(record)
    }

    /// Runs a stopped round again with the reviewer it resolved to.
    public func retry(_ id: ReviewSessionID) {
        guard let record = records[id], !record.phase.isReviewing else { return }
        run(record)
    }

    private func run(_ record: ReviewTabReviewRecord) {
        var record = record
        let id = record.sessionID
        record.phase = .reviewing(startedAt: now())
        record.updatedAt = now()
        put(record)
        roundTasks[id]?.cancel()
        let generation = bumpGeneration(id)
        roundTasks[id] = spawn { [weak self] in
            await self?.runRound(id, generation: generation)
        }
    }

    /// Stops a running round and ends its reviewer; its result, should one
    /// still arrive, is ignored.
    public func cancel(_ id: ReviewSessionID) {
        guard var record = records[id] else { return }
        endRound(id)
        record.phase = .idle
        record.updatedAt = now()
        dropReviewer(&record)
        put(record)
    }

    public func setReviewer(_ choice: ReviewerChoice?, for id: ReviewSessionID, worktreeID: String) {
        var record = records[id] ?? ReviewTabReviewRecord(sessionID: id, worktreeID: worktreeID, now: now())
        record.reviewer = choice
        record.updatedAt = now()
        put(record)
    }

    /// The revision `target` is at now, to compare with the latest round's;
    /// nil when it can't be read.
    public func currentRevision(of target: ReviewSessionTarget) async -> String? {
        guard let effects, let context = effects.context(target.worktreeID) else { return nil }
        return try? await effects.revision(target, context.worktreePath)
    }

    // MARK: - Rounds

    private struct PreparedRound {
        let reviewer: ResolvedReviewer
        let label: String
        let subject: CodeReviewSubject
        let diff: CodeReviewDiff
        let prompt: String
    }

    private func runRound(_ id: ReviewSessionID, generation: Int) async {
        guard let effects, let record = records[id] else { return }
        let prepared: PreparedRound
        switch await prepareRound(record, effects: effects) {
        case let .failure(stop):
            finish(id, generation: generation, stop: stop)
            return
        case let .success(value):
            prepared = value
        }
        guard isCurrent(id, generation), let current = records[id] else { return }

        let outcome = await effects.runReviewer(Run(
            sessionID: id, worktreeID: current.worktreeID, reviewer: prepared.reviewer,
            code: prepared.subject.code, prompt: prepared.prompt,
            sessionStarted: { [weak self] sessionID in
                guard let self, isCurrent(id, generation), var running = records[id],
                      running.reviewerSessionID != sessionID
                else { return }
                running.reviewerSessionID = sessionID
                put(running)
            }
        ))
        guard isCurrent(id, generation), var reviewed = records[id] else {
            // A cancel or a newer run took over; a session this turn created is nobody's.
            if let sessionID = outcome.sessionID, sessionID != records[id]?.reviewerSessionID {
                await effects.discardReviewer(record.worktreeID, sessionID)
            }
            return
        }
        if let sessionID = outcome.sessionID, sessionID != reviewed.reviewerSessionID {
            reviewed.reviewerSessionID = sessionID
            put(reviewed)
        }

        let result: CodeReviewResult
        switch outcome {
        case let .failed(_, reason):
            finish(id, generation: generation, stop: .failed(reason))
            return
        case let .finished(_, finalText):
            guard case let .success(parsed) = CodeReviewResultParser.parse(finalText, diff: prepared.diff) else {
                finish(id, generation: generation, stop: .failed("the reviewer returned no result"))
                return
            }
            result = parsed
        }

        let findingIDs = result.findings.map { _ in UUID().uuidString }
        do {
            try effects.file(Filing(
                sessionID: id, reviewerLabel: prepared.label, result: result,
                findingIDs: findingIDs, namespace: prepared.subject.namespace
            ))
        } catch {
            finish(id, generation: generation, stop: .failed("couldn't file the findings: \(error.localizedDescription)"))
            return
        }
        reviewed.rounds.append(ReviewTabReviewRound(
            number: (reviewed.rounds.last?.number ?? 0) + 1, revision: prepared.subject.revision,
            verdict: result.verdict, reviewerLabel: prepared.label, reviewedAt: now()
        ))
        if reviewed.rounds.count > ReviewTabReviewRecord.roundHistoryLimit {
            reviewed.rounds.removeFirst(reviewed.rounds.count - ReviewTabReviewRecord.roundHistoryLimit)
        }
        reviewed.phase = .idle
        reviewed.updatedAt = now()
        // A tab review has no next push to wait for: its reviewer and checkout
        // end with the round, so nothing outlives the review.
        dropReviewer(&reviewed)
        put(reviewed)
        roundTasks[id] = nil
    }

    /// Everything a round reads before the reviewer runs.
    private func prepareRound(_ record: ReviewTabReviewRecord, effects: Effects) async -> Result<PreparedRound, ReviewTabReviewStop> {
        guard let session = effects.reviewSession(record.sessionID) else { return .failure(.failed("the review session is gone")) }
        guard let context = effects.context(record.worktreeID) else { return .failure(.failed("the worktree is gone")) }
        let reviewer = ReviewerResolver.resolve(
            ship: record.reviewer, project: context.projectSettings, global: effects.settings(), ownerAgentID: record.fallbackAgentID
        )
        guard !reviewer.agentID.isEmpty else { return .failure(.failed("no reviewer agent is set")) }
        guard let label = effects.agentLabel(reviewer) else { return .failure(.failed("\(reviewer.agentID) isn't available")) }
        let instructions: CodeReviewInstructions
        do {
            instructions = try await effects.instructions(context.worktreePath, context.projectSettings?.instructions)
        } catch {
            return .failure(.instructionsUnreadable(CodeReviewInstructionsResolver.unreadableDescription(error)))
        }
        let subject: CodeReviewSubject
        do {
            subject = try await effects.subject(session.target, context.worktreePath)
        } catch {
            return .failure(.failed(error.localizedDescription))
        }
        let agentComments = effects.comments(record.sessionID).filter(\.effectiveAuthor.isAgent)
        let round = (record.rounds.last?.number ?? 0) + 1
        let diff = CodeReviewDiff(rawDiff: subject.rawDiff)
        let readsElsewhere: Bool = if case .commit = subject.code { context.isRemote } else { false }
        let prompt = CodeReviewPromptBuilder.build(CodeReviewPromptInput(
            globalPrompt: effects.settings().prompt,
            instructions: instructions,
            purpose: .review,
            subject: "\(subject.description) Round \(round).",
            diff: diff,
            earlierFindings: agentComments.filter(\.isActive).map(Self.finding),
            dismissedFindings: agentComments.filter { $0.state == .dismissed }.map(Self.finding),
            workingDirectoryDiffers: readsElsewhere
        ))
        return .success(PreparedRound(reviewer: reviewer, label: label, subject: subject, diff: diff, prompt: prompt))
    }

    static func finding(_ comment: ReviewDraftComment) -> CodeReviewEarlierFinding {
        CodeReviewEarlierFinding(
            id: comment.id, path: comment.path, line: comment.normalizedLineRange?.lowerBound, body: comment.bodyMarkdown,
            replies: comment.allReplies.map { "\($0.author.displayName): \($0.bodyMarkdown)" }
        )
    }

    private func finish(_ id: ReviewSessionID, generation: Int, stop: ReviewTabReviewStop) {
        guard isCurrent(id, generation), var record = records[id] else { return }
        record.phase = .stopped(stop)
        record.updatedAt = now()
        dropReviewer(&record)
        put(record)
        roundTasks[id] = nil
    }

    private func endRound(_ id: ReviewSessionID) {
        roundTasks[id]?.cancel()
        roundTasks[id] = nil
        bumpGeneration(id)
    }

    /// Ends the reviewer session and removes its checkout, unless a new
    /// round started in between and needs the checkout.
    private func dropReviewer(_ record: inout ReviewTabReviewRecord) {
        let id = record.sessionID
        let worktreeID = record.worktreeID
        let sessionID = record.reviewerSessionID
        record.reviewerSessionID = nil
        spawn { [weak self] in
            if let sessionID { await self?.effects?.discardReviewer(worktreeID, sessionID) }
            guard let self, let effects else { return }
            if records[id]?.phase.isReviewing == true { return }
            await effects.removeCheckout(id)
        }
    }

    @discardableResult
    private func bumpGeneration(_ id: ReviewSessionID) -> Int {
        lastGeneration += 1
        generations[id] = lastGeneration
        return lastGeneration
    }

    private func isCurrent(_ id: ReviewSessionID, _ generation: Int) -> Bool {
        records[id] != nil && generations[id] == generation
    }

    @discardableResult
    private func spawn(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            await body()
            self?.inFlight[token] = nil
        }
        inFlight[token] = task
        return task
    }

    // MARK: - Storage

    private func put(_ record: ReviewTabReviewRecord) {
        records[record.sessionID] = record
        persist()
    }

    /// Reads without writing back: a headless host that builds this reviewer
    /// but never starts it leaves the app's file alone.
    private func load() {
        do {
            let result = try store.readIfExistsReportingRecovery(ReviewTabReviewsFile.self, from: fileURL)
            if let recoveryError = result.recoveryError {
                tabReviewLogger.error(
                    "Tab review records were unreadable and were set aside: \(String(describing: recoveryError), privacy: .public)"
                )
            }
            guard let file = result.value else { return }
            records = Dictionary(file.records.map { ($0.sessionID, $0) }) { lhs, rhs in lhs.updatedAt >= rhs.updatedAt ? lhs : rhs }
        } catch {
            tabReviewLogger.error("Could not read tab review records: \(String(describing: error), privacy: .public)")
        }
    }

    private func persist() {
        let file = ReviewTabReviewsFile(records: records.values.sorted { $0.createdAt < $1.createdAt })
        do {
            try store.write(file, to: fileURL)
        } catch {
            tabReviewLogger.error("Could not save tab review records: \(String(describing: error), privacy: .public)")
        }
    }
}
