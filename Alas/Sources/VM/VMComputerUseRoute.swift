import AlasComputerUseKit
import Foundation

/// Where one `computer_*` or `vm_*` call from a worktree session goes, decided per call so a VM
/// started mid-session takes over on the next call.
enum VMComputerUseRoute: Equatable {
    /// The user's desktop, through the host coordinator.
    case desktop
    /// The guest helper of the worktree's VM of `guest`, which this process runs.
    case guest(worktreeID: String, guest: VMGuestOS)
    /// The worktree has a VM of `guest`, but this process doesn't run it.
    case vmNotRunning(worktreeID: String, guest: VMGuestOS)
    /// Whether the worktree has a VM couldn't be read; never the desktop, which it may not mean.
    case vmStateUnreadable(worktreeID: String)
    /// The call named a guest the worktree has no VM of.
    case vmMissing(guest: VMGuestOS)
    /// The worktree has a macOS and a Linux VM and the call named neither.
    case ambiguous(worktreeID: String)

    /// The guests whose saved project base a call may create a VM from, in order: the one it
    /// named, or for an unqualified shell call, which never uses the host, either. Unqualified
    /// computer use still can use the host.
    func projectBaseGuests(vmRun: Bool) -> [VMGuestOS] {
        switch self {
        case .vmMissing(let guest): [guest]
        case .desktop: vmRun ? [.macOS, .linux] : []
        default: []
        }
    }

    static let vmNotRunningMessage = "computer_vm_stopped: This worktree's VM isn't running. Start it from its VM tab."
    static let linuxVMNotRunningMessage =
        "computer_vm_stopped: This worktree's Linux VM isn't running. Start it from its Linux VM tab."
    static let vmStateUnreadableMessage = "computer_vm_stopped: Couldn't read this worktree's VM state. Try again."
    static let vmSetupRunningMessage =
        "computer_vm_starting: This worktree's VM is still being provisioned. Try again in a moment."

    static let vmMissingMessage = "computer_vm_missing: This worktree has no VM. Create one from its VM tab."
    static let vmUnsupportedMessage = "computer_vm_unsupported: \(WorktreeVMManager.unsupportedMessage)."
    static let vmAmbiguousMessage =
        #"computer_vm_ambiguous: This worktree has a macOS and a Linux VM. Pass vm: "macos" or "linux"."#
    /// Only for a Linux helper whose hello lists no capabilities at all.
    static let linuxComputerUseUnsupportedMessage = "computer_vm_unsupported: Computer use isn't available in Linux VMs yet."
    static let linuxHelperOutdatedMessage =
        "computer_vm_helper_outdated: This Linux VM's helper can't do computer use yet. Click Update helper in its VM tab."

    static let stepsUnsupportedMessage =
        "computer_steps_unsupported: computer_steps isn't available in this VM; use single actions."

    /// The error for a `computer_steps` batch to a VM that can't run one; nil when it goes to the guest.
    static func stepsRefusal(guest: VMGuestOS, capabilities: [String]?) -> String? {
        // A Linux guest's driver takes no batches, whatever its helper lists.
        guard guest == .macOS else { return stepsUnsupportedMessage }
        // An older helper would answer the unknown action as a malformed request. Its VM tab offers
        // Update helper (`WorktreeVMManager.helperNeedsUpdate`).
        guard capabilities?.contains(VMGuestHello.stepsCapability) == true else {
            return stepsUnsupportedMessage + " Its helper is older than this Alas: click Update helper in its VM tab."
        }
        return nil
    }

    static let menuUnsupportedMessage = "computer_menu_unsupported: computer_menu isn't available in this VM."

    /// The error for a `computer_menu` call, or a batch with a `menu` step, to a VM that can't run
    /// one; nil when it goes to the guest.
    static func menuRefusal(guest: VMGuestOS, capabilities: [String]?) -> String? {
        // A Linux guest has no menu bar to drive, whatever its helper lists.
        guard guest == .macOS else { return menuUnsupportedMessage }
        // An older helper would answer the unknown action as a malformed request. Its VM tab offers
        // Update helper (`WorktreeVMManager.helperNeedsUpdate`).
        guard capabilities?.contains(VMGuestHello.menuCapability) == true else {
            return menuUnsupportedMessage + " Its helper is older than this Alas: click Update helper in its VM tab."
        }
        return nil
    }

    /// The error for a command that needs a newer or macOS guest: a batch, a menu request, or a batch
    /// with a `menu` step, which needs both. The batch's own refusal comes first. Nil for any other.
    static func refusal(for command: ComputerUseCommand, guest: VMGuestOS, capabilities: [String]?) -> String? {
        if command.action == .steps, let refusal = stepsRefusal(guest: guest, capabilities: capabilities) {
            return refusal
        }
        guard command.action == .menu || command.steps.contains(where: { $0.action == .menu }) else { return nil }
        return menuRefusal(guest: guest, capabilities: capabilities)
    }

