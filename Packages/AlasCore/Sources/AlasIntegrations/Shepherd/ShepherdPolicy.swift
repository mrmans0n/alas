import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform

/// The problems one fix turn is asked to address, ordered conflict, checks,
/// threads.
public struct ShepherdFixRequest: Equatable, Sendable {
    public let hasConflict: Bool
    public let failingChecks: [ReviewCheck]
    /// Actionable threads whose head comment is from a trusted reviewer.
    public let threads: [ReviewThread]

    public init(hasConflict: Bool, failingChecks: [ReviewCheck], threads: [ReviewThread]) {
        self.hasConflict = hasConflict
        self.failingChecks = failingChecks
        self.threads = threads
    }

    public var isEmpty: Bool { !hasConflict && failingChecks.isEmpty && threads.isEmpty }

    public func fingerprint(headSHA: String) -> ShepherdFingerprint {
        ShepherdFingerprint(
            headSHA: headSHA,
            hasConflict: hasConflict,
            failingCheckIDs: failingChecks.map(\.id).sorted(),
            threadIDs: threadRevisions
        )
    }

    /// Sorted `"<thread id>#<latest trusted comment id>"` entries, so a new
    /// trusted comment in a thread counts as new feedback.
    var threadRevisions: [String] {
        threads.map(Self.revision(of:)).sorted()
    }

    static func revision(of thread: ReviewThread) -> String {
        let latest = thread.comments.last { $0.authorTrust == .trusted }?.id ?? ""
        return "\(thread.id)#\(latest)"
    }

    /// Provider check IDs often contain a run URL, which changes on every
    /// rerun. A workflow and check name identify the problem across runs.
    static func problemID(of check: ReviewCheck) -> String {
        let workflow = check.workflow ?? ""
        return "check:\(workflow.utf8.count):\(workflow):\(check.name)"
    }

    var problemIDs: [String] {
        (hasConflict ? ["conflict"] : [])
            + failingChecks.map(Self.problemID(of:))
            + threadRevisions.map { "thread:\($0)" }
    }
}

public enum ShepherdAction: Equatable, Sendable {
    case wait
    case dispatchFix(ShepherdFixRequest)
    case merge
    case notifyReady
    case finish(ShepherdOutcome)
    case escalate(ShepherdEscalation)
}

/// Review before push state for one request. Nil means the lever is off.
public struct ShepherdReviewGate: Equatable, Sendable {
    /// Heads that came back clean or that the user allowed.
    public var passedSHAs: Set<String>
    /// A round runs or findings wait for the owner.
    public var reviewing: Bool

    public init(passedSHAs: Set<String>, reviewing: Bool) {
        self.passedSHAs = passedSHAs
        self.reviewing = reviewing
    }
}

public struct ShepherdObservation: Equatable, Sendable {
    /// Has `local` and `reviewRequest`.
    public let snapshot: ReviewLoopSnapshot
    /// Nil when not fetched or the fetch failed; the gate then fails closed
    /// whenever the rules require reviewers.
    public let headReviewers: Set<String>?
    public let session: ShepherdSessionState
    public let rules: ShepherdRules
    public let now: Date
    /// Nil when review before push is off.
    public let reviewGate: ShepherdReviewGate?
    public let checkout: ShepherdCheckout
    /// A fix turn is out for another request in the worktree, whoever owns
    /// it. A worktree has one branch checked out at a time, so this one's
    /// fix waits its turn.
    public let worktreeHasOtherFix: Bool

    public init(
        snapshot: ReviewLoopSnapshot,
        headReviewers: Set<String>?,
        session: ShepherdSessionState,
        rules: ShepherdRules,
        now: Date,
        reviewGate: ShepherdReviewGate? = nil,
        checkout: ShepherdCheckout = .onBranch,
        worktreeHasOtherFix: Bool = false
    ) {
        self.checkout = checkout
        self.worktreeHasOtherFix = worktreeHasOtherFix
        self.snapshot = snapshot
        self.headReviewers = headReviewers
        self.session = session
        self.rules = rules
        self.now = now
        self.reviewGate = reviewGate
    }
}

/// Where the worktree stands relative to the request's branch. A session can
/// ship several branches from one worktree, so the request being decided is
/// not always the one checked out; `snapshot.local` then describes the
/// request's branch from its own ref.
public enum ShepherdCheckout: Equatable, Sendable {
    case onBranch
    /// Another branch is checked out. A fix turn has to switch branches,
    /// which uncommitted edits (`isDirty`) would be carried into or block.
    case elsewhere(isDirty: Bool)
}

