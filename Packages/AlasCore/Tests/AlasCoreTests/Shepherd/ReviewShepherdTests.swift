import Foundation
import Testing
@testable import AlasCore
@testable import AlasHostCore

private typealias F = ShepherdFixtures

@MainActor
struct ReviewShepherdTests {
    @Test("a service started during a fix does not keep Ship busy", arguments: [nil, "shell", "service"] as [String?])
    func backgroundServiceDoesNotBlockShip(taskType: String?) {
        let session = ACPSession(id: "session-1", agentId: "claude", worktreeId: "wt-1", title: "Fix")
        session.agentState = .ready
        session.settlesAtResult = true
        var service = ACPBackgroundTask(ownerSessionId: session.id, asyncTaskId: "preview", name: "Preview server")
        service.taskType = taskType
        service.startedAt = F.now.addingTimeInterval(1)
        session.saveBackgroundTask(service)
        #expect(!AlasCoreContext.shepherdSessionIsBusy(session, now: F.now))
    }

    @Test("autonomous turns and live children keep Ship busy", arguments: [
        // Ready adapter, settles at result, work kind, state, expected busy.
        (true, true, "turn", "running", true),
        (true, true, "turn", "completed", false),
        (true, true, "turn", "lost", false),
        (false, true, "turn", "running", false),
        (true, false, "turn", "running", false),
        (true, false, "child", "running", true),
        (true, false, "child", "requires_action", true),
        (true, false, "child", "completed", false),
    ])
    func backgroundFixActivity(ready: Bool, settles: Bool, kind: String, state: String, expected: Bool) {
        let session = ACPSession(id: "session-1", agentId: "claude", worktreeId: "wt-1", title: "Fix")
        session.agentState = ready ? .ready : .disconnected
        session.settlesAtResult = settles
        if kind == "child" {
            session.registerSubagent(.init(subagentSessionId: "child"))
            if state == "completed" {
                session.applySubagentState(.init(subagentSessionId: "child", state: .completed))
            } else if state == "requires_action" {
                session.applySubagentState(.init(subagentSessionId: "child", state: .requiresAction))
            }
        } else {
            var task = ACPBackgroundTask(ownerSessionId: session.id, asyncTaskId: "cycle", name: "Run tests")
            task.taskType = kind
            task.state = state
            session.saveBackgroundTask(task)
        }
        #expect(AlasCoreContext.shepherdSessionIsBusy(session, now: F.now) == expected)
    }

    @Test func backgroundWorkStartsTheIdleGraceOnlyAfterItFinishes() {
        let snapshot = F.snapshot(F.request(threads: [F.trustedThread]))
        var record = F.record(phase: .awaitingPush(turnEndedAt: F.earlier, pollsWithoutProgress: 2),
                              fixAttempts: 1, lastDispatched: F.fingerprint(
                                ShepherdFixRequest(hasConflict: false, failingChecks: [], threads: [F.trustedThread])))
        record = ShepherdPolicy.decide(record, F.observation(snapshot, session: .busy)).record
        let idle = ShepherdPolicy.decide(record, F.observation(snapshot, now: F.now.addingTimeInterval(3600)))
        #expect(idle.action == .wait)
        #expect(idle.record.phase == .awaitingPush(turnEndedAt: F.now.addingTimeInterval(3600), pollsWithoutProgress: 0))
    }

    /// Serves each request on its own head branch.
    private struct FakeProvider: CodeHostProvider {
        let requests: [ReviewRequest]
        var kind: CodeHostKind { .github }

        func isAvailable(cwd: URL) async -> Bool { true }
        func isAuthenticated(remote: CodeHostRemote, cwd: URL) async -> Bool { true }
        func currentReviewRequest(
            remote: CodeHostRemote, branch: String, headOwner: String?, baseBranch: String, cwd: URL
        ) async throws -> ReviewRequest? {
            requests.first { $0.headRefName == branch }
        }
        func createReviewRequest(
            remote: CodeHostRemote, branch: String, headOwner: String?, baseBranch: String,
            title: String, body: String, isDraft: Bool, cwd: URL
        ) async throws -> URL {
            throw CodeHostProviderError.unsupportedProvider(kind)
        }
        func checks(remote: CodeHostRemote, request: ReviewRequest, cwd: URL) async throws -> [ReviewCheck] {
            request.checks
        }
        func rerunFailedChecks(
            remote: CodeHostRemote, branch: String, headSHA: String, request: ReviewRequest?, cwd: URL
        ) async throws {}
    }

