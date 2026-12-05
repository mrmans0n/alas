import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform

/// The toolbar pill's state, shared with the Changes drawer and the popover.
/// The app maps each case to an SF Symbol and a theme color. Raw values go
/// over the wire in host session summaries, so keep them stable.
public enum ShepherdBadgeState: String, Equatable, Sendable {
    /// No record and no request: the pill offers Ship with agent.
    case noRequest
    /// A request exists but this session does not shepherd it.
    case unshepherded
    /// Checks running, watching, waiting for a push or on reviewers.
    case waiting
    case fixing
    /// Review before push runs on the head before Alas pushes it.
    case reviewing
    case ready
    case merging
    case queued
    /// Escalated, paused, or failing with auto-fix off.
    case attention
    case merged
    case closed

    /// The pill runs the AI beam while the shepherd is acting on the request.
    public var isActive: Bool {
        switch self {
        case .fixing, .merging: true
        default: false
        }
    }

    /// What a worktree row says after the request's number. Nil hides the
    /// shepherd; a nil note shows the number alone. `loud` words a shepherd
    /// that needs the user.
    public func rowWording(loud: String) -> (note: String?, isLoud: Bool)? {
        switch self {
        case .waiting: (nil, false)
        case .fixing: ("agent fixing", false)
        case .reviewing: ("reviewing", false)
        case .ready: ("ready to merge", false)
        case .merging: ("merging", false)
        case .queued: ("in merge queue", false)
        case .attention: (loud, true)
        case .merged, .closed, .noRequest, .unshepherded: nil
        }
    }
}

public struct ShepherdPresentation: Equatable, Sendable {
    public let badge: ShepherdBadgeState
    /// "#2041" or "!2041"; nil with neither a record nor a request.
    public let number: String?
    /// "#2041 · fixing unit-tests"
    public let tooltip: String
    /// The phase part of the tooltip, without the number.
    public let phaseLine: String

    public init(badge: ShepherdBadgeState, number: String?, tooltip: String, phaseLine: String) {
        self.badge = badge
        self.number = number
        self.tooltip = tooltip
        self.phaseLine = phaseLine
    }

    /// `mergeGatePasses` should come from `ShepherdPolicy.mergeGatePasses`
    /// so the badge agrees with what the policy would do. `review` is the
    /// review before push line for the record's head, if any.
    public static func make(
        record: ShepherdRecord?,
        request: ReviewRequest?,
        mergeGatePasses: Bool,
        review: ShipReviewLine? = nil,
        heldSince: Date? = nil,
        now: Date = Date()
    ) -> ShepherdPresentation {
        guard let record else {
            let line = "not shepherded"
            guard let request else {
                return ShepherdPresentation(badge: .noRequest, number: nil, tooltip: "Ship with agent", phaseLine: line)
            }
            let number = "\(request.provider.reviewRequestNumberPrefix)\(request.number)"
            return ShepherdPresentation(badge: .unshepherded, number: number, tooltip: "\(number) · \(line)", phaseLine: line)
        }
        let (badge, line) = reviewState(record: record, review: review)
            ?? state(record: record, request: request, mergeGatePasses: mergeGatePasses, heldSince: heldSince, now: now)
        let number = "\(record.id.providerKind.reviewRequestNumberPrefix)\(record.id.requestNumber)"
        return ShepherdPresentation(badge: badge, number: number, tooltip: "\(number) · \(line)", phaseLine: line)
    }

    /// Review before push outranks the shepherd's own phase while a round
    /// runs or after it stopped.
    private static func reviewState(record: ShepherdRecord, review: ShipReviewLine?) -> (ShepherdBadgeState, String)? {
        guard let review, !record.phase.isTerminal else { return nil }
        switch review.tone {
        case .running: return (.reviewing, "reviewing before the push")
        case .stopped: return (.attention, "needs attention: \(review.text.prefix(1).lowercased())\(review.text.dropFirst())")
        case .clean, .findings: return nil
        }
    }