/// Why the policy answered `.wait` although the request has work for the
/// session or a fix turn is outstanding.
public enum ShepherdHold: Equatable, Sendable {
    /// Problems are waiting, but the owner is busy with something else.
    case ownerBusy
    case deliveringContext
    case deliveryRetry(at: Date)
    case reviewBeforePush
    /// A fix turn ended and its checks have not finished.
    case checksRunning
    /// The provider's answer is partial, so the fix turn can't be judged.
    case incompleteData
    /// A fix turn ended without a push or a reply.
    case idleGrace(until: Date)
    /// Problems are waiting behind a fix turn for another request in the
    /// worktree.
    case otherFix
    /// Problems are waiting, but another branch is checked out with
    /// uncommitted edits.
    case dirtyCheckout
}

public struct ShepherdDecision: Equatable, Sendable {
    public let record: ShepherdRecord
    public let action: ShepherdAction
    /// Nil unless `action` is `.wait` for one of the `ShepherdHold` reasons.
    public let hold: ShepherdHold?

    public init(record: ShepherdRecord, action: ShepherdAction, hold: ShepherdHold? = nil) {
        self.record = record
        self.action = action
        self.hold = hold
    }
}

/// Pure decision logic for one shepherd poll. Runs only after a successful
/// provider fetch; fetch errors are the poller's business.
public enum ShepherdPolicy {
    public static let idleGracePeriod: TimeInterval = 5 * 60
    /// How long feedback may wait on a busy owner before the user hears.
    public static let heldNotifyAfter: TimeInterval = 15 * 60
    public static let requiredStablePolls = 2
    /// A head that reports no checks at all may just not have its CI
    /// registered yet, so the empty list counts as green only this long
    /// after the policy first saw the head.
    public static let noChecksGracePeriod: TimeInterval = 15 * 60

    public static func decide(_ record: ShepherdRecord, _ observation: ShepherdObservation) -> ShepherdDecision {
        guard !record.phase.isTerminal,
              let request = observation.snapshot.reviewRequest,
              request.number == record.id.requestNumber
        else { return ShepherdDecision(record: record, action: .wait) }

        var next = record
        var hold: ShepherdHold?
        let action = evaluate(&next, hold: &hold, request: request, observation: observation)
        if next != record { next.updatedAt = observation.now }
        return ShepherdDecision(record: next, action: action, hold: action == .wait ? hold : nil)
    }

    /// The dispatchable problems. Threads whose current revision is in
    /// `handled` (the agent already answered that feedback) are left out.
    public static func problems(in request: ReviewRequest, handled: [String]) -> ShepherdFixRequest {
        let handled = Set(handled)
        return ShepherdFixRequest(
            hasConflict: request.mergeState == .dirty,
            // Partial CI results never trigger a fix.
            failingChecks: hasIncompleteChecks(request)
                ? [] : request.checks.filter { $0.bucket == .fail || $0.bucket == .cancel },
            threads: trustedThreads(in: request).filter { !handled.contains(ShepherdFixRequest.revision(of: $0)) }
        )
    }

    /// The existing readiness gate, plus required reviewers on the current
    /// head, a head that has stayed put with complete checks for
    /// `requiredStablePolls` polls, and, when the head reports no checks,
    /// `noChecksGracePeriod` since it was first seen. Never bypassed.
    public static func mergeGatePasses(_ record: ShepherdRecord, _ observation: ShepherdObservation) -> Bool {
        guard record.pendingBindDelivery == nil,
              ReviewReadinessModel.canMergeReviewRequest(snapshot: observation.snapshot),
              let request = observation.snapshot.reviewRequest
        else { return false }
        return headGatePasses(
            record, request: request, rules: observation.rules,
            headReviewers: observation.headReviewers, now: observation.now,
            reviewGate: observation.reviewGate
        )
    }

    /// The half of `mergeGatePasses` that the shepherd's own state decides: a
    /// head that stayed put with complete checks for `requiredStablePolls`
    /// polls, the no-checks grace period, and required reviewers on that head.
    public static func headGatePasses(
        _ record: ShepherdRecord,
        request: ReviewRequest,
        rules: ShepherdRules,
        headReviewers: Set<String>?,
        now: Date,
        reviewGate: ShepherdReviewGate? = nil
    ) -> Bool {
        guard let head = request.headSHA,
              record.lastSeenHeadSHA == head,
              record.stableHeadPolls >= requiredStablePolls,
              !awaitingFirstChecks(record, request: request, now: now)
        else { return false }
        // Review before push: only a head that passed review can merge.
        if let reviewGate, !reviewGate.passedSHAs.contains(head) { return false }
        let required = rules.requiredReviewers
        guard !required.isEmpty else { return true }
        guard let headReviewers else { return false }
        return required.allSatisfy { headReviewers.contains($0.lowercased()) }
    }