    /// Holds a prompt delivery until the test releases it.
    private final class DeliveryGate {
        var release: CheckedContinuation<Void, Never>?
        var delivered: [String] = []
    }

    private struct RulesUnreadable: Error {}

    /// A shepherd watching `request`, a branch pushed at its head, owned by an
    /// idle session. The worktree is on `checkedOut`, under `localName` when
    /// the local branch is named differently from the one it tracks;
    /// `others` are requests on branches that are not checked out, each
    /// pushed at its head.
    private func makeShepherd(
        request: ReviewRequest,
        others: [ReviewRequest] = [],
        checkedOut: String = "fix-login",
        localName: String? = nil,
        reviewGate: ShepherdReviewGate? = nil,
        archive: @escaping @MainActor () -> Void = {},
        store: MemoryStore = MemoryStore(),
        deliverPrompt: @escaping @MainActor (String, @escaping @MainActor () -> Bool) async -> ReviewShepherd.Delivery,
        rules: @escaping @MainActor () throws -> ShepherdRules = { .none },
        servesWorktree: @escaping @MainActor (String) -> Bool = { _ in true },
        sessionState: @escaping @MainActor () -> ShepherdSessionState = { .idle },
        notify: @escaping @MainActor (ReviewShepherd.Event) -> Void = { _ in },
        now: @escaping @MainActor () -> Date = { F.now }
    ) -> ReviewShepherd {
        let local: @Sendable (String, String?) -> ReviewLoopLocalState = { branch, name in
            ReviewLoopLocalState(
                branchName: name ?? branch, headSHA: F.head, baseBranch: "main",
                hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 1,
                hasUpstream: true, upstreamRemoteName: "origin", upstreamBranchName: branch,
                needsPush: false
            )
        }
        let shepherd = ReviewShepherd(
            store: store,
            fileURL: URL(fileURLWithPath: "/memory/review-shepherds.json"),
            providerRegistry: CodeHostProviderRegistry(providers: [.github: FakeProvider(requests: [request] + others)]),
            localProbe: ReviewLoopLocalProbe(
                probe: { _, _ in
                    (local: local(checkedOut, localName), remotes: [GitRemote(name: "origin", url: "https://github.com/acme/app.git")])
                },
                branchProbe: { _, branch, _ in local(branch, nil) }
            ),
            now: now
        )
        shepherd.effects = ReviewShepherd.Effects(
            worktreeContext: { worktreeID in
                ReviewShepherd.WorktreeContext(
                    worktreeID: worktreeID, projectID: "project-1",
                    path: URL(fileURLWithPath: "/tmp/\(worktreeID)"), baseBranch: "main", isEligible: true
                )
            },
            sessionState: { _, _ in sessionState() },
            deliverPrompt: { _, _, prompt, isStillWanted in await deliverPrompt(prompt.text, isStillWanted) },
            rules: { _ in try rules() },
            notify: notify,
            refreshPaneIfCached: { _ in },
            archiveWorktreeIfAllowed: { _, _, _ in
                archive()
                return .declined
            },
            servesWorktree: servesWorktree,
            reviewGate: { _ in reviewGate }
        )
        return shepherd
    }

    @Test func aSessionKeepsOneLiveRecordPerBranch() async {
        let first = F.request()
        let second = F.request(number: 8, branch: "next-slice")
        let reopened = F.request(number: 9)
        let shepherd = makeShepherd(request: first, others: [second], deliverPrompt: { _, _ in .delivered })
        for request in [first, second, reopened] {
            await shepherd.bind(
                sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
                autoFix: true, autoMerge: false, contextRules: nil
            )
        }
        #expect(shepherd.records(forSession: "session-1").map(\.id.requestNumber).sorted() == [8, 9])
    }

