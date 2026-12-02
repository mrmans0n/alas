import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform

/// Identity of one shepherded review request. v1 excludes Workspace
/// checkouts, so the owner is always the worktree (`SessionOwnerID` is not
/// Codable, which is why it isn't stored here).
public struct ShepherdRecordID: Hashable, Codable, Sendable {
    public let worktreeID: String
    public let providerKind: CodeHostKind
    public let host: String
    public let repositorySlug: String
    public let requestNumber: Int

    public init(worktreeID: String, providerKind: CodeHostKind, host: String, repositorySlug: String, requestNumber: Int) {
        self.worktreeID = worktreeID
        self.providerKind = providerKind
        self.host = host
        self.repositorySlug = repositorySlug
        self.requestNumber = requestNumber
    }

    public init(worktreeID: String, request: ReviewRequest) {
        self.init(
            worktreeID: worktreeID,
            providerKind: request.provider,
            host: request.remote.host,
            repositorySlug: request.remote.repositorySlug,
            requestNumber: request.number
        )
    }

    public var storageKey: String {
        "\(worktreeID)|\(providerKind.rawValue)|\(host)|\(repositorySlug)|\(requestNumber)"
    }
}

public enum ShepherdEscalation: String, Codable, Equatable, Sendable {
    case attemptsExhausted, noProgress, deliveryFailed, ownerGone, authFailed
}

public enum ShepherdOutcome: String, Codable, Equatable, Sendable {
    case merged, closed
}

/// A bind context still needs delivery. Retries rebuild the prompt from fresh
/// provider data and rules, rather than replaying stale instructions.
public struct ShepherdBindDelivery: Codable, Equatable, Sendable {
    public let id: UUID
    public var failures: Int
    public var retryAt: Date

    public init(now: Date) {
        id = UUID()
        failures = 0
        retryAt = now
    }

    public mutating func failed(at now: Date) {
        failures = min(failures + 1, 6)
        retryAt = now.addingTimeInterval(ShepherdSchedule.backoff(afterFailures: failures))
    }
}

public enum ShepherdPhase: Codable, Equatable, Sendable {
    case watching
    /// Prompt delivered; the turn is queued or running.
    case fixing(dispatchedAt: Date)
    case awaitingPush(turnEndedAt: Date, pollsWithoutProgress: Int)
    case merging
    /// In a merge queue; polling continues until the provider reports merged.
    case queued
    case escalated(ShepherdEscalation)
    /// Provider auth failed; resumes on the next successful fetch.
    case paused
    case merged
    case closed

    public var isTerminal: Bool {
        switch self {
        case .merged, .closed: true
        default: false
        }
    }

    /// Records that offer a manual Resume. Recoverable reasons can also resume automatically.
    public var isResumable: Bool {
        switch self {
        case .escalated, .paused: true
        default: false
        }
    }
}

public struct ShepherdFingerprint: Codable, Equatable, Sendable {
    public let headSHA: String
    public let hasConflict: Bool
    /// Sorted.
    public let failingCheckIDs: [String]
    /// Sorted `"<thread id>#<latest trusted comment id>"` entries for
    /// actionable threads from trusted reviewers only.
    public let threadIDs: [String]

    public init(headSHA: String, hasConflict: Bool, failingCheckIDs: [String], threadIDs: [String]) {
        self.headSHA = headSHA
        self.hasConflict = hasConflict
        self.failingCheckIDs = failingCheckIDs
        self.threadIDs = threadIDs
    }
}