    /// Applied by the service after executing `.merge`. A nil outcome (head
    /// moved, gate no longer passes, provider error) returns the record to
    /// `watching` and makes it re-prove head stability.
    public static func applyMergeOutcome(
        _ outcome: ReviewMergeOutcome?,
        to record: ShepherdRecord,
        now: Date
    ) -> ShepherdRecord {
        var next = record
        switch outcome {
        case .merged:
            next.pendingBindDelivery = nil
            next.phase = .merged
            next.finishedAt = now
        case .queued:
            next.phase = .queued
        case nil:
            next.phase = .watching
            next.stableHeadPolls = 0
        }
        next.updatedAt = now
        return next
    }

    // MARK: - Rules

    private static func evaluate(
        _ record: inout ShepherdRecord,
        hold: inout ShepherdHold?,
        request: ReviewRequest,
        observation: ShepherdObservation
    ) -> ShepherdAction {
        let now = observation.now

        // Rule 1: terminal.
        switch request.state {
        case .merged:
            record.pendingBindDelivery = nil
            record.phase = .merged
            record.finishedAt = now
            return .finish(.merged)
        case .closed:
            record.pendingBindDelivery = nil
            record.phase = .closed
            record.finishedAt = now
            return .finish(.closed)
        case .open:
            break
        }

        let headUnchanged = request.headSHA != nil && request.headSHA == record.lastSeenHeadSHA
        updateHeadStability(&record, request: request, now: now)
        pruneHandled(&record, request: request)
        let problems = Self.problems(in: request, handled: record.handledThreadRevisions ?? [])
        let conclusive = isConclusive(request, for: record.lastDispatchedFingerprint)
        let cleared = isCleared(request, problems: problems, conclusive: conclusive)
        reconcileAttempts(&record, request: request, problems: problems, now: now)

        // A merge attempt interrupted by a quit, or a merge queue the
        // provider no longer reports, falls back to watching. A provider
        // without merge-queue reporting (a GitLab merge train) can accept a
        // merge that lands later: that holds while the head stands, no check
        // failed or was cancelled (a stopped train) and nothing else needs the
        // session (a conflict after the target moved, a new trusted thread),
        // so the record is not merged a second time.
        switch record.phase {
        case .merging:
            record.phase = .watching
        case .queued:
            // New feedback for the session beats waiting: a fix push takes the
            // request out of the queue anyway.
            if request.isInMergeQueue, problems.isEmpty { return .wait }
            let trainStopped = request.worstCheckBucket == .fail || request.worstCheckBucket == .cancel
            if !request.isMergeQueueEnabled, headUnchanged, !trainStopped, problems.isEmpty { return .wait }
            record.phase = .watching
        default:
            break
        }

        // Rule 2: escalated or paused.
        switch record.phase {
        case .paused:
            record.phase = .watching
        case .escalated(let reason):
            switch reason {
            case .noProgress:
                // Older versions stopped here after three polls. Recover the
                // outstanding fix without granting another attempt allowance.
                record.phase = .awaitingPush(turnEndedAt: now, pollsWithoutProgress: 0)
            case .deliveryFailed:
                record.retryDelivery(after: now)
            case .ownerGone:
                guard observation.session != .archived, observation.session != .missing else { return .wait }
                record.phase = .watching
            case .attemptsExhausted:
                guard cleared || record.fixAttempts < record.fixAttemptBudget else { return .wait }
                record.phase = .watching
            case .authFailed:
                record.phase = .watching
            }
        default:
            break
        }

        // Rule 3: auto-fix off skips straight to the merge rules.
        if record.autoFix {
            if let action = fixRules(&record, hold: &hold, request: request, problems: problems, conclusive: conclusive,
                                     cleared: cleared, observation: observation) {
                return action
            }
        } else {
            switch record.phase {
            case .fixing, .awaitingPush: record.phase = .watching
            default: break
            }
        }

        return mergeRules(&record, request: request, observation: observation)
    }