    @Test func theWorktreesMostUrgentRequestLeads() async {
        let clean = F.request()
        let failing = F.request(checks: [F.failing], number: 8, branch: "next-slice")
        let shepherd = makeShepherd(request: clean, others: [failing], deliverPrompt: { _, _ in .delivered })
        // Auto-fix off leaves the failing request needing the user.
        for (request, owner) in [(failing, "session-2"), (clean, "session-1")] {
            let record = await shepherd.bind(
                sessionID: owner, worktreeID: "wt-1", request: request, baseBranch: "main",
                autoFix: false, autoMerge: false, contextRules: nil
            )
            await shepherd.evaluateNow(record.id)
        }
        let lead = shepherd.leadRecord(forWorktree: "wt-1")
        #expect(lead?.record.id.requestNumber == 8)
        #expect(lead?.others == 1)
        #expect(shepherd.leadRecord(forWorktree: "wt-2") == nil)
        // A Remote list words the row from that request, not from a session's newest one.
        let stack = StackShepherd(store: MemoryStore(), fileURL: URL(fileURLWithPath: "/memory/stack-shepherds.json"))
        let note = HostSessionShepherd.rowNote(forWorktree: "wt-1", review: shepherd, stack: stack)
        #expect(note?.number == "#8 +1")
        #expect(note?.isLoud == true)
    }