    /// Whether a Linux helper takes `computer_*` calls, from its hello's `capabilities`.
    enum LinuxComputerUseDecision: Equatable {
        case forward
        /// It only runs commands: Update helper installs one that can.
        case outdated
        /// Its hello says nothing about what it can do.
        case unsupported

        /// The error the agent gets; nil when the call goes to the guest.
        var refusal: String? {
            switch self {
            case .forward: nil
            case .outdated: VMComputerUseRoute.linuxHelperOutdatedMessage
            case .unsupported: VMComputerUseRoute.linuxComputerUseUnsupportedMessage
            }
        }
    }

    static func linuxComputerUse(capabilities: [String]?) -> LinuxComputerUseDecision {
        guard let capabilities else { return .unsupported }
        return capabilities.contains(VMGuestHello.computerUseCapability) ? .forward : .outdated
    }

    /// How long a call waits for a Linux helper of this build's revision that can't do computer
    /// use yet: its hello may have come before Cua Driver finished starting, or before the
    /// desktop session it needs was up.
    static let linuxComputerUseWait: Duration = .seconds(10)
    static let linuxComputerUseRetryInterval: Duration = .seconds(1)

    /// The refusal for a call to a Linux helper whose last hello was `hello`, or nil to forward
    /// it. Only a helper of this build's revision that can't do computer use yet is asked again,
    /// through `refresh`, until it can or `timeout` passes on the given clock; an ask that fails
    /// refuses with that failure.
    static func linuxComputerUseRefusal(
        hello: VMGuestHello,
        refresh: @Sendable () async throws -> VMGuestHello,
        timeout: Duration = linuxComputerUseWait,
        interval: Duration = linuxComputerUseRetryInterval,
        sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        now: @Sendable () -> ContinuousClock.Instant = { .now }
    ) async -> String? {
        var decision = linuxComputerUse(capabilities: hello.capabilities)
        guard decision == .outdated, hello.protocolRevision == VMGuestProtocol.revision else { return decision.refusal }
        let deadline = now() + timeout
        while decision == .outdated, !Task.isCancelled {
            do {
                decision = linuxComputerUse(capabilities: try await refresh().capabilities)
            } catch {
                return (error as? VMGuestClient.Failure ?? .stopped).message(for: .linux)
            }
            let remaining = deadline - now()
            guard decision == .outdated, remaining > .zero else { break }
            await sleep(min(interval, remaining))
        }
        return decision.refusal
    }

    /// The reply to a call naming a guest the worktree has no VM of.
    static func vmMissingMessage(for guest: VMGuestOS) -> String {
        "computer_vm_missing: This worktree has no \(guest == .linux ? "Linux" : "macOS") VM. Create one from its VM tab."
    }

    /// The VMs, by registry id, that a session's lifecycle event goes to: every VM in `recorded`
    /// (the ones it made a call in), or only `worktreeID`'s for an event from that worktree's
    /// session. Sorted, so events go out in a stable order.
    static func lifecycleTargets(_ recorded: Set<String>?, worktreeID: String? = nil) -> [String] {
        (recorded ?? []).filter { id in worktreeID.map { VMIdentity.parse(recordID: id).worktree == $0 } ?? true }.sorted()
    }

    /// Where the guest sees the worktree VM's transfer folder.
    static let transferGuestPath = "/Volumes/My Shared Files/transfer"
    static let linuxTransferGuestPath = LinuxCloudInit.shareMountPoint + "/transfer"

    static func transferGuestPath(for guest: VMGuestOS) -> String {
        guest == .linux ? linuxTransferGuestPath : transferGuestPath
    }

    /// `kinds`, the guests the worktree has a VM of, is nil when the VM registry couldn't be read;
    /// it is read only when no running VM settles the call. A VM running here counts as existing.
    /// One VM is used when `requested` is nil; with both, the call must name one.
    static func resolve(
        worktreeID: String?, kinds: @autoclosure () -> Set<VMGuestOS>?, requested: VMGuestOS?,
        runningHere: (VMGuestOS) -> Bool
    ) -> VMComputerUseRoute {
        guard let worktreeID else { return requested.map { .vmMissing(guest: $0) } ?? .desktop }
        if let requested {
            if runningHere(requested) { return .guest(worktreeID: worktreeID, guest: requested) }
            guard let kinds = kinds() else { return .vmStateUnreadable(worktreeID: worktreeID) }
            return kinds.contains(requested)
                ? .vmNotRunning(worktreeID: worktreeID, guest: requested) : .vmMissing(guest: requested)
        }
        let running = Set([VMGuestOS.macOS, .linux].filter(runningHere))
        if running.count > 1 { return .ambiguous(worktreeID: worktreeID) }
        guard let known = kinds().map({ $0.union(running) }) ?? (running.isEmpty ? nil : running) else {
            return .vmStateUnreadable(worktreeID: worktreeID)
        }
        if known.count > 1 { return .ambiguous(worktreeID: worktreeID) }
        guard let guest = known.first else { return .desktop }
        return running.contains(guest)
            ? .guest(worktreeID: worktreeID, guest: guest) : .vmNotRunning(worktreeID: worktreeID, guest: guest)
    }