    /// Rules 4 to 7. Nil means "continue to rule 8".
    private static func fixRules(
        _ record: inout ShepherdRecord,
        hold: inout ShepherdHold?,
        request: ReviewRequest,
        problems: ShepherdFixRequest,
        conclusive: Bool,
        cleared: Bool,
        observation: ShepherdObservation
    ) -> ShepherdAction? {
        // Rules 4 and 5: owner.
        switch observation.session {
        case .archived, .missing:
            record.phase = .escalated(.ownerGone)
            return .escalate(.ownerGone)
        case .busy:
            if case .awaitingPush = record.phase {
                // A foreground result can leave background work running. Start
                // a new idle grace only after that work has actually finished.
                record.phase = .fixing(dispatchedAt: record.lastFixDispatchedAt ?? observation.now)
            }
            if record.phase == .watching, !problems.isEmpty { hold = .ownerBusy }
            return .wait
        case .idle:
            break
        }
        if record.pendingBindDelivery != nil {
            hold = .deliveringContext
            return .wait
        }
        if let retryAt = record.deliveryRetryAt, observation.now < retryAt {
            hold = .deliveryRetry(at: retryAt)
            return .wait
        }

        // Rule 6: fix turn settled. Covers a normal turn end and a turn lost
        // to an app restart.
        if case .fixing = record.phase {
            record.phase = .awaitingPush(turnEndedAt: observation.now, pollsWithoutProgress: 0)
        }
        var problems = problems
        if case .awaitingPush(let turnEndedAt, _) = record.phase {
            // Review before push owns the fix's commits until it pushes or
            // hands findings back; the owner's quiet turn is not a miss.
            if observation.reviewGate?.reviewing == true {
                hold = .reviewBeforePush
                return .wait
            }
            if hasIncompleteChecks(request) || awaitingFirstChecks(record, request: request, now: observation.now) {
                // Reruns can outlive a foreground turn, including review-only
                // fixes. Waiting is not an ineffective fix attempt.
                record.phase = .awaitingPush(turnEndedAt: observation.now, pollsWithoutProgress: 0)
                hold = .checksRunning
                return .wait
            }
            let replied = repliedRevisions(record, problems: problems)
            if !replied.isEmpty || madeProgress(record, request: request, problems: problems, cleared: cleared) {
                // The turn is over. The agent answered the replied threads;
                // rule 7 drops the fingerprint, so everything else that
                // survives goes out again as the next attempt.
                record.phase = .watching
                if !replied.isEmpty {
                    record.handledThreadRevisions = Set(record.handledThreadRevisions ?? []).union(replied).sorted()
                    problems = Self.problems(in: request, handled: record.handledThreadRevisions ?? [])
                }
            } else if !conclusive {
                // Incomplete data about what was dispatched can hide the
                // problems; neither progress nor a miss.
                hold = .incompleteData
                return .wait
            } else if observation.now.timeIntervalSince(turnEndedAt) < idleGracePeriod {
                record.phase = .awaitingPush(turnEndedAt: turnEndedAt, pollsWithoutProgress: 0)
                hold = .idleGrace(until: turnEndedAt.addingTimeInterval(idleGracePeriod))
                return .wait
            }
            // A genuinely idle fix gets another bounded turn automatically.
            // Never reset its allowance merely because a new SHA appeared.
        }

        // Rule 7: problems. No fix turn is outstanding here, so a fingerprint
        // left over from an earlier turn (a pause, auto-fix toggled, an older
        // record) never holds back the problems in front of us.
        reconcileAttempts(&record, request: request, problems: problems, now: observation.now)
        record.lastDispatchedFingerprint = nil
        record.viewerCommentIDsAtDispatch = nil
        if problems.isEmpty {
            if isCleared(request, problems: problems, conclusive: isConclusive(request, for: nil)),
               !awaitingFirstChecks(record, request: request, now: observation.now) {
                record.fixAttempts = 0
            }
            return nil
        }
        if record.fixAttempts >= record.fixAttemptBudget {
            record.phase = .escalated(.attemptsExhausted)
            return .escalate(.attemptsExhausted)
        }
        if observation.worktreeHasOtherFix {
            record.phase = .watching
            hold = .otherFix
            return .wait
        }
        if observation.checkout == .elsewhere(isDirty: true) {
            record.phase = .watching
            hold = .dirtyCheckout
            return .wait
        }
        record.phase = .fixing(dispatchedAt: observation.now)
        var attempts = record.problemAttempts ?? [:]
        for id in Set(problems.problemIDs) { attempts[id, default: 0] += 1 }
        record.problemAttempts = attempts
        record.fixAttempts = attempts.values.max() ?? 0
        record.lastFixDispatchedAt = observation.now
        record.deliveryRetryAt = nil
        record.lastDispatchedFingerprint = problems.fingerprint(headSHA: request.headSHA ?? "")
        record.viewerCommentIDsAtDispatch = problems.threads
            .flatMap(\.comments)
            .filter(\.viewerDidAuthor)
            .map(\.id)
            .sorted()
        return .dispatchFix(problems)
    }