    private static func state(
        record: ShepherdRecord,
        request: ReviewRequest?,
        mergeGatePasses: Bool,
        heldSince: Date?,
        now: Date
    ) -> (ShepherdBadgeState, String) {
        if !record.phase.isTerminal, !record.phase.isResumable,
           let line = bindDeliveryLine(record.pendingBindDelivery) { return (.waiting, line) }
        switch record.phase {
        case .merged: return (.merged, "merged")
        case .closed: return (.closed, "closed")
        case .escalated(let reason): return (.attention, "needs attention: \(text(for: reason))")
        case .paused: return (.attention, "paused: provider sign-in failed")
        case .fixing: return (.fixing, fixingLine(record: record, request: request))
        case .awaitingPush(let ended, _):
            if let line = checkWaitLine(request) { return (.waiting, line) }
            return (.waiting, "waiting for a push; automatic follow-up at \(retryTime(ended.addingTimeInterval(ShepherdPolicy.idleGracePeriod)))")
        case .merging: return (.merging, "merging")
        case .queued: return (.queued, "in merge queue")
        case .watching: break
        }
        if let retryAt = record.nextDeliveryRetryAt {
            return (.waiting, "retrying chat delivery at \(retryTime(retryAt))")
        }
        if mergeGatePasses { return (.ready, "ready to merge") }
        guard let request else { return (.waiting, "watching") }
        let problems = ShepherdPolicy.problems(in: request, handled: record.handledThreadRevisions ?? [])
        let what = summary(
            hasConflict: problems.hasConflict,
            checkNames: problems.failingChecks.map(\.name),
            threadCount: problems.threads.count
        )
        // Held feedback outranks running checks: CI must not hide a thread
        // the agent hasn't seen.
        if record.autoFix, let heldSince, !problems.isEmpty {
            let held = now.timeIntervalSince(heldSince)
            let line = "held \(Int(held / 60)) min: session busy, \(what) not sent yet"
            return (held >= ShepherdPolicy.heldNotifyAfter ? .attention : .waiting, line)
        }
        if request.checks.contains(where: { $0.bucket == .pending }) { return (.waiting, "checks running") }
        guard !problems.isEmpty else { return (.waiting, "watching") }
        guard record.autoFix else { return (.attention, "auto-fix off: \(what)") }
        return (.waiting, "needs a fix: \(what)")
    }

    /// What one poll decided, for the popover's activity list; nil when the
    /// poll has nothing to tell (watching a clean request, a fix turn still
    /// running). The same state gives the same line, so the list can skip
    /// repeats.
    public static func activityLine(
        before: ShepherdRecord,
        decision: ShepherdDecision,
        request: ReviewRequest?
    ) -> String? {
        let record = decision.record
        func waiting() -> String {
            guard let request else { return "feedback" }
            let problems = ShepherdPolicy.problems(in: request, handled: record.handledThreadRevisions ?? [])
            return summary(
                hasConflict: problems.hasConflict,
                checkNames: problems.failingChecks.map(\.name),
                threadCount: problems.threads.count
            )
        }
        switch decision.action {
        case .dispatchFix(let fix):
            let what = summary(
                hasConflict: fix.hasConflict, checkNames: fix.failingChecks.map(\.name), threadCount: fix.threads.count
            )
            return "sent a fix turn (attempt \(record.fixAttempts) of \(record.fixAttemptBudget)): \(what)"
        case .merge: return "merging"
        case .notifyReady: return "ready to merge"
        case .finish(let outcome): return outcome.rawValue
        case .escalate(let reason): return "needs attention: \(text(for: reason))"
        case .wait: break
        }
        switch decision.hold {
        case .ownerBusy: return "held: the session is busy, \(waiting()) not sent yet"
        case .deliveringContext: return "delivering Ship context"
        case .deliveryRetry(let at): return "couldn't reach the session; retrying at \(retryTime(at))"
        case .reviewBeforePush: return "fix turn ended; reviewing before the push"
        case .checksRunning: return "fix turn ended; waiting for checks"
        case .incompleteData: return "fix turn ended; the provider's answer is incomplete"
        case .idleGrace(let until): return "fix turn ended with no push or reply; follow-up at \(retryTime(until))"
        case .otherFix: return "held: another fix turn is using this worktree, \(waiting()) not sent yet"
        case .dirtyCheckout: return "held: another branch has uncommitted changes, \(waiting()) not sent yet"
        case nil: break
        }
        if case .escalated(let reason) = record.phase, before.phase == record.phase {
            return "needs attention: \(text(for: reason))"
        }
        return nil
    }