    // MARK: - vm_* replies

    /// The `vm_status` reply for this route. `helper`, the guest's hello or why it failed, is used
    /// only when the VM runs here; the transfer paths are given only when a VM is known to exist.
    /// `"user_driving": true` is added while the user has taken the VM over, and `sign_in` when
    /// the project declares sign-in steps for the VM's guest.
    static func statusReply(
        route: VMComputerUseRoute, helper: Result<VMGuestHello, VMGuestClient.Failure>?, transferHostPath: String,
        userDriving: Bool = false, signIn: VMSignInState? = nil
    ) -> String {
        var object = statusObject(route: route, helper: helper, transferHostPath: transferHostPath)
        if userDriving { object["user_driving"] = true }
        if let signIn { object["sign_in"] = signInObject(signIn) }
        return jsonLine(object)
    }

    /// The `vm_status` reply for a worktree with both VMs and no `vm` named: one status per VM,
    /// in the given order, each naming its guest. `userDriving` holds the guests the user took over.
    static func statusReply(vms: [VMStatusEntry], userDriving: Set<VMGuestOS> = []) -> String {
        jsonLine(["vms": vms.map { vm in
            var object = statusObject(route: vm.route, helper: vm.helper, transferHostPath: vm.transferHostPath)
            object["vm"] = vm.guest.wireName
            if userDriving.contains(vm.guest) { object["user_driving"] = true }
            if let signIn = vm.signIn { object["sign_in"] = signInObject(signIn) }
            return object
        }])
    }

    /// One VM's part of a `vm_status` reply listing both.
    typealias VMStatusEntry = (
        guest: VMGuestOS, route: VMComputerUseRoute, helper: Result<VMGuestHello, VMGuestClient.Failure>?,
        transferHostPath: String, signIn: VMSignInState?
    )

    private static func signInObject(_ state: VMSignInState) -> [String: Any] {
        switch state {
        case .ready: ["state": "ready", "pending": [] as [Any]]
        case .checking: ["state": "checking", "pending": [] as [Any]]
        case .waiting(let pending):
            ["state": "waiting", "pending": pending.map { ["id": $0.step.id, "title": $0.step.title] }]
        }
    }

    private static func statusObject(
        route: VMComputerUseRoute, helper: Result<VMGuestHello, VMGuestClient.Failure>?, transferHostPath: String
    ) -> [String: Any] {
        let null = NSNull()
        let hasVM: Any
        let running: Bool
        switch route {
        case .desktop, .vmMissing: (hasVM, running) = (false, false)
        case .vmStateUnreadable: (hasVM, running) = (null, false)
        case .vmNotRunning, .ambiguous: (hasVM, running) = (true, false)
        case .guest: (hasVM, running) = (true, true)
        }
        // Transfer paths only for a VM known to exist and to be one guest.
        let transferGuest: VMGuestOS? = switch route {
        case .guest(_, let guest), .vmNotRunning(_, let guest): guest
        default: nil
        }
        var helperObject: Any = null
        var helperError: Any = null
        switch running ? helper : nil {
        case .success(let hello) where transferGuest == .linux:
            // No TCC grants in a Linux guest; reporting them false would read as missing permissions.
            helperObject = ["version": hello.guestVersion, "capabilities": hello.capabilities ?? ["run"]] as [String: Any]
        case .success(let hello):
            helperObject = [
                "version": hello.guestVersion, "accessibility": hello.accessibility,
                "screen_recording": hello.screenRecording,
            ] as [String: Any]
        case .failure(let failure):
            helperError = failure.message(for: transferGuest ?? .macOS)
        case nil:
            break
        }
        return [
            "has_vm": hasVM,
            "running": running,
            "helper": helperObject,
            "helper_error": helperError,
            "transfer_host_path": transferGuest == nil ? null : transferHostPath,
            "transfer_guest_path": transferGuest.map(transferGuestPath(for:)) ?? null,
        ]
    }

    /// The `vm_run` reply; `exit_code` is null when the command was killed.
    static func runReply(_ result: VMGuestRunResult) -> String {
        let exitCode: Any = result.exitCode.map { Int($0) } ?? NSNull()
        return jsonLine([
            "exit_code": exitCode,
            "stdout": result.stdout,
            "stderr": result.stderr,
            "truncated": result.truncated,
            "timed_out": result.timedOut,
        ])
    }