    /// Rules 8 to 10.
    private static func mergeRules(
        _ record: inout ShepherdRecord,
        request: ReviewRequest,
        observation: ShepherdObservation
    ) -> ShepherdAction {
        guard mergeGatePasses(record, observation) else { return .wait }
        if record.autoMerge {
            record.phase = .merging
            return .merge
        }
        guard record.notifiedReadyHeadSHA != request.headSHA else { return .wait }
        record.notifiedReadyHeadSHA = request.headSHA
        return .notifyReady
    }

    // MARK: - Helpers

    /// Drop counts only when their own dimension is conclusive. In particular,
    /// disappearing failures while a rerun is pending do not grant a new budget.
    private static func reconcileAttempts(
        _ record: inout ShepherdRecord,
        request: ReviewRequest,
        problems: ShepherdFixRequest,
        now: Date
    ) {
        var attempts = record.problemAttempts ?? [:]
        if record.problemAttempts == nil, record.fixAttempts > 0 {
            if let previous = record.lastDispatchedFingerprint {
                if previous.hasConflict { attempts["conflict"] = record.fixAttempts }
                for revision in previous.threadIDs { attempts["thread:\(revision)"] = record.fixAttempts }
                if !previous.failingCheckIDs.isEmpty {
                    // Old records know run IDs, not stable check identities.
                    // Attribute their count conservatively to outstanding CI.
                    attempts["legacy-check"] = record.fixAttempts
                }
            } else {
                for id in problems.problemIDs { attempts[id] = record.fixAttempts }
                if attempts.isEmpty { attempts["legacy"] = record.fixAttempts }
            }
        }
        if let count = attempts["legacy-check"] {
            for check in request.checks where check.bucket != .pass && check.bucket != .skipping {
                let id = ShepherdFixRequest.problemID(of: check)
                attempts[id] = max(attempts[id] ?? 0, count)
            }
        }
        if let count = attempts["legacy"] {
            for id in problems.problemIDs { attempts[id] = max(attempts[id] ?? 0, count) }
        }
        let checkIDs = Set(request.checks.filter { $0.bucket != .pass && $0.bucket != .skipping }
            .map(ShepherdFixRequest.problemID(of:)))
        let threadIDs = Set(problems.threadRevisions.map { "thread:\($0)" })
        attempts = attempts.filter { id, _ in
            if id == "legacy" {
                return !isConclusive(request, for: record.lastDispatchedFingerprint)
                    || awaitingFirstChecks(record, request: request, now: now)
            }
            if id == "legacy-check" {
                return hasIncompleteChecks(request) || awaitingFirstChecks(record, request: request, now: now)
            }
            if id == "conflict" { return request.mergeState == .unknown || request.mergeState == .dirty }
            if id.hasPrefix("check:") {
                return hasIncompleteChecks(request) || awaitingFirstChecks(record, request: request, now: now) || checkIDs.contains(id)
            }
            return !request.areThreadsComplete || threadIDs.contains(id)
        }
        record.problemAttempts = attempts
        record.fixAttempts = attempts.values.max() ?? 0
    }

    /// Pending or unclassified: the check may still turn out to fail.
    private static func hasIncompleteChecks(_ request: ReviewRequest) -> Bool {
        request.checks.contains { $0.bucket == .pending || $0.bucket == .unknown }
    }

    /// No checks reported on a head first seen less than
    /// `noChecksGracePeriod` ago (or never): its CI may not have registered
    /// yet, so the empty list proves nothing.
    private static func awaitingFirstChecks(_ record: ShepherdRecord, request: ReviewRequest, now: Date) -> Bool {
        guard request.checks.isEmpty else { return false }
        guard let firstSeen = record.headFirstSeenAt else { return true }
        return now.timeIntervalSince(firstSeen) < noChecksGracePeriod
    }

    /// Actionable threads whose head comment is from a trusted reviewer.
    private static func trustedThreads(in request: ReviewRequest) -> [ReviewThread] {
        request.threads.filter { $0.isActionable && $0.headAuthorTrust == .trusted }
    }