    private static func fixingLine(record: ShepherdRecord, request: ReviewRequest?) -> String {
        guard let fingerprint = record.lastDispatchedFingerprint else { return "fixing" }
        let names = fingerprint.failingCheckIDs.map { id in
            request?.checks.first(where: { $0.id == id })?.name ?? id
        }
        let what = summary(
            hasConflict: fingerprint.hasConflict,
            checkNames: names,
            threadCount: fingerprint.threadIDs.count
        )
        return what.isEmpty ? "fixing" : "fixing \(what)"
    }

    private static func retryTime(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    private static func bindDeliveryLine(_ pending: ShepherdBindDelivery?) -> String? {
        guard let pending else { return nil }
        return pending.failures == 0 ? "delivering Ship context" : "retrying chat delivery at \(retryTime(pending.retryAt))"
    }

    private static func checkWaitLine(_ request: ReviewRequest?) -> String? {
        if request?.checks.contains(where: { $0.bucket == .pending }) == true { return "checks running" }
        if request?.checks.contains(where: { $0.bucket == .unknown }) == true { return "waiting for check status" }
        return nil
    }

    private static func summary(hasConflict: Bool, checkNames: [String], threadCount: Int) -> String {
        var parts: [String] = []
        if hasConflict { parts.append("merge conflict") }
        parts += checkNames
        if threadCount > 0 { parts.append(threadCount == 1 ? "1 review thread" : "\(threadCount) review threads") }
        return parts.joined(separator: ", ")
    }

    private static func text(for escalation: ShepherdEscalation) -> String {
        switch escalation {
        case .attemptsExhausted: "fix attempts used up"
        case .noProgress: "no progress after a fix turn"
        case .deliveryFailed: "couldn't reach the session"
        case .ownerGone: "session is gone"
        case .authFailed: "provider sign-in failed"
        }
    }

    /// The pill for a gg stack. `requests` are the shepherd's latest reads by
    /// number; `gatePasses` is `StackShepherdPolicy`'s ready gate. Without a
    /// record the pill offers Ship stack.
    public static func make(
        stack record: StackShepherdRecord?,
        requests: [Int: ReviewRequest],
        gatePasses: Bool
    ) -> ShepherdPresentation {
        guard let record else {
            return ShepherdPresentation(badge: .noRequest, number: nil, tooltip: "Ship stack", phaseLine: "not shepherded")
        }
        let open = record.openEntries
        let count = open.isEmpty ? record.entries.count : open.count
        let label = record.remote.kind == .gitlab ? "MR" : "PR"
        let number = "\(count) \(label)\(count == 1 ? "" : "s")"
        let (badge, line) = stackState(record: record, requests: requests, gatePasses: gatePasses)
        return ShepherdPresentation(
            badge: badge, number: number,
            tooltip: "gg stack \(record.id.stackName) · \(number) · \(line)", phaseLine: line
        )
    }

    private static func stackState(
        record: StackShepherdRecord,
        requests: [Int: ReviewRequest],
        gatePasses: Bool
    ) -> (ShepherdBadgeState, String) {
        if !record.phase.isTerminal, !record.phase.isResumable,
           let line = bindDeliveryLine(record.pendingBindDelivery) { return (.waiting, line) }
        switch record.phase {
        case .merged: return (.merged, "landed")
        case .closed: return (.closed, "closed")
        case .escalated(let reason): return (.attention, "needs attention: \(text(for: reason))")
        case .paused: return (.attention, "paused: provider sign-in failed")
        case .fixing: return (.fixing, "fixing \(entryList(record.openEntries.filter { if case .fixing = $0.shepherd.phase { true } else { false } }))")
        case .awaitingPush(let ended, _):
            for entry in record.openEntries {
                if let line = checkWaitLine(requests[entry.requestNumber]) { return (.waiting, line) }
            }
            return (.waiting, "waiting for stack_ship; automatic follow-up at \(retryTime(ended.addingTimeInterval(ShepherdPolicy.idleGracePeriod)))")
        case .merging, .queued, .watching: break
        }
        if let retryAt = record.nextDeliveryRetryAt {
            return (.waiting, "retrying chat delivery at \(retryTime(retryAt))")
        }
        if let landedIDs = record.landedEntryIDs {
            let landed = entryList(record.entries.filter { landedIDs.contains($0.entryID) })
            return record.autoFix
                ? (.waiting, "\(landed) landed: waiting for stack_ship to restack")
                : (.attention, "auto-fix off: \(landed) landed, restack with stack_ship")
        }
        if gatePasses { return (.ready, "ready to land") }
        let open = record.openEntries
        let openRequests = open.compactMap { requests[$0.requestNumber] }
        guard !openRequests.isEmpty else { return (.waiting, "watching") }
        let needingFix = open.filter { entry in
            guard let request = requests[entry.requestNumber] else { return false }
            return !ShepherdPolicy.problems(in: request, handled: entry.shepherd.handledThreadRevisions ?? []).isEmpty
        }
        if !needingFix.isEmpty {
            let which = entryList(needingFix)
            return record.autoFix ? (.waiting, "needs a fix: \(which)") : (.attention, "auto-fix off: \(which)")
        }
        if openRequests.contains(where: { $0.checks.contains { $0.bucket == .pending } }) {
            return (.waiting, "checks running")
        }
        return (.waiting, "watching")
    }

    /// "entry 2" or "entries 1, 3".
    private static func entryList(_ entries: [StackShepherdEntry]) -> String {
        let positions = entries.map { String($0.position) }
        return positions.count == 1 ? "entry \(positions[0])" : "entries \(positions.joined(separator: ", "))"
    }
}

/// The one action the Ship popover offers a session that doesn't shepherd a
/// request yet, shared with the `/ship` composer command.
public enum ShepherdShipAction: Equatable, Sendable {
    /// This session already shepherds the request ("#7" or "!7").
    case shepherding(number: String)
    /// Bind this open request to the session, taking it over from another
    /// session if one shepherds it.
    case adopt(ReviewRequest)
    /// Ask the session to open a request on this host.
    case create(CodeHostKind)
    /// Ship can't run now; the reason says why.
    case unavailable(String)