    private static func jsonLine(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// One lifecycle event for one session, sent to a VM's guest.
struct VMLifecycleMessage: Equatable {
    let event: VMGuestLifecycleEvent
    let sessionID: String
}

/// The worktree VMs, by registry id (`VMIdentity.recordID`), the user took over, each with the
/// sessions its take over stopped in the guest. In memory only.
struct VMTakeOvers: Equatable {
    private var paused: [String: Set<String>] = [:]

    var recordIDs: Set<String> { Set(paused.keys) }

    func isTakenOver(_ recordID: String) -> Bool { paused[recordID] != nil }

    /// Whether a take over still holds `sessionID` stopped.
    func holds(sessionID: String) -> Bool { paused.values.contains { $0.contains(sessionID) } }

    /// The sessions that made a call in VM `recordID`, from the session → VMs map, sorted.
    static func drivers(of recordID: String, in sessions: [String: Set<String>]) -> [String] {
        sessions.filter { $0.value.contains(recordID) }.keys.sorted()
    }

    /// Marks `recordID` taken over and returns the `stop` each of its drivers gets. A session the
    /// user already stopped stays theirs: it gets nothing, and hand back won't resume it. Nothing
    /// when it is already taken over.
    mutating func takeOver(
        _ recordID: String, sessions: [String: Set<String>], userStopped: Set<String>
    ) -> [VMLifecycleMessage] {
        guard !isTakenOver(recordID) else { return [] }
        let stopped = Self.drivers(of: recordID, in: sessions).filter { !userStopped.contains($0) }
        paused[recordID] = Set(stopped)
        return stopped.map { VMLifecycleMessage(event: .stop, sessionID: $0) }
    }

    /// Ends the take over of `recordID` and returns, per session, a `resume` for one the take over
    /// stopped and the user didn't stop meanwhile, then a `turnEnded` for one that still drives it,
    /// so the guest drops its refs. A stopped session that ended meanwhile is still resumed: the
    /// guest keeps a stop past a session's end. Nothing when it isn't taken over.
    mutating func handBack(
        _ recordID: String, sessions: [String: Set<String>], userStopped: Set<String>
    ) -> [VMLifecycleMessage] {
        guard let stopped = paused.removeValue(forKey: recordID) else { return [] }
        let drivers = Set(Self.drivers(of: recordID, in: sessions))
        return drivers.union(stopped).sorted().flatMap { sessionID in
            let resume = stopped.contains(sessionID) && !userStopped.contains(sessionID)
            return (resume ? [VMLifecycleMessage(event: .resume, sessionID: sessionID)] : [])
                + (drivers.contains(sessionID) ? [VMLifecycleMessage(event: .turnEnded, sessionID: sessionID)] : [])
        }
    }

    /// The VM stopped: its guest and the sessions in it are gone, so the take over just ends.
    mutating func vmStopped(_ recordID: String) {
        paused[recordID] = nil
    }

    /// What the agent gets for a call its VM answered: a call the user took the VM over during was
    /// stopped by the guest, so the agent is told why instead. A cancel keeps its answer.
    static func afterCall(
        action: ComputerUseCommand.Action, takenOver: Bool, response: AlasCLIResponse
    ) -> AlasCLIResponse {
        action != .cancel && takenOver ? .error(VMAutoStartMessages.userDriving) : response
    }

    /// Holds an agent call while the user drives the VM: nil once it may go on (the user handed
    /// back, or nobody drives), else the error. Released calls check again, since the user may
    /// have taken the VM over again. `action` is nil for `vm_run`; a cancel never waits.
    @MainActor
    static func held(
        action: ComputerUseCommand.Action?, driver: () -> VMDriver, hold: () async -> HeldCalls.Outcome
    ) async -> String? {
        guard action != .cancel else { return nil }
        while VMDriver.decision(for: driver()) == .userDriving {
            switch await hold() {
            case .released: continue
            case .timedOut: return VMAutoStartMessages.userDriving
            case .cancelled: return ComputerUseCoordinator.cancelledMessage
            }
        }
        return nil
    }

    /// The error an agent call to a VM gets from the driver gate, or nil to forward it. `action` is
    /// nil for `vm_run`. A cancel always passes: it only stops the agent's own call. While the VM
    /// runs its first-boot setup (`setupRunning`), calls wait like a VM still starting; the setup
    /// script's own run goes to the guest directly, not through this gate.
    static func refusal(action: ComputerUseCommand.Action?, driver: VMDriver, setupRunning: Bool = false) -> String? {
        guard action != .cancel else { return nil }
        switch VMDriver.decision(for: driver) {
        case .proceed: return setupRunning ? VMComputerUseRoute.vmSetupRunningMessage : nil
        case .userDriving: return VMAutoStartMessages.userDriving
        }
    }
}