    /// Problems conclusively gone. Failures hide behind incomplete checks,
    /// so this always needs complete checks, whatever was dispatched.
    private static func isCleared(_ request: ReviewRequest, problems: ShepherdFixRequest, conclusive: Bool) -> Bool {
        conclusive && problems.isEmpty && !hasIncompleteChecks(request)
    }

    /// Whether the observation is complete for every dimension that was
    /// dispatched: checks, conflict and threads. With nothing dispatched,
    /// all three must be complete.
    private static func isConclusive(_ request: ReviewRequest, for dispatched: ShepherdFingerprint?) -> Bool {
        let checksComplete = !hasIncompleteChecks(request)
        let mergeabilityKnown = request.mergeState != .unknown
        guard let dispatched else {
            return checksComplete && mergeabilityKnown && request.areThreadsComplete
        }
        return (dispatched.failingCheckIDs.isEmpty || checksComplete)
            && (!dispatched.hasConflict || mergeabilityKnown)
            && (dispatched.threadIDs.isEmpty || request.areThreadsComplete)
    }

    /// Forgets handled revisions that no longer exist (thread resolved,
    /// outdated or deleted), judged only on a complete thread list.
    private static func pruneHandled(_ record: inout ShepherdRecord, request: ReviewRequest) {
        guard request.areThreadsComplete, let handled = record.handledThreadRevisions else { return }
        let present = Set(trustedThreads(in: request).map(ShepherdFixRequest.revision(of:)))
        let kept = handled.filter(present.contains)
        if kept != handled { record.handledThreadRevisions = kept.isEmpty ? nil : kept }
    }

    /// Same head with complete checks counts up; an incomplete check or a new
    /// head starts over. Capped so a stable record stays equal across polls.
    /// A new head also restarts the no-checks clock; a record saved before
    /// the clock existed starts it on this poll.
    private static func updateHeadStability(_ record: inout ShepherdRecord, request: ReviewRequest, now: Date) {
        let checksComplete = !hasIncompleteChecks(request)
        guard let head = request.headSHA else {
            record.lastSeenHeadSHA = nil
            record.stableHeadPolls = 0
            record.headFirstSeenAt = nil
            return
        }
        if head == record.lastSeenHeadSHA {
            record.stableHeadPolls = checksComplete
                ? min(record.stableHeadPolls + 1, requiredStablePolls)
                : 0
            if record.headFirstSeenAt == nil { record.headFirstSeenAt = now }
        } else {
            record.lastSeenHeadSHA = head
            record.headFirstSeenAt = now
            record.stableHeadPolls = checksComplete ? 1 : 0
        }
    }

    /// Progress after a fix turn, judged against the dispatched fingerprint:
    /// a new provider head, a dispatched check or conflict conclusively gone,
    /// a changed set of trusted thread revisions (only additions when the
    /// thread list is partial), or problems conclusively cleared. Agent
    /// replies are `repliedRevisions`.
    private static func madeProgress(
        _ record: ShepherdRecord,
        request: ReviewRequest,
        problems: ShepherdFixRequest,
        cleared: Bool
    ) -> Bool {
        guard let dispatched = record.lastDispatchedFingerprint else { return true }
        if cleared { return true }
        if (request.headSHA ?? "") != dispatched.headSHA { return true }
        if !hasIncompleteChecks(request) {
            let failing = Set(problems.failingChecks.map(\.id))
            if dispatched.failingCheckIDs.contains(where: { !failing.contains($0) }) { return true }
        }
        if dispatched.hasConflict, request.mergeState != .unknown, !problems.hasConflict { return true }
        let current = Set(problems.threadRevisions)
        let previous = Set(dispatched.threadIDs)
        return request.areThreadsComplete ? current != previous : !current.isSubset(of: previous)
    }

    /// Revisions of dispatched threads that gained a viewer comment that did
    /// not exist at dispatch: the agent answered them. Records saved before
    /// reply tracking never count a reply.
    private static func repliedRevisions(_ record: ShepherdRecord, problems: ShepherdFixRequest) -> [String] {
        guard let dispatched = record.lastDispatchedFingerprint,
              let known = record.viewerCommentIDsAtDispatch.map(Set.init)
        else { return [] }
        let previous = Set(dispatched.threadIDs)
        return problems.threads.compactMap { thread in
            let revision = ShepherdFixRequest.revision(of: thread)
            guard previous.contains(revision),
                  thread.comments.contains(where: { $0.viewerDidAuthor && !known.contains($0.id) })
            else { return nil }
            return revision
        }
    }
}