    /// `otherRecord` is a live record another session in the worktree owns;
    /// `request` must be that record's request when there is one.
    public static func resolve(
        record: ShepherdRecord?,
        otherRecord: ShepherdRecord?,
        request: ReviewRequest?,
        snapshot: ReviewLoopSnapshot?,
        isBusy: Bool,
        isLoading: Bool = false
    ) -> ShepherdShipAction {
        if let record {
            return .shepherding(number: "\(record.id.providerKind.reviewRequestNumberPrefix)\(record.id.requestNumber)")
        }
        if otherRecord != nil {
            guard let request else { return .unavailable("Waiting for the PR status") }
            return .adopt(request)
        }
        if let request, request.state == .open { return .adopt(request) }
        if let reason = createUnavailableReason(isBusy: isBusy, snapshot: snapshot, isLoading: isLoading) {
            return .unavailable(reason)
        }
        // A nil remote has a reason above.
        return snapshot?.remote.map { .create($0.kind) } ?? .unavailable("This branch has no GitHub or GitLab remote.")
    }

    /// Why Ship with agent is unavailable, or nil when it can run.
    public static func createUnavailableReason(isBusy: Bool, snapshot: ReviewLoopSnapshot?, isLoading: Bool) -> String? {
        if isBusy { return "Wait for the current turn to finish." }
        guard let snapshot else {
            return isLoading ? "Checking the code host…" : "Couldn't read this branch's code host."
        }
        guard let remote = snapshot.remote else { return "This branch has no GitHub or GitLab remote." }
        let cli = remote.kind == .github ? "gh" : "glab"
        if !snapshot.providerAvailable { return "\(cli) isn't installed. Install it with brew install \(cli)." }
        if !snapshot.providerAuthenticated { return "\(cli) isn't signed in. Run \(cli) auth login." }
        return nil
    }