public struct ShepherdRecord: Codable, Equatable, Sendable {
    public let id: ShepherdRecordID
    public var sessionID: String
    public var remote: CodeHostRemote
    public var branch: String
    public var baseBranch: String
    public var autoFix: Bool
    public var autoMerge: Bool
    public var phase: ShepherdPhase
    public var lastDispatchedFingerprint: ShepherdFingerprint?
    /// Sorted ids of the viewer's comments in the dispatched threads at
    /// dispatch time, so a later viewer comment reads as the agent's reply.
    /// Nil in records saved before this field existed. Cleared with the
    /// fingerprint.
    public var viewerCommentIDsAtDispatch: [String]?
    /// Sorted thread revisions (`"<thread id>#<latest trusted comment id>"`)
    /// the agent answered with a reply; they are not dispatched again until
    /// a trusted reviewer comments. Nil means none, including records saved
    /// before this field existed.
    public var handledThreadRevisions: [String]?
    public var fixAttempts: Int
    /// Attempts per unresolved problem, independent of commit SHA or CI run ID.
    /// Nil in older records, whose aggregate count is migrated conservatively.
    public var problemAttempts: [String: Int]?
    /// The original dispatch time, retained across idle waits and delivery
    /// rollback so a late result can be matched to the same fix attempt.
    public var lastFixDispatchedAt: Date?
    /// Definite delivery failures are retried without spending a fix attempt.
    public var deliveryFailures: Int?
    public var deliveryRetryAt: Date?
    /// Separate from fix delivery: a clean PR also needs its bind context.
    public var pendingBindDelivery: ShepherdBindDelivery?
    /// Fix prompts per unresolved problem before escalating. Nil in records saved before
    /// this field existed; read it through `fixAttemptBudget`.
    public var maxFixAttempts: Int?
    public var lastSeenHeadSHA: String?
    /// Consecutive polls that saw `lastSeenHeadSHA` with no pending or
    /// unknown check,
    /// capped at `ShepherdPolicy.requiredStablePolls`.
    public var stableHeadPolls: Int
    /// When the policy first saw `lastSeenHeadSHA`. A head that reports no
    /// checks counts as green only `ShepherdPolicy.noChecksGracePeriod` after
    /// this, because its CI may not have registered yet. Nil while no head
    /// is known, including records saved before this field existed.
    public var headFirstSeenAt: Date?
    public var notifiedReadyHeadSHA: String?
    public var finishedAt: Date?
    /// The request merged while its owner session was busy, so the
    /// archive-after-merge step waits for that session's turn to end (or the
    /// next launch). Nil otherwise, including records saved before this field.
    public var archivePending: Bool?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: ShepherdRecordID,
        sessionID: String,
        remote: CodeHostRemote,
        branch: String,
        baseBranch: String,
        autoFix: Bool,
        autoMerge: Bool,
        maxFixAttempts: Int = ShepherdDefaults.defaultMaxFixAttempts,
        now: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.remote = remote
        self.branch = branch
        self.baseBranch = baseBranch
        self.autoFix = autoFix
        self.autoMerge = autoMerge
        self.phase = .watching
        self.lastDispatchedFingerprint = nil
        self.viewerCommentIDsAtDispatch = nil
        self.handledThreadRevisions = nil
        self.fixAttempts = 0
        self.maxFixAttempts = ShepherdDefaults.clampedFixAttempts(maxFixAttempts)
        self.lastSeenHeadSHA = nil
        self.stableHeadPolls = 0
        self.headFirstSeenAt = nil
        self.notifiedReadyHeadSHA = nil
        self.finishedAt = nil
        self.createdAt = now
        self.updatedAt = now
    }

    public var owner: SessionOwnerID { .worktree(id.worktreeID) }

    public var fixAttemptBudget: Int { maxFixAttempts ?? ShepherdDefaults.defaultMaxFixAttempts }

    public var nextDeliveryRetryAt: Date? { pendingBindDelivery?.retryAt ?? deliveryRetryAt }

    /// Explicit Resume or a new owner grants a fresh allowance.
    public mutating func resetFixTracking() {
        fixAttempts = 0
        problemAttempts = nil
        lastDispatchedFingerprint = nil
        viewerCommentIDsAtDispatch = nil
        lastFixDispatchedAt = nil
        deliveryFailures = nil
        deliveryRetryAt = nil
    }

    /// Only called after delivery definitively failed. The queue did not accept
    /// the prompt, so another attempt is safe after the capped backoff.
    public mutating func retryDelivery(after now: Date, preservingPhase: Bool = false) {
        let failures = min((deliveryFailures ?? 0) + 1, 6)
        deliveryFailures = failures
        deliveryRetryAt = now.addingTimeInterval(ShepherdSchedule.backoff(afterFailures: failures))
        if !preservingPhase { phase = .watching }
        updatedAt = now
    }

    public mutating func retryFixDelivery(restoring previous: ShepherdRecord, now: Date) {
        fixAttempts = previous.fixAttempts
        problemAttempts = previous.problemAttempts
        lastDispatchedFingerprint = previous.lastDispatchedFingerprint
        viewerCommentIDsAtDispatch = previous.viewerCommentIDsAtDispatch
        lastFixDispatchedAt = previous.lastFixDispatchedAt
        retryDelivery(after: now)
    }

    /// A rebind or toggle can supersede delivery while retaining its optimistic
    /// dispatch fields. Undo only that unsent fix, preserving newer settings,
    /// ownership changes, explicit resumes, and independently dispatched work.
    @discardableResult
    public mutating func discardUndeliveredFix(
        _ dispatched: ShepherdRecord,
        restoring previous: ShepherdRecord,
        now: Date
    ) -> Bool {
        guard sessionID == dispatched.sessionID,
              lastDispatchedFingerprint == dispatched.lastDispatchedFingerprint,
              lastFixDispatchedAt == dispatched.lastFixDispatchedAt,
              fixAttempts == dispatched.fixAttempts,
              problemAttempts == dispatched.problemAttempts
        else { return false }
        fixAttempts = previous.fixAttempts
        problemAttempts = previous.problemAttempts
        lastDispatchedFingerprint = previous.lastDispatchedFingerprint
        viewerCommentIDsAtDispatch = previous.viewerCommentIDsAtDispatch
        lastFixDispatchedAt = previous.lastFixDispatchedAt
        switch phase {
        case .fixing, .awaitingPush: phase = .watching
        default: break
        }
        updatedAt = now
        return true
    }

    /// Sets the budget, clamped to `ShepherdDefaults.fixAttemptRange`. A record
    /// that escalated for running out of attempts goes back to watching when
    /// the new budget leaves room for another, keeping the attempts it used.
    public mutating func setFixAttemptBudget(_ budget: Int) {
        maxFixAttempts = ShepherdDefaults.clampedFixAttempts(budget)
        if phase == .escalated(.attemptsExhausted), fixAttempts < fixAttemptBudget {
            phase = .watching
        }
    }

    /// When the policy first saw `headSHA`: the lower bound for timestamped
    /// review evidence on that head. Nil for any head other than the one this
    /// record has seen, including a new head the policy has not recorded yet.
    public func headFirstSeenAt(of headSHA: String?) -> Date? {
        guard let headSHA, headSHA == lastSeenHeadSHA else { return nil }
        return headFirstSeenAt
    }
}

public enum ShepherdSessionState: Equatable, Sendable {
    case idle, busy, archived, missing
}

/// One line of a record's recent activity.
public struct ShepherdActivityEntry: Equatable, Sendable {
    public static let limit = 20
    public let at: Date
    public let text: String

    public init(at: Date, text: String) {
        self.at = at
        self.text = text
    }
}