    @Test func theCheckedOutBranchsShipIsFoundUnderItsLocalName() async {
        let request = F.request()
        let shepherd = makeShepherd(request: request, localName: "login-work", deliverPrompt: { _, _ in .delivered })
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )
        await shepherd.evaluateNow(record.id)
        for (branch, found) in [("login-work", true), ("fix-login", true), ("next-slice", false)] {
            let current = shepherd.record(forSession: "session-1", worktreeID: "wt-1", branch: branch)
            #expect((current?.id == record.id) == found)
        }
    }

    @Test("fix turns in one worktree go one at a time, switching branches", arguments: [
        // The other request's owner, review before push, whether its fix follows the first turn's end.
        ("session-1", false, true), ("session-2", false, true),
        // The first fix's commits are still to be reviewed and pushed from the checkout.
        ("session-1", true, false),
    ])
    func fixesInAWorktreeGoOneAtATime(otherOwner: String, reviewBeforePush: Bool, followsTurnEnd: Bool) async {
        let checkedOut = F.request(threads: [F.trustedThread])
        let other = F.request(threads: [F.trustedThread], number: 8, branch: "next-slice")
        var fixes: [String] = []
        let shepherd = makeShepherd(
            request: checkedOut, others: [other],
            reviewGate: reviewBeforePush ? ShepherdReviewGate(passedSHAs: [F.head], reviewing: false) : nil,
            deliverPrompt: { text, _ in
                fixes.append(text)
                return .delivered
            }
        )
        var ids: [ShepherdRecordID] = []
        for (request, owner) in [(checkedOut, "session-1"), (other, otherOwner)] {
            ids.append(await shepherd.bind(
                sessionID: owner, worktreeID: "wt-1", request: request, baseBranch: "main",
                autoFix: true, autoMerge: false, contextRules: nil
            ).id)
        }

        await shepherd.evaluateNow(ids[0])
        await shepherd.evaluateNow(ids[1])
        #expect(fixes.count == 1)
        #expect(fixes.first?.contains("git switch") == false)

        shepherd.turnCompleted(sessionID: "session-1")
        await shepherd.evaluateNow(ids[1])
        guard followsTurnEnd else {
            #expect(fixes.count == 1)
            return
        }
        #expect(fixes.count == 2)
        #expect(fixes.last?.contains("Run `git switch next-slice`") == true)
        #expect(fixes.last?.contains("switch back to fix-login") == true)
    }

    @Test("a merge archives the worktree only when it shipped the checked-out branch and nothing else is live", arguments: [
        // Checked-out branch, another live request in the worktree, archived.
        ("fix-login", false, true),
        ("next-slice", false, false),
        ("fix-login", true, false),
    ])
    func mergeArchivesOnlyAnIdleCheckout(checkedOut: String, otherLive: Bool, archived: Bool) async {
        let merged = F.request(state: .merged)
        let other = F.request(number: 8, branch: "next-slice")
        var archives = 0
        let shepherd = makeShepherd(
            request: merged, others: [other], checkedOut: checkedOut,
            archive: { archives += 1 }, deliverPrompt: { _, _ in .delivered }
        )
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: merged, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )
        if otherLive {
            await shepherd.bind(
                sessionID: "session-1", worktreeID: "wt-1", request: other, baseBranch: "main",
                autoFix: true, autoMerge: false, contextRules: nil
            )
        }
        await shepherd.evaluateNow(record.id)
        #expect(shepherd.records[record.id]?.phase == .merged)
        #expect(archives == (archived ? 1 : 0))
    }

    @Test func feedbackHeldByABusySessionNotifiesOnceAfterTheThreshold() async {
        let request = F.request(threads: [F.trustedThread])
        var time = F.now
        var busy = true
        var held: [Date] = []
        var fixes = 0
        let shepherd = makeShepherd(
            request: request,
            deliverPrompt: { text, _ in
                if text.contains("## Review threads") { fixes += 1 }
                return .delivered
            },
            sessionState: { busy ? .busy : .idle },
            notify: { if case .held(_, let since, _) = $0 { held.append(since) } },
            now: { time }
        )
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )
        let threshold = ShepherdPolicy.heldNotifyAfter
        for elapsed in [0, threshold - 1, threshold, threshold + 60] {
            time = F.now.addingTimeInterval(elapsed)
            await shepherd.evaluateNow(record.id)
        }
        #expect(held == [F.now])
        #expect(shepherd.heldSince[record.id] == F.now)
        #expect(fixes == 0)

        busy = false
        await shepherd.evaluateNow(record.id)
        #expect(fixes == 1)
        #expect(shepherd.heldSince[record.id] == nil)
    }

    @Test func aRecordInAWorktreeNotServedHereIsLeftAlone() async {
        let request = F.request(threads: [F.trustedThread])
        var delivered: [String] = []
        let shepherd = makeShepherd(request: request, deliverPrompt: { text, _ in
            delivered.append(text)
            return .delivered
        }, servesWorktree: { _ in false })
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: true, contextRules: nil
        )

        await shepherd.evaluateNow(record.id)

        #expect(shepherd.records[record.id] == record)
        #expect(delivered.isEmpty)
    }

    @Test func bindingTheSessionElsewhereKeepsItsRecordInAWorktreeNotServedHere() async {
        let request = F.request(threads: [])
        let shepherd = makeShepherd(request: request, deliverPrompt: { _, _ in .delivered }, servesWorktree: { $0 != "wt-app" })
        let unserved = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-app", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )

        await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )

        #expect(shepherd.records[unserved.id] == unserved)
    }

    @Test func onlyTheBoundSessionCarriesAShepherdPill() async {
        let request = F.request(threads: [])
        let shepherd = makeShepherd(request: request, deliverPrompt: { _, _ in .delivered })
        let stack = StackShepherd(store: MemoryStore(), fileURL: URL(fileURLWithPath: "/memory/stack-shepherds.json"))
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )

        let pill = HostSessionShepherd.make(sessionID: "session-1", review: shepherd, stack: stack)
        let expected = ShepherdPresentation.make(record: record, request: nil, mergeGatePasses: false)
        #expect(pill?.number == expected.number)
        #expect(pill?.badge == expected.badge.rawValue)
        #expect(HostSessionShepherd.make(sessionID: "session-2", review: shepherd, stack: stack) == nil)
    }

    @Test("a session shipping several branches leads its pill with the checked-out one", arguments: [
        // Checked-out branch, the pill's request, the others listed, what the Mac offers.
        ("next-slice", "#8", ["#7"], [HostShepherdAction.stop]),
        ("fix-login", "#7", ["#8"], [.stop]),
        // On a branch with no request the one needing the user leads, and Ship is still offered.
        ("unshipped", "#8", ["#7"], [.ship, .stop]),
    ])
    func pillLeadsWithTheCheckedOutShip(
        checkedOut: String, lead: String, others: [String], offered: [HostShepherdAction]
    ) async throws {
        let clean = F.request()
        let failing = F.request(checks: [F.failing], number: 8, branch: "next-slice")
        let shepherd = makeShepherd(request: clean, others: [failing], deliverPrompt: { _, _ in .delivered })
        let stack = StackShepherd(store: MemoryStore(), fileURL: URL(fileURLWithPath: "/memory/stack-shepherds.json"))
        for request in [clean, failing] {
            let record = await shepherd.bind(
                sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
                autoFix: false, autoMerge: false, contextRules: nil
            )
            await shepherd.evaluateNow(record.id)
        }
        let pill = try #require(HostSessionShepherd.make(
            sessionID: "session-1", review: shepherd, stack: stack, checkedOutBranch: checkedOut
        ))
        #expect(pill.number == lead)
        #expect(pill.otherShips?.map(\.number) == others)
        // The phone acts on and shows each ship by its number and detail.
        #expect([pill.requestNumber] + (pill.otherShips?.map(\.requestNumber) ?? []) == ([lead] + others).map { Int($0.dropFirst()) })
        #expect(pill.otherShips?.allSatisfy { $0.detail?.checks != nil && $0.autoFix == false } == true)
        let decoded = try JSONDecoder().decode(HostSessionShepherd.self, from: JSONEncoder().encode(pill))
        #expect(decoded == pill)
        #expect(HostShepherdAction.offered(for: pill) == offered)
    }

    @Test func boundPillCarriesTheRequestDetail() async throws {
        let request = F.request(checks: [F.check("lint", .pass), F.check("tests", .fail)], threads: [F.trustedThread])
        let shepherd = makeShepherd(request: request, deliverPrompt: { _, _ in .delivered })
        let stack = StackShepherd(store: MemoryStore(), fileURL: URL(fileURLWithPath: "/memory/stack-shepherds.json"))
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: false, autoMerge: false, contextRules: nil
        )
        await shepherd.evaluateNow(record.id)

        let detail = try #require(HostSessionShepherd.make(sessionID: "session-1", review: shepherd, stack: stack)?.detail)
        let current = try #require(shepherd.records[record.id])
        #expect(detail.title == "Fix login")
        #expect(detail.checks?.map(\.bucket) == ["pass", "fail"])
        #expect(detail.openThreads == 1 && detail.trustedThreads == 1)
        #expect(detail.fixAttempts == current.fixAttempts && detail.fixAttemptBudget == current.fixAttemptBudget)
        #expect(detail.branch == "\(record.branch) → \(record.baseBranch)")
        #expect(detail.headSHA == String(F.head.prefix(7)))
        #expect(detail.provider == CodeHostKind.github.displayName)
        #expect(detail.requestLabel == CodeHostKind.github.reviewRequestLabel)
    }

    @Test func detailIgnoresASnapshotOfAnotherRequest() async throws {
        let bound = F.request()
        let other = ReviewRequest(
            remote: bound.remote, number: 8, title: "Another", url: bound.remote.reviewRequestURL(number: 8),
            state: .open, isDraft: false, headRefName: "fix-login", baseRefName: "main",
            headSHA: F.head, reviewDecision: .approved, mergeState: .clean,
            checks: [F.check("lint", .pass)], threads: [], areThreadsComplete: true
        )
        let shepherd = makeShepherd(request: other, deliverPrompt: { _, _ in .delivered })
        let stack = StackShepherd(store: MemoryStore(), fileURL: URL(fileURLWithPath: "/memory/stack-shepherds.json"))
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: bound, baseBranch: "main",
            autoFix: false, autoMerge: false, contextRules: nil
        )
        await shepherd.evaluateNow(record.id)

        let detail = try #require(HostSessionShepherd.make(sessionID: "session-1", review: shepherd, stack: stack)?.detail)
        #expect(detail.title == nil && detail.checks == nil)
        #expect(detail.url == record.remote.reviewRequestURL(number: record.id.requestNumber))
    }

    @Test(arguments: [
        (HostSessionShepherd(badge: "fixing", number: "#7", tooltip: "t"), ShepherdBadgeState.fixing),
        (HostSessionShepherd(badge: "fromANewerHost", number: "#7", tooltip: "t"), nil),
    ] as [(HostSessionShepherd, ShepherdBadgeState?)])
    func peerShowsAPillOnlyForAKnownBadge(shepherd: HostSessionShepherd, badge: ShepherdBadgeState?) {
        #expect(shepherd.badgeState == badge)
    }

    @Test func turnEndingWhileTheFixPromptIsDeliveredKeepsTheFix() async throws {
        let request = F.request(threads: [F.trustedThread])
        let gate = DeliveryGate()
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let shepherd = makeShepherd(request: request) { text, isStillWanted in
            await withCheckedContinuation { continuation in
                gate.release = continuation
                enteredContinuation.yield()
            }
            guard isStillWanted() else { return .superseded }
            gate.delivered.append(text)
            return .delivered
        }
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )

        let evaluation = Task { await shepherd.evaluateNow(record.id) }
        var iterator = entered.makeAsyncIterator()
        await iterator.next()
        // Another turn of the owner ends while the fix prompt is on its way.
        shepherd.turnCompleted(sessionID: "session-1")
        gate.release?.resume()
        await evaluation.value

        #expect(gate.delivered.count == 1)
        #expect(shepherd.records[record.id]?.phase == .fixing(dispatchedAt: F.now))
    }

    @Test func changingTheFixBudgetWhileTheFixPromptIsDeliveredKeepsTheFix() async throws {
        let request = F.request(threads: [F.trustedThread])
        let gate = DeliveryGate()
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let shepherd = makeShepherd(request: request) { text, isStillWanted in
            await withCheckedContinuation { continuation in
                gate.release = continuation
                enteredContinuation.yield()
            }
            guard isStillWanted() else { return .superseded }
            gate.delivered.append(text)
            return .delivered
        }
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil
        )

        let evaluation = Task { await shepherd.evaluateNow(record.id) }
        var iterator = entered.makeAsyncIterator()
        await iterator.next()
        shepherd.setMaxFixAttempts(5, for: record.id)
        gate.release?.resume()
        await evaluation.value

        #expect(gate.delivered.count == 1)
        #expect(shepherd.records[record.id]?.phase == .fixing(dispatchedAt: F.now))
        #expect(shepherd.records[record.id]?.fixAttemptBudget == 5)
    }

    @Test func unreadableRulesHoldEveryDecision() async {
        let request = F.request(threads: [F.trustedThread])
        var delivered: [String] = []
        let shepherd = makeShepherd(request: request, deliverPrompt: { text, _ in
            delivered.append(text)
            return .delivered
        }, rules: { throw RulesUnreadable() })
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: true, contextRules: nil
        )

        await shepherd.evaluateNow(record.id)

        #expect(delivered.isEmpty)
        #expect(shepherd.records[record.id]?.phase == .watching)
    }

    @Test func failedDeliveryRetriesAfterRestartWithoutSpendingFixAttempts() async {
        let request = F.request(threads: [F.trustedThread])
        let store = MemoryStore()
        var time = F.now
        var deliveries = 0
        let deliver: @MainActor (String, @escaping @MainActor () -> Bool) async -> ReviewShepherd.Delivery = { _, _ in
            deliveries += 1
            return deliveries < 3 ? .failed : .delivered
        }
        var shepherd = makeShepherd(request: request, store: store, deliverPrompt: deliver, now: { time })
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil)
        for (elapsed, expectedDeliveries) in [(0.0, 1), (29, 1), (30, 2), (89, 2), (90, 3), (91, 3)] {
            time = F.now.addingTimeInterval(elapsed)
            await shepherd.evaluateNow(record.id)
            #expect(deliveries == expectedDeliveries)
            #expect(shepherd.records[record.id]?.fixAttempts == (deliveries < 3 ? 0 : 1))
            let sent = shepherd.activity[record.id]?.contains { $0.text.hasPrefix("sent a fix turn") } ?? false
            #expect(sent == (deliveries == 3 && elapsed == 90))
            #expect(shepherd.records[record.id]?.phase.isResumable == false)
            // Simulate relaunch, including a reload during delivery backoff.
            shepherd = makeShepherd(request: request, store: store, deliverPrompt: deliver, now: { time })
        }
    }

    @Test("a clean PR retries its bind context across restart", arguments: [true, false])
    func cleanPRRetriesBindContext(autoFix: Bool) async throws {
        let request = F.request()
        let store = MemoryStore()
        var time = F.now
        var deliveries = 0
        let deliver: @MainActor (String, @escaping @MainActor () -> Bool) async -> ReviewShepherd.Delivery = { _, _ in
            deliveries += 1
            return deliveries < 3 ? .failed : .delivered
        }
        var shepherd = makeShepherd(request: request, store: store, deliverPrompt: deliver, now: { time })
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: autoFix, autoMerge: false, contextRules: ShepherdRules.none)
        for (elapsed, expectedDeliveries) in [(0.0, 1), (29, 1), (30, 2), (89, 2), (90, 3), (91, 3)] {
            time = F.now.addingTimeInterval(elapsed)
            shepherd = makeShepherd(request: request, store: store, deliverPrompt: deliver, now: { time })
            await shepherd.evaluateNow(record.id)
            #expect(deliveries == expectedDeliveries)
            let current = try #require(shepherd.records[record.id])
            #expect(current.fixAttempts == 0)
            #expect(!current.phase.isResumable)
            if expectedDeliveries == 3 {
                #expect(!ShepherdPresentation.make(record: current, request: request, mergeGatePasses: false).phaseLine.contains("retrying"))
            }
        }
    }

    @Test("pending bind delivery cannot overlap a poll or lose a toggle", arguments: [ReviewShepherd.Delivery.superseded, .failed])
    func bindDeliverySurvivesAToggle(unsent: ReviewShepherd.Delivery) async throws {
        let request = F.request()
        let (entered, signalEntered) = AsyncStream<Void>.makeStream()
        let (released, signalReleased) = AsyncStream<Void>.makeStream()
        var time = F.now
        var attempts = 0
        var accepted = 0
        let shepherd = makeShepherd(request: request, deliverPrompt: { _, wanted in
            attempts += 1
            if attempts == 1 {
                signalEntered.yield()
                var release = released.makeAsyncIterator()
                await release.next()
            }
            guard wanted() else { return unsent }
            accepted += 1
            return .delivered
        }, now: { time })
        let binding = Task {
            await shepherd.bind(sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
                                autoFix: true, autoMerge: false, contextRules: ShepherdRules.none)
        }
        var entry = entered.makeAsyncIterator()
        await entry.next()
        let record = try #require(shepherd.record(forSession: "session-1"))
        await shepherd.evaluateNow(record.id)
        #expect(attempts == 1)
        shepherd.setAutoMerge(true, for: record.id)
        signalReleased.yield()
        _ = await binding.value
        #expect(accepted == 0)
        time = F.now.addingTimeInterval(30)
        await shepherd.evaluateNow(record.id)
        #expect(attempts == 2 && accepted == 1)
        #expect(shepherd.records[record.id]?.autoMerge == true)
        #expect(shepherd.records[record.id]?.pendingBindDelivery == nil)
        #expect(shepherd.records[record.id]?.fixAttempts == 0)
    }

    @Test func republishingKeepsTheSameOwnersFixAllowance() async {
        let request = F.request(threads: [F.trustedThread])
        let shepherd = makeShepherd(request: request) { _, _ in .delivered }
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil)
        await shepherd.evaluateNow(record.id)
        let republished = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil)
        #expect(republished.fixAttempts == 1)
        #expect(republished.phase == .fixing(dispatchedAt: F.now))
        let newOwner = await shepherd.bind(
            sessionID: "session-2", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil)
        #expect(newOwner.fixAttempts == 0)
        #expect(newOwner.phase == .watching)
    }

    @Test(arguments: [ReviewShepherd.Delivery.superseded, .failed])
    func rebindDuringDeliveryDoesNotSpendAnUnsentAttempt(unsent: ReviewShepherd.Delivery) async {
        let request = F.request(threads: [F.trustedThread])
        let (entered, signalEntered) = AsyncStream<Void>.makeStream()
        let (released, signalReleased) = AsyncStream<Void>.makeStream()
        var firstDelivery = true
        var delivered = 0
        let shepherd = makeShepherd(request: request) { _, wanted in
            if firstDelivery {
                firstDelivery = false
                signalEntered.yield()
                var release = released.makeAsyncIterator()
                await release.next()
            }
            guard wanted() else { return unsent }
            delivered += 1
            return .delivered
        }
        let record = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil)
        let evaluation = Task { await shepherd.evaluateNow(record.id) }
        var entry = entered.makeAsyncIterator()
        await entry.next()
        _ = await shepherd.bind(
            sessionID: "session-1", worktreeID: "wt-1", request: request, baseBranch: "main",
            autoFix: true, autoMerge: false, contextRules: nil)
        signalReleased.yield()
        await evaluation.value
        #expect(delivered == 0)
        #expect(shepherd.records[record.id]?.fixAttempts == 0)
        await shepherd.evaluateNow(record.id)
        #expect(delivered == 1)
        #expect(shepherd.records[record.id]?.fixAttempts == 1)
    }
}