    /// Whether the toolbar pill should stand out: its popover leads to an
    /// action that can run now. Taking over another session's request can
    /// once its request has loaded, and adopting an open request always can;
    /// Ship with agent needs an idle session and, when `snapshot` is known, a
    /// usable code host. An unknown snapshot counts as usable because the
    /// popover checks again before it acts.
    public static func invitesShip(
        record: ShepherdRecord?,
        otherRecord: ShepherdRecord?,
        request: ReviewRequest?,
        snapshot: ReviewLoopSnapshot?,
        isBusy: Bool
    ) -> Bool {
        guard record == nil else { return false }
        if otherRecord != nil { return request != nil }
        if request?.state == .open { return true }
        if isBusy { return false }
        guard let snapshot else { return true }
        return createUnavailableReason(isBusy: false, snapshot: snapshot, isLoading: false) == nil
    }
}

/// Whether an agent's reply ends by offering what Ship does: opening a pull
/// or merge request, or committing and pushing the work. The composer then
/// offers `/ship`, so the request goes through Ship rather than a plain "yes"
/// the agent would act on outside it.
public enum ShepherdShipOffer {
    public static func isOffered(in agentText: String) -> Bool {
        let paragraph = agentText
            .components(separatedBy: "\n\n")
            .last { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        // The closing clause: the last sentence, after any ";", ":" or "—".
        let ask = paragraph
            .replacingOccurrences(of: #"([.!?])\s+|[;:—]"#, with: "$1\n", options: .regularExpression)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "*_>-"))) }
            .last { !$0.isEmpty } ?? ""
        let closing = ask.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "*_`)\"'”’")))
        guard closing.hasSuffix("?") || matches(ask, #"^(?:let me know|say the word|just say)\b"#),
              // Proposing not to ship ("Should I not open a PR?").
              !matches(ask, #"(?:\bnot|\bnever|n't)\s+(?:\w+\s+){0,2}(?:open|create|raise|put|submit|file|send|commit|ship)\b"#),
              // Offering only to check ("Want me to check if I can open a PR?").
              !matches(ask, #"\b(?:check|verify|see|confirm|find out|look into)\s+(?:\w+\s+){0,2}?(?:if|whether)\b"#)
        else { return false }
        // The agent offers to act ("Want me to…", "Should I…"), so neither a
        // request to the user ("Can you open a PR?") nor a status question
        // ("Is there an open PR?") counts.
        let offer = #"\b(?:(?:want|like) me to|should I|shall I|can I|may I|I can|I'll|ready (?:for me )?to|ok(?:ay)? (?:for me |if I )?to)"#
        // Only modifiers of the shipping action may sit between ("want me to
        // go ahead and commit these changes and open…"), so offers to explain
        // or help ("show you how to open a PR") don't count.
        let between = #"(?:\s+(?:go ahead and|also|now|just|then|finally|first|"#
            + #"(?:commit|push)(?:\s+(?:the|these|this|all|my|your))?(?:\s+(?:changes|work|fix|fixes|branch))?,?\s+and))*\s+"#
        let request = #"(?:pr|pull request|merge request|mr)s?"#
        // The request is the verb's object ("open a draft PR for this"), not
        // something about one ("open the PR in your browser", "a PR template").
        let ship = #"(?:(?:open|create|raise|put up|submit|file)\s+(?:(?:a|an|the)\s+)?(?:(?:new|draft)\s+)?"# + request
            + #"(?=\s*(?:[?.!,]|$)|\s+(?:for|with|against|to|from|into|that|now|or|and|once|so)\b)"#
            + #"|commit(?!\s+to\b)(?:\s+[\w']+){0,4}?\s+(?:and|then|&)\s+(?:then\s+)?push"#
            // A git push ("push the branch up"), not "push back on the reviewer".
            + #"(?:\s+(?:it|them|this|everything|(?:the|this) (?:branch|changes|commits?)))?"#
            + #"(?:\s+(?:up|upstream|to (?:origin|the remote|remote|github|gitlab)))?"#
            + #"(?=\s*(?:[?.!,]|$)|\s+(?:and|so|now|for)\b)|ship (?:it|this|these changes|the stack)\b)"#
        return matches(ask, offer + between + ship)
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// The one action Ship offers a session in a gg stacked-diffs worktree that
/// doesn't shepherd the stack yet, shared with `/ship`.
public enum StackShipAction: Equatable, Sendable {
    /// This session already shepherds the stack.
    case shepherding(stackName: String)
    /// Bind the published stack to the session, taking it over from another
    /// session if one shepherds it.
    case adopt
    /// Ask the session to fold its work into the stack and call `stack_ship`.
    case create
    /// Ship can't run now; the reason says why.
    case unavailable(String)

    /// `otherRecord` is a live record another session in the worktree owns;
    /// `stack` is what gg lists for the worktree, nil while unknown.
    public static func resolve(
        record: StackShepherdRecord?,
        otherRecord: StackShepherdRecord?,
        stack: GGStack?,
        isBusy: Bool,
        isLoading: Bool = false
    ) -> StackShipAction {
        if let record, !record.isFinished { return .shepherding(stackName: record.id.stackName) }
        if otherRecord != nil { return .adopt }
        guard let stack else {
            return .unavailable(isLoading ? "Reading the stack…" : "gg does not list a stack for this worktree.")
        }
        if !stack.entries.isEmpty, stack.entries.allSatisfy({ $0.prNumber != nil }) { return .adopt }
        if isBusy { return .unavailable("Wait for the current turn to finish.") }
        return .create
    }

    /// Whether the toolbar pill should stand out: the popover's action can
    /// run now. Any record of this session, finished ones included, puts the
    /// popover on its bound view, which offers no Ship. Otherwise it follows
    /// `resolve`, except that an unknown `stack` counts as shippable once the
    /// turn ends because the popover reads gg again before it acts.
    public static func invitesShip(
        record: StackShepherdRecord?, otherRecord: StackShepherdRecord?, stack: GGStack?, isBusy: Bool
    ) -> Bool {
        guard record == nil else { return false }
        switch resolve(record: nil, otherRecord: otherRecord, stack: stack, isBusy: isBusy) {
        case .adopt, .create: return true
        case .unavailable: return stack == nil && !isBusy
        case .shepherding: return false
        }
    }
}

/// The title and body of a shepherd event's notice, and the escalation it
/// raises, if any. `host` is the SSH host of the record's project, where
/// `gh`/`glab` run.
public enum ShepherdNotification {
    public static func review(
        for event: ReviewShepherd.Event,
        host: (ShepherdRecord) -> String?
    ) -> (record: ShepherdRecord, escalation: ShepherdEscalation?, title: String, body: String) {
        switch event {
        case .ready(let record, let title):
            return (record, nil, "Ready to merge", "\(reference(record)) \"\(title)\" passes every check and can be merged.")
        case .merged(let record, let title):
            return (record, nil, "Merged", "\(reference(record)) \"\(title)\" was merged.")
        case .queued(let record, let title):
            return (record, nil, "Added to merge queue", "\(reference(record)) \"\(title)\" is in the merge queue.")
        case .closed(let record, let title):
            return (record, nil, "Closed", "\(reference(record)) \"\(title)\" was closed without merging.")
        case .held(let record, let since, let title):
            let minutes = max(1, Int(Date().timeIntervalSince(since) / 60))
            return (record, nil, "Feedback waiting",
                    "\(reference(record)) \"\(title)\" has feedback the agent hasn't seen: its session has been busy for \(minutes) min.")
        case .escalated(let record, let reason, let title):
            let subject = title.map { "\(reference(record)) \"\($0)\"" } ?? reference(record)
            let cli = record.id.providerKind == .github ? "gh" : "glab"
            let detail: String = switch reason {
            case .attemptsExhausted: "still has problems after \(record.fixAttempts) fix attempts."
            case .noProgress: "has not moved since the last fix prompt."
            case .deliveryFailed: "could not reach its chat session."
            case .ownerGone: "lost its chat session. Pick another one in Changes."
            case .authFailed:
                if let host = host(record) {
                    "can't be checked: \(cli) is missing or signed out on \(host). Run \(cli) auth login there."
                } else {
                    "can't be checked: \(cli) is missing or signed out. Run \(cli) auth login."
                }
            }
            return (record, reason, "PR shepherd needs you", "\(subject) \(detail)")
        }
    }

    public static func stack(
        for event: StackShepherd.Event,
        host: (StackShepherdRecord) -> String?
    ) -> (record: StackShepherdRecord, escalation: ShepherdEscalation?, title: String, body: String) {
        func stack(_ record: StackShepherdRecord) -> String { "gg stack \"\(record.id.stackName)\"" }
        func requests(_ record: StackShepherdRecord, _ count: Int) -> String { requestCount(record, count) }
        switch event {
        case .ready(let record):
            return (record, nil, "Stack ready to land",
                    "All \(requests(record, record.openEntries.count)) in \(stack(record)) pass their checks with no open review threads. Land it from the stack drawer once it's approved.")
        case .finished(let record, .merged):
            return (record, nil, "Stack landed", "Every request in \(stack(record)) was merged.")
        case .finished(let record, .closed):
            return (record, nil, "Stack closed", "\(stack(record)) finished with requests closed without merging.")
        case .entryClosed(let record, let entry, let title):
            return (record, nil, "Closed", "\(reference(record, entry)) \"\(title)\" in \(stack(record)) was closed without merging.")
        case .entryLanded(let record, let entry, let title):
            return (record, nil, "Merged",
                    "\(reference(record, entry)) \"\(title)\" in \(stack(record)) was merged into \(record.base); \(requests(record, record.openEntries.count)) left.")
        case .escalated(let record, let entries, let reason):
            let subject = "\(entries.map { reference(record, $0) }.joined(separator: ", ")) in \(stack(record))"
            let cli = record.remote.kind == .github ? "gh" : "glab"
            let detail: String = switch reason {
            case .attemptsExhausted: "still \(entries.count == 1 ? "has" : "have") problems after \(record.fixAttemptBudget) fix attempts."
            case .noProgress: "\(entries.count == 1 ? "has" : "have") not moved since the last fix prompt."
            case .deliveryFailed: "could not reach the stack's chat session."
            case .ownerGone: "lost the stack's chat session. Use Ship in another session to take the stack over."
            case .authFailed:
                if let host = host(record) {
                    "can't be checked: \(cli) is missing or signed out on \(host). Run \(cli) auth login there."
                } else {
                    "can't be checked: \(cli) is missing or signed out. Run \(cli) auth login."
                }
            }
            return (record, reason, "Stack shepherd needs you", "\(subject) \(detail)")
        }
    }

    /// The transcript card for an event that ends the shepherd's work on a
    /// request, and the notice text readers without cards show. Nil for
    /// events that don't end it.
    public static func outcomeCard(for event: ReviewShepherd.Event) -> (card: ACPPromptCard, text: String)? {
        let record: ShepherdRecord
        let title: String
        let origin: ACPPromptCard.Origin
        switch event {
        case .merged(let r, let t): (record, title, origin) = (r, t, .merged)
        case .closed(let r, let t): (record, title, origin) = (r, t, .closed)
        case .queued(let r, let t): (record, title, origin) = (r, t, .queued)
        case .ready, .escalated, .held: return nil
        }
        let card = ACPPromptCard(
            origin: origin,
            title: "\(reference(record)) · \(title)",
            facts: [.init(kind: .branch, text: "\(record.branch) → \(record.baseBranch)")],
            action: .url(record.remote.reviewRequestURL(number: record.id.requestNumber))
        )
        return (card, review(for: event, host: { _ in nil }).body)
    }

    /// The transcript card for a stack entry that landed or a finished
    /// stack; nil for every other event.
    public static func outcomeCard(for event: StackShepherd.Event) -> (card: ACPPromptCard, text: String)? {
        let card: ACPPromptCard
        switch event {
        case .entryLanded(let record, let entry, let title):
            card = ACPPromptCard(
                origin: .merged,
                title: "\(reference(record, entry)) · \(title)",
                facts: [
                    .init(kind: .branch, text: "gg stack \(record.id.stackName) → \(record.base)"),
                    .init(kind: .other, text: "\(requestCount(record, record.openEntries.count)) left"),
                ],
                action: .url(record.remote.reviewRequestURL(number: entry.requestNumber))
            )
        case .finished(let record, let outcome):
            card = ACPPromptCard(
                origin: outcome == .merged ? .merged : .closed,
                title: "gg stack \(record.id.stackName)",
                facts: [
                    .init(kind: .branch, text: "\(record.id.stackName) → \(record.base)"),
                    .init(kind: .provider, text: record.remote.kind.displayName),
                ]
            )
        case .ready, .entryClosed, .escalated:
            return nil
        }
        return (card, stack(for: event, host: { _ in nil }).body)
    }

    private static func requestCount(_ record: StackShepherdRecord, _ count: Int) -> String {
        let label = record.remote.kind == .gitlab ? "merge request" : "pull request"
        return "\(count) \(label)\(count == 1 ? "" : "s")"
    }

    private static func reference(_ record: ShepherdRecord) -> String {
        let kind = record.id.providerKind
        return "\(kind.displayName) \(kind.reviewRequestNumberPrefix)\(record.id.requestNumber)"
    }

    private static func reference(_ record: StackShepherdRecord, _ entry: StackShepherdEntry) -> String {
        let kind = record.remote.kind
        return "\(kind.displayName) \(kind.reviewRequestNumberPrefix)\(entry.requestNumber)"
    }
}
