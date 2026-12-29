import AlasComputerUseKit
import AlasCore
import Foundation
import Testing
@testable import Alas

struct VMComputerUseRouteTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        var worktreeID: String? = "w"
        let kinds: Set<VMGuestOS>?
        var requested: VMGuestOS?
        var running: Set<VMGuestOS> = []
        let expected: VMComputerUseRoute

        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(name: "no worktree", worktreeID: nil, kinds: [.macOS], running: [.macOS], expected: .desktop),
        Case(name: "no worktree never takes a named VM to the desktop", worktreeID: nil, kinds: [], requested: .linux,
             expected: .vmMissing(guest: .linux)),
        // No VM.
        Case(name: "worktree without a VM", kinds: [], expected: .desktop),
        Case(name: "naming a macOS VM the worktree lacks", kinds: [], requested: .macOS, expected: .vmMissing(guest: .macOS)),
        Case(name: "naming a Linux VM the worktree lacks", kinds: [], requested: .linux, expected: .vmMissing(guest: .linux)),
        // One VM: used when omitted, refused when the other is named.
        Case(name: "macOS VM running here", kinds: [.macOS], running: [.macOS], expected: .guest(worktreeID: "w", guest: .macOS)),
        Case(name: "macOS VM not running here", kinds: [.macOS], expected: .vmNotRunning(worktreeID: "w", guest: .macOS)),
        Case(name: "macOS VM named", kinds: [.macOS], requested: .macOS, running: [.macOS],
             expected: .guest(worktreeID: "w", guest: .macOS)),
        Case(name: "Linux named beside only a macOS VM", kinds: [.macOS], requested: .linux, running: [.macOS],
             expected: .vmMissing(guest: .linux)),
        Case(name: "Linux VM running here", kinds: [.linux], running: [.linux], expected: .guest(worktreeID: "w", guest: .linux)),
        Case(name: "Linux VM not running here", kinds: [.linux], expected: .vmNotRunning(worktreeID: "w", guest: .linux)),
        Case(name: "macOS named beside only a Linux VM", kinds: [.linux], requested: .macOS, running: [.linux],
             expected: .vmMissing(guest: .macOS)),
        Case(name: "a VM running here counts though the registry misses it", kinds: [], running: [.macOS],
             expected: .guest(worktreeID: "w", guest: .macOS)),
        // Both VMs: never picked silently.
        Case(name: "both VMs, none named", kinds: [.macOS, .linux], expected: .ambiguous(worktreeID: "w")),
        Case(name: "both VMs, one running, none named", kinds: [.macOS], running: [.linux], expected: .ambiguous(worktreeID: "w")),
        Case(name: "both VMs running, none named", kinds: [.macOS, .linux], running: [.macOS, .linux],
             expected: .ambiguous(worktreeID: "w")),
        Case(name: "both VMs, Linux named and running", kinds: [.macOS, .linux], requested: .linux, running: [.linux],
             expected: .guest(worktreeID: "w", guest: .linux)),
        Case(name: "both VMs, macOS named while only Linux runs", kinds: [.macOS, .linux], requested: .macOS, running: [.linux],
             expected: .vmNotRunning(worktreeID: "w", guest: .macOS)),
        // Unreadable state never falls back to the desktop.
        Case(name: "unreadable VM state", kinds: nil, expected: .vmStateUnreadable(worktreeID: "w")),
        Case(name: "unreadable VM state with a VM named", kinds: nil, requested: .linux, expected: .vmStateUnreadable(worktreeID: "w")),
        Case(name: "unreadable VM state, the only VM running here", kinds: nil, running: [.macOS],
             expected: .guest(worktreeID: "w", guest: .macOS)),
        Case(name: "unreadable VM state, the named VM running here", kinds: nil, requested: .linux, running: [.linux],
             expected: .guest(worktreeID: "w", guest: .linux)),
    ]

    @Test(arguments: cases)
    func resolvesRoute(_ c: Case) {
        let route = VMComputerUseRoute.resolve(
            worktreeID: c.worktreeID, kinds: c.kinds, requested: c.requested, runningHere: { c.running.contains($0) }
        )
        #expect(route == c.expected)
    }

    @Test(arguments: [
        (VMComputerUseRoute.vmMissing(guest: .macOS), true, [VMGuestOS.macOS]),
        (.vmMissing(guest: .macOS), false, [.macOS]),
        (.vmMissing(guest: .linux), false, [.linux]),
        (.desktop, true, [.macOS, .linux]),
        (.desktop, false, []),
        (.vmNotRunning(worktreeID: "w", guest: .linux), true, []),
        (.vmStateUnreadable(worktreeID: "w"), true, []),
    ])
    func projectBaseCreationFollowsTheNamedGuest(route: VMComputerUseRoute, vmRun: Bool, expected: [VMGuestOS]) {
        #expect(route.projectBaseGuests(vmRun: vmRun) == expected)
    }

    private static func object(_ line: String) throws -> NSDictionary {
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? NSDictionary)
    }

    private static let noVM = #"{"has_vm":false,"running":false,"helper":null,"helper_error":null,"transfer_host_path":null,"transfer_guest_path":null}"#
    private static let hello = VMGuestHello(guestVersion: "1.2", accessibility: true, screenRecording: false, protocolRevision: 1)
    private static let answered = Result<VMGuestHello, VMGuestClient.Failure>.success(hello)
    private static let linuxAnswered = Result<VMGuestHello, VMGuestClient.Failure>.success(VMGuestHello(
        guestVersion: "0.1", accessibility: false, screenRecording: false, protocolRevision: 1,
        guestKind: "linux", capabilities: ["run"]))

    /// What `vm_status` reports per route: the helper only for a VM running here, and the
    /// transfer paths only where a VM is known to exist.
    @Test(arguments: [
        (VMComputerUseRoute.desktop, answered, noVM),
        (.vmStateUnreadable(worktreeID: "w"), answered,
         #"{"has_vm":null,"running":false,"helper":null,"helper_error":null,"transfer_host_path":null,"transfer_guest_path":null}"#),
        (.vmNotRunning(worktreeID: "w", guest: .macOS), answered,
         #"{"has_vm":true,"running":false,"helper":null,"helper_error":null,"transfer_host_path":"/host/t","transfer_guest_path":"/Volumes/My Shared Files/transfer"}"#),
        (.guest(worktreeID: "w", guest: .macOS), answered,
         #"{"has_vm":true,"running":true,"helper":{"version":"1.2","accessibility":true,"screen_recording":false},"helper_error":null,"transfer_host_path":"/host/t","transfer_guest_path":"/Volumes/My Shared Files/transfer"}"#),
        (.guest(worktreeID: "w", guest: .macOS), .failure(.outdated),
         #"{"has_vm":true,"running":true,"helper":null,"helper_error":"\#(VMGuestClient.Failure.outdated.message)","transfer_host_path":"/host/t","transfer_guest_path":"/Volumes/My Shared Files/transfer"}"#),
        (.vmNotRunning(worktreeID: "w", guest: .linux), answered,
         #"{"has_vm":true,"running":false,"helper":null,"helper_error":null,"transfer_host_path":"/host/t","transfer_guest_path":"/mnt/alas/transfer"}"#),
        // A Linux helper has no TCC grants to report, only what it can do.
        (.guest(worktreeID: "w", guest: .linux), linuxAnswered,
         #"{"has_vm":true,"running":true,"helper":{"version":"0.1","capabilities":["run"]},"helper_error":null,"transfer_host_path":"/host/t","transfer_guest_path":"/mnt/alas/transfer"}"#),
        (.guest(worktreeID: "w", guest: .linux), .failure(.helperUnresponsive),
         #"{"has_vm":true,"running":true,"helper":null,"helper_error":"\#(VMGuestClient.Failure.helperUnresponsive.message(for: .linux))","transfer_host_path":"/host/t","transfer_guest_path":"/mnt/alas/transfer"}"#),
    ])
    func statusReply(
        route: VMComputerUseRoute, helper: Result<VMGuestHello, VMGuestClient.Failure>, expected: String
    ) throws {
        let reply = VMComputerUseRoute.statusReply(route: route, helper: helper, transferHostPath: "/host/t")
        #expect(try Self.object(reply) == Self.object(expected))
        // While the user drives the VM, the same reply says so.
        let driven = VMComputerUseRoute.statusReply(route: route, helper: helper, transferHostPath: "/host/t", userDriving: true)
        let expectedDriven = try #require(Self.object(expected).mutableCopy() as? NSMutableDictionary)
        expectedDriven["user_driving"] = true
        #expect(try Self.object(driven) == expectedDriven)
    }

    /// An agent learns what the person still has to do instead of failing in a signed-out tool.
    @Test func statusReplyReportsPendingSignIn() throws {
        let step = VMSignInStep(id: "gh", title: "GitHub CLI", check: "gh auth status")
        let reply = VMComputerUseRoute.statusReply(
            route: .guest(worktreeID: "w", guest: .linux), helper: Self.linuxAnswered, transferHostPath: "/host/t",
            signIn: .waiting([VMSignInPending(step: step, checkTimedOut: false)]))
        let object = try Self.object(reply)
        #expect(object["sign_in"] as? NSDictionary == [
            "state": "waiting", "pending": [["id": "gh", "title": "GitHub CLI"]],
        ] as NSDictionary)
        let plain = try Self.object(VMComputerUseRoute.statusReply(
            route: .guest(worktreeID: "w", guest: .linux), helper: Self.linuxAnswered, transferHostPath: "/host/t"))
        #expect(plain["sign_in"] == nil)
    }

    /// With both VMs and none named, `vm_status` lists each, macOS first, naming its guest.
    @Test func statusReplyListsBothVMs() throws {
        let reply = VMComputerUseRoute.statusReply(vms: [
            (.macOS, .guest(worktreeID: "w", guest: .macOS), Self.answered, "/host/t", nil),
            (.linux, .vmNotRunning(worktreeID: "w", guest: .linux), nil, "/host/t-linux", nil),
        ])
        let expected = #"{"vms":[{"vm":"macos","has_vm":true,"running":true,"helper":{"version":"1.2","accessibility":true,"screen_recording":false},"helper_error":null,"transfer_host_path":"/host/t","transfer_guest_path":"/Volumes/My Shared Files/transfer"},{"vm":"linux","has_vm":true,"running":false,"helper":null,"helper_error":null,"transfer_host_path":"/host/t-linux","transfer_guest_path":"/mnt/alas/transfer"}]}"#
        #expect(try Self.object(reply) == Self.object(expected))
    }

    /// A Linux helper answers computer use only when its hello says so. The agent is told to
    /// update an older one that only runs commands, never that Linux can't do computer use; only
    /// a helper with no capabilities at all is unsupported.
    @Test(arguments: [
        (nil, VMComputerUseRoute.LinuxComputerUseDecision.unsupported,
         "computer_vm_unsupported: Computer use isn't available in Linux VMs yet."),
        (["run"], .outdated,
         "computer_vm_helper_outdated: This Linux VM's helper can't do computer use yet. Click Update helper in its VM tab."),
        (["run", "computer_use"], .forward, nil),
    ] as [([String]?, VMComputerUseRoute.LinuxComputerUseDecision, String?)])
    func linuxComputerUseDecision(
        capabilities: [String]?, expected: VMComputerUseRoute.LinuxComputerUseDecision, refusal: String?
    ) {
        let decision = VMComputerUseRoute.linuxComputerUse(capabilities: capabilities)
        #expect(decision == expected)
        #expect(decision.refusal == refusal)
    }

    private static let stepsRefused =
        "computer_steps_unsupported: computer_steps isn't available in this VM; use single actions."
    private static let menuRefused = "computer_menu_unsupported: computer_menu isn't available in this VM."
    private static let olderHelper = " Its helper is older than this Alas: click Update helper in its VM tab."

    /// A batch and a menu request each go only to a macOS helper that says it runs them. A batch
    /// with a `menu` step needs both, so a helper with `steps` only still refuses it. The rest is
    /// not asked about here.
    @Test(arguments: [
        (VMGuestOS.linux, nil, stepsRefused, menuRefused),
        (.linux, ["run", "computer_use", "steps", "menu"], stepsRefused, menuRefused),
        (.macOS, nil, stepsRefused + olderHelper, menuRefused + olderHelper),
        (.macOS, ["run", "computer_use"], stepsRefused + olderHelper, menuRefused + olderHelper),
        (.macOS, ["run", "computer_use", "steps"], nil, menuRefused + olderHelper),
        (.macOS, ["run", "computer_use", "steps", "menu"], nil, nil),
    ] as [(VMGuestOS, [String]?, String?, String?)])
    func batchAndMenuRefusals(guest: VMGuestOS, capabilities: [String]?, steps: String?, menu: String?) {
        func refusal(_ command: ComputerUseCommand) -> String? {
            VMComputerUseRoute.refusal(for: command, guest: guest, capabilities: capabilities)
        }
        let key = ComputerUseCommand(action: .key, windowID: 1, keys: "return")
        let press = ComputerUseCommand(action: .menu, windowID: 1, path: ["File", "Save"])
        #expect(refusal(.init(action: .steps, windowID: 1, steps: [key])) == steps)
        #expect(refusal(.init(action: .steps, windowID: 1, steps: [key, press])) == steps ?? menu)
        #expect(refusal(press) == menu)
        #expect(refusal(key) == nil)
    }

    private static func linuxHello(_ capabilities: [String]?, revision: Int = VMGuestProtocol.revision) -> VMGuestHello {
        VMGuestHello(guestVersion: "0.1", accessibility: false, screenRecording: false, protocolRevision: revision,
                     guestKind: "linux", capabilities: capabilities)
    }

    /// Update helper shows for a Linux helper only when it answers at this build's revision and
    /// either isn't the helper this build shares or can't do computer use; a macOS helper is
    /// updated when it is missing, of another revision, or can't run `computer_steps` or `computer_menu`.
    @Test(arguments: [
        ("Linux, only runs commands", .linux, .success(linuxHello(["run"])), false, true),
        ("Linux, does computer use", .linux, .success(linuxHello(["run", "computer_use"])), false, false),
        ("Linux, another build's helper", .linux, .success(linuxHello(["run", "computer_use"])), true, true),
        ("Linux, another revision", .linux, .success(linuxHello(["run"], revision: VMGuestProtocol.revision - 1)), true, false),
        ("Linux, helper missing", .linux, .failure(.helperMissing), false, false),
        ("macOS, another revision", .macOS,
         .success(VMGuestHello(guestVersion: "1", accessibility: true, screenRecording: true,
                               protocolRevision: VMGuestProtocol.revision - 1)), false, true),
        ("macOS, helper missing", .macOS, .failure(.helperMissing), false, true),
        ("macOS, from before computer_steps", .macOS,
         .success(VMGuestHello(guestVersion: "1", accessibility: true, screenRecording: true,
                               protocolRevision: VMGuestProtocol.revision)), false, true),
        ("macOS, from before computer_menu", .macOS,
         .success(VMGuestHello(guestVersion: "1", accessibility: true, screenRecording: true,
                               protocolRevision: VMGuestProtocol.revision,
                               capabilities: ["run", "computer_use", VMGuestHello.stepsCapability])), false, true),
        ("macOS, runs computer_steps and computer_menu", .macOS,
         .success(VMGuestHello(guestVersion: "1", accessibility: true, screenRecording: true,
                               protocolRevision: VMGuestProtocol.revision,
                               capabilities: ["run", "computer_use", VMGuestHello.stepsCapability,
                                              VMGuestHello.menuCapability])), false, false),
    ] as [(String, VMGuestOS, Result<VMGuestHello, VMGuestClient.Failure>, Bool, Bool)])
    func helperNeedsUpdate(
        _ name: String, guest: VMGuestOS, result: Result<VMGuestHello, VMGuestClient.Failure>, differs: Bool, expected: Bool
    ) {
        #expect(WorktreeVMManager.helperNeedsUpdate(result, guest: guest, linuxHelperDiffers: differs) == expected, "\(name)")
    }

    /// A fake clock that only moves when slept on, and the hellos a helper answers in turn.
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var hellos: [Result<VMGuestHello, VMGuestClient.Failure>]
        private var clock = ContinuousClock.now
        private(set) var asks = 0
        let start: ContinuousClock.Instant

        init(_ hellos: [Result<VMGuestHello, VMGuestClient.Failure>]) {
            self.hellos = hellos
            start = clock
        }

        func refresh() throws -> VMGuestHello {
            try lock.withLock {
                asks += 1
                return try (hellos.count > 1 ? hellos.removeFirst() : hellos[0]).get()
            }
        }

        func sleep(_ duration: Duration) { lock.withLock { clock += duration } }
        var now: ContinuousClock.Instant { lock.withLock { clock } }
    }

    /// A current Linux helper whose hello came before its driver started is asked again until it
    /// can do computer use, for at most 10 s; an old or capability-less helper is refused at once,
    /// and a helper that stops answering refuses with why.
    @Test(arguments: [
        ("driver starts after a few asks", linuxHello(["run"]),
         [.success(linuxHello(["run"])), .success(linuxHello(["run"])), .success(linuxHello(["run", "computer_use"]))],
         nil, 3, Duration.seconds(2)),
        ("driver never starts", linuxHello(["run"]), [.success(linuxHello(["run"]))],
         "computer_vm_helper_outdated: This Linux VM's helper can't do computer use yet. Click Update helper in its VM tab.",
         11, .seconds(10)),
        ("helper of another revision", linuxHello(["run"], revision: VMGuestProtocol.revision - 1), [],
         "computer_vm_helper_outdated: This Linux VM's helper can't do computer use yet. Click Update helper in its VM tab.",
         0, .zero),
        ("helper without capabilities", linuxHello(nil), [],
         "computer_vm_unsupported: Computer use isn't available in Linux VMs yet.", 0, .zero),
        ("helper stops answering", linuxHello(["run"]), [.failure(.stopped)],
         VMGuestClient.Failure.stopped.message(for: .linux), 1, .zero),
    ] as [(String, VMGuestHello, [Result<VMGuestHello, VMGuestClient.Failure>], String?, Int, Duration)])
    func linuxComputerUseRefusalAsksAgain(
        _ name: String, hello: VMGuestHello, answers: [Result<VMGuestHello, VMGuestClient.Failure>],
        refusal: String?, asks: Int, waited: Duration
    ) async {
        let asked = Asked(answers.isEmpty ? [.failure(.malformed)] : answers)
        let got = await VMComputerUseRoute.linuxComputerUseRefusal(
            hello: hello, refresh: { try asked.refresh() }, sleep: { asked.sleep($0) }, now: { asked.now }
        )
        #expect(got == refusal, "\(name)")
        #expect(asked.asks == asks, "\(name)")
        #expect(asked.now - asked.start == waited, "\(name)")
    }

    /// A session that drove both of its worktree's VMs tells both about its lifecycle; an event
    /// from a worktree's session skips VMs of other worktrees, and Stop and Resume reach them all.
    @Test(arguments: [
        (nil as String?, ["/w", "/x", "linux:/w"]),
        ("/w", ["/w", "linux:/w"]),
        ("/y", []),
    ])
    func lifecycleReachesEveryVMTheSessionDrove(worktreeID: String?, expected: [String]) {
        let recorded: Set<String> = ["/w", "linux:/w", "/x"]
        #expect(VMComputerUseRoute.lifecycleTargets(recorded, worktreeID: worktreeID) == expected)
        #expect(VMComputerUseRoute.lifecycleTargets(nil, worktreeID: worktreeID).isEmpty)
    }

    /// Sessions by the VMs they drove: `a` and `b` drove `/w`, `c` only `/x`.
    private static let drove: [String: Set<String>] = ["a": ["/w"], "b": ["/w", "linux:/w"], "c": ["/x"]]

    /// Take over stops each session that drove that VM, and no other VM; from then on every agent
    /// call to it but a cancel gets the exact refusal, and `vm_status` says so.
    @Test func takeOverStopsTheGuestAndRefusesAgentCalls() {
        var takeOvers = VMTakeOvers()
        // `b` was already stopped by the user: its guest has it stopped and the take over doesn't own it.
        let stops = takeOvers.takeOver("/w", sessions: Self.drove, userStopped: ["b"])
        #expect(stops == [VMLifecycleMessage(event: .stop, sessionID: "a")])
        // Only the session it stopped shows the user driving, not every session that ever drove it.
        #expect(takeOvers.holds(sessionID: "a"))
        #expect(!takeOvers.holds(sessionID: "b"))
        #expect(takeOvers.takeOver("/w", sessions: Self.drove, userStopped: []).isEmpty)

        let driver = VMDriver.current(lastAgentCall: nil, inFlight: false, takenOver: takeOvers.isTakenOver("/w"), now: Date())
        #expect(driver == .user)
        let refusal = "computer_user_active: The user is driving this VM. Try again after they hand it back."
        #expect(VMTakeOvers.refusal(action: .click, driver: driver) == refusal)
        #expect(VMTakeOvers.refusal(action: nil, driver: driver) == refusal)
        #expect(VMTakeOvers.refusal(action: .cancel, driver: driver) == nil)
        #expect(VMTakeOvers.refusal(action: .click, driver: .idle) == nil)
        #expect(!takeOvers.isTakenOver("linux:/w"))
    }

    /// While a new VM runs its first-boot setup, agent calls wait as for a VM still starting. A
    /// cancel passes, and a take over still answers as one.
    @Test func agentCallsWaitForTheFirstBootSetup() {
        let starting = "computer_vm_starting: This worktree's VM is still being provisioned. Try again in a moment."
        #expect(VMTakeOvers.refusal(action: .click, driver: .idle, setupRunning: true) == starting)
        #expect(VMTakeOvers.refusal(action: nil, driver: .idle, setupRunning: true) == starting)
        #expect(VMTakeOvers.refusal(action: .cancel, driver: .idle, setupRunning: true) == nil)
        #expect(VMTakeOvers.refusal(action: .click, driver: .user, setupRunning: true) == VMAutoStartMessages.userDriving)
    }

    /// A call the user took the VM over during answers `computer_user_active`, whatever the guest
    /// said; a cancel, or a call that finished before the take over, keeps its answer.
    @Test(arguments: [
        (ComputerUseCommand.Action.click, true, AlasCLIResponse.error(VMAutoStartMessages.userDriving)),
        (.type, false, .text(["done"])),
        (.cancel, true, .text(["done"])),
    ])
    func callTakenOverMidwayIsRefused(action: ComputerUseCommand.Action, takenOver: Bool, expected: AlasCLIResponse) {
        #expect(VMTakeOvers.afterCall(action: action, takenOver: takenOver, response: .text(["done"])) == expected)
    }

    /// Hand back resumes only the sessions the take over stopped, and not one the user stopped
    /// meanwhile, then ends the turn of every session that drove the VM so its refs are cleared.
    @Test func handBackResumesAndEndsEveryDriversTurn() {
        var takeOvers = VMTakeOvers()
        _ = takeOvers.takeOver("/w", sessions: Self.drove, userStopped: [])
        _ = takeOvers.takeOver("/x", sessions: Self.drove, userStopped: [])
        // The user stopped `b` from the badge during the take over.
        let events = takeOvers.handBack("/w", sessions: Self.drove, userStopped: ["b"])
        #expect(events == [
            VMLifecycleMessage(event: .resume, sessionID: "a"),
            VMLifecycleMessage(event: .turnEnded, sessionID: "a"),
            VMLifecycleMessage(event: .turnEnded, sessionID: "b"),
        ])
        #expect(!takeOvers.isTakenOver("/w"))
        #expect(takeOvers.isTakenOver("/x"))
        #expect(takeOvers.handBack("/w", sessions: Self.drove, userStopped: []).isEmpty)
        // `c` ended during the take over of `/x`: the guest keeps its stop, so it is still resumed.
        #expect(takeOvers.handBack("/x", sessions: [:], userStopped: []) == [VMLifecycleMessage(event: .resume, sessionID: "c")])
    }

    /// A VM that stops while taken over is no longer the user's: agent calls go back to the route,
    /// which gives today's stopped message, and a later hand back sends nothing.
    @Test func stoppingTheVMEndsTheTakeOver() {
        var takeOvers = VMTakeOvers()
        _ = takeOvers.takeOver("/w", sessions: Self.drove, userStopped: [])
        takeOvers.vmStopped("/w")
        #expect(!takeOvers.isTakenOver("/w"))
        let driver = VMDriver.current(lastAgentCall: nil, inFlight: false, takenOver: takeOvers.isTakenOver("/w"), now: Date())
        #expect(VMTakeOvers.refusal(action: .click, driver: driver) == nil)
        #expect(takeOvers.handBack("/w", sessions: Self.drove, userStopped: []).isEmpty)
    }

    @Test func runReplyKeepsANullExitCodeForAKilledCommand() throws {
        let result = VMGuestRunResult(exitCode: nil, stdout: "a", stderr: "b", truncated: true, timedOut: true)
        let expected = #"{"exit_code":null,"stdout":"a","stderr":"b","truncated":true,"timed_out":true}"#
        #expect(try Self.object(VMComputerUseRoute.runReply(result)) == Self.object(expected))
    }

    // MARK: Held calls

    /// Drives `VMTakeOvers.held` with the driver read before each check and the hold outcomes in order.
    @MainActor
    private func held(
        action: ComputerUseCommand.Action? = .click, drivers: [VMDriver], outcomes: [HeldCalls.Outcome]
    ) async -> (refusal: String?, holds: Int) {
        var drivers = drivers
        var outcomes = outcomes
        var holds = 0
        let refusal = await VMTakeOvers.held(
            action: action,
            driver: { drivers.count > 1 ? drivers.removeFirst() : drivers[0] },
            hold: {
                holds += 1
                return outcomes.removeFirst()
            }
        )
        return (refusal, holds)
    }

    @Test @MainActor func aCallWaitsForHandBackThenGoesOn() async {
        let result = await held(drivers: [.user, .idle], outcomes: [.released])
        #expect(result.refusal == nil && result.holds == 1)
    }

    @Test @MainActor func aCallHeldAgainAfterAnotherTakeOverTimesOutAsBefore() async {
        let result = await held(drivers: [.user], outcomes: [.released, .released, .timedOut])
        #expect(result.refusal == VMAutoStartMessages.userDriving && result.holds == 3)
    }

    @Test @MainActor func aCancelledWaitAnswersCancelled() async {
        let result = await held(drivers: [.user], outcomes: [.cancelled])
        #expect(result.refusal == ComputerUseCoordinator.cancelledMessage)
    }

    @Test(arguments: [(ComputerUseCommand.Action?.some(.cancel), VMDriver.user), (.some(.click), .idle)])
    @MainActor func cancelsAndFreeVMsNeverWait(action: ComputerUseCommand.Action?, driver: VMDriver) async {
        let result = await held(action: action, drivers: [driver], outcomes: [])
        #expect(result.refusal == nil && result.holds == 0)
    }
}
