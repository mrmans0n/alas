import AlasComputerUseKit
import AlasCore
import Foundation
import os

extension AppState {
    /// A key or mouse event reached VM `recordID`'s screen. The screen calls this at most once a
    /// second.
    func noteVMUserInput(recordID: String) {
        vmLastUserInput[recordID] = vmNow()
    }

    /// What the idle sweep needs to know about VM `recordID`'s use.
    func vmActivity(recordID: String) -> VMIdleSweeper.Activity {
        VMIdleSweeper.Activity(
            lastAgentCall: vmLastAgentCall[recordID]?.at,
            agentCallInFlight: vmLastAgentCall.isInFlight(recordID),
            lastUserInput: vmLastUserInput[recordID],
            takenOver: vmTakenOver.contains(recordID),
            starting: vmAutoStarter.starting.contains(recordID),
            inSetupFlow: vmInSetupFlow(recordID: recordID)
        )
    }

    /// Whether VM `recordID` is being set up: a golden (installed, customized or finished by
    /// hand), the worktree VM whose tab shows the base image being customized, or a VM running
    /// its project's first-boot playbook.
    func vmInSetupFlow(recordID: String) -> Bool {
        if recordID.hasPrefix(WorktreeVMManager.goldenIDPrefix) || vmManager.isSetupRunning(recordID: recordID) {
            return true
        }
        let vm = VMIdentity.parse(recordID: recordID)
        guard vm.guest == .macOS, vmManager.customizingFrom == vm.worktree else { return false }
        if case .awaitingSetup = goldenImageInstaller.phase { return true }
        return false
    }

    // MARK: - First boot

    /// A VM started here. A new VM's first boot runs its project's playbook for the VM's guest,
    /// then takes its clean point. An auto-started VM gets it too. A VM past its clean point
    /// checks its sign-in steps instead.
    func vmStarted(recordID: String) {
        guard VMIdentity.projectDraftID(recordID: recordID) == nil else { return }
        // The VM started again after all: a failed restart is no longer news.
        if case .notRestarted = vmCleanPointIssues[recordID] { vmCleanPointIssues[recordID] = nil }
        // A start is a cold boot or a restore of the clean point's state: a VM whose playbook run
        // may still go on is never paused, so no start brings that run back.
        vmPlaybookMayStillRun.remove(recordID)
        let firstBootPending = vmManager.isFirstBootPending(recordID: recordID)
        guard WorktreeVMManager.runsFirstBootSetup(
            recordID: recordID, firstBootPending: firstBootPending,
            setupRunning: vmSetupsRunning.contains(recordID), setupFailed: vmSetupFailures[recordID] != nil
        ) else {
            // Past its first boot, including the restart after its clean point. A VM without
            // one (its playbook failed, or it predates first-boot setup) has nothing to sign in to.
            if !firstBootPending, !recordID.hasPrefix(WorktreeVMManager.goldenIDPrefix),
               vmManager.cleanPoint(recordID: recordID) != nil {
                startVMSignInRefresh(recordID: recordID)
            }
            return
        }
        // Claimed before the start returns, so an agent call that started the VM is refused until
        // the setup is done rather than racing the playbook.
        let run = UUID()
        vmSetupRuns[recordID] = run
        Task { await runVMSetup(recordID: recordID, claimed: run) }
    }

    /// The playbook `project` gives `guest`, read from its primary checkout: it runs once per
    /// project and guest, so it must not vary by worktree. Remote projects and folders have none.
    func vmPlaybookSource(for project: ProjectConfig, guest: VMGuestOS) -> VMPlaybookSource {
        guard project.host == nil, !project.isFolder else { return .none }
        return VMPlaybookResolver.resolve(
            checkout: URL(fileURLWithPath: project.path, isDirectory: true), guest: guest,
            runnerTag: VMPlaybookPins.runnerTag)
    }

    /// The playbook of VM `recordID`'s project for that VM's guest.
    func vmPlaybookSource(recordID: String) -> VMPlaybookSource {
        let vm = VMIdentity.parse(recordID: recordID)
        guard let project = projectAndWorktree(withWorktreeId: vm.worktree)?.project else { return .none }
        return vmPlaybookSource(for: project, guest: vm.guest)
    }

    /// The repo's `.alas/` VM defaults, read from the primary checkout. `hasLegacyScript` is
    /// whether it still has a `.alas/vm-setup.sh`, which Alas no longer runs. Remote projects
    /// have no worktree VMs and read nothing.
    func repoVMDefaults(for project: ProjectConfig) -> (forNewWorktrees: Bool?, hasLegacyScript: Bool) {
        guard project.host == nil else { return (nil, false) }
        let checkout = URL(fileURLWithPath: project.path, isDirectory: true)
        let legacy = checkout.appendingPathComponent(".alas/vm-setup.sh").path
        return (repoConfig(worktreeRoot: checkout)?.vmForNewWorktrees, FileManager.default.fileExists(atPath: legacy))
    }

    /// The project's own setting, else the repo's, else off.
    func effectiveVMForNewWorktrees(for project: ProjectConfig) -> Bool {
        project.vmForNewWorktrees ?? repoVMDefaults(for: project).forNewWorktrees ?? false
    }

    /// Runs the project's playbook in VM `recordID` and takes its clean point on success: on its
    /// first boot, where a playbook that already succeeded isn't run again, and for the tab's
    /// "Run again" (`rerunScript`). `claimed` is the run the caller already put in `vmSetupRuns`.
    func runVMSetup(recordID: String, rerunScript: Bool = false, claimed: UUID? = nil) async {
        guard let run = claimed ?? beginVMSetupRun(recordID) else { return }
        defer { endVMSetupRun(recordID, run) }
        let source = vmPlaybookSource(recordID: recordID)
        if case .invalid(let reason) = source {
            vmSetupFailures[recordID] = VMSetupFailure(exitCode: nil, timedOut: false, summary: reason)
            return
        }
        let playbook = source.playbook
        let succeeded = !rerunScript && vmPlaybookSucceeded[recordID] == playbook?.fingerprint
        vmCleanPointIssues.removeValue(forKey: recordID)
        var setup = makeVMFirstBootSetup()
        setup.isCurrent = { [weak self] in self?.vmSetupRuns[recordID] == run }
        let outcome = await setup.run(recordID: recordID, playbook: playbook, alreadySucceeded: succeeded)
        // The VM stopped during the run, and maybe started again with a run of its own.
        guard vmSetupRuns[recordID] == run else { return }
        switch outcome {
        case .cleanPointTaken:
            vmCleanPointTaken(recordID: recordID)
        case .notRestarted(let message):
            vmCleanPointTaken(recordID: recordID)
            vmCleanPointIssues[recordID] = .notRestarted(message)
        case .playbookFailed(let failure):
            vmSetupFailures[recordID] = failure
        case .interrupted:
            // Stopped or taken over: the next start is a first boot again.
            break
        case .cleanPointFailed(let message):
            vmLogger.error("Taking the clean point of VM \(recordID, privacy: .public) failed: \(message, privacy: .public)")
            // The next start goes straight to the clean point.
            vmSetupFailures.removeValue(forKey: recordID)
            vmPlaybookSucceeded.updateValue(playbook?.fingerprint, forKey: recordID)
            vmCleanPointIssues[recordID] = .notSaved(message)
        }
    }

    /// The tab's "Save clean point now" and "Skip and save clean point": takes the clean point
    /// without running the playbook, after the playbook that last succeeded in the VM, if any.
    /// `playbookFingerprint` is the clean point's otherwise.
    func saveVMCleanPoint(recordID: String, playbookFingerprint: String?) async throws {
        guard !vmPlaybookMayStillRun.contains(recordID) else {
            throw WorktreeVMManager.VMError(message: "Restart the VM first: its playbook may still be running")
        }
        guard let run = beginVMSetupRun(recordID) else { return }
        defer { endVMSetupRun(recordID, run) }
        let vm = VMIdentity.parse(recordID: recordID)
        vmCleanPointIssues.removeValue(forKey: recordID)
        let fingerprint = vmPlaybookSucceeded[recordID] ?? playbookFingerprint
        // Only the grants of the playbook this point is recorded with.
        let playbook = vmPlaybookSource(recordID: recordID).playbook
        let grants = playbook?.fingerprint == fingerprint ? playbook?.grants ?? [] : []
        do {
            try await vmManager.takeCleanPoint(
                worktreeID: vm.worktree, guest: vm.guest, playbookFingerprint: fingerprint, grants: grants)
        } catch let error as WorktreeVMManager.RestartFailed {
            vmCleanPointTaken(recordID: recordID)
            vmCleanPointIssues[recordID] = .notRestarted(error.message)
            return
        }
        vmCleanPointTaken(recordID: recordID)
    }

    /// Starts a setup run for VM `recordID`; nil while one is going, or while a playbook run the
    /// guest couldn't stop may still change the VM.
    private func beginVMSetupRun(_ recordID: String) -> UUID? {
        guard vmSetupRuns[recordID] == nil, !vmPlaybookMayStillRun.contains(recordID) else { return nil }
        let run = UUID()
        vmSetupRuns[recordID] = run
        return run
    }

    /// Ends setup run `run`, unless a stop already released it for a later one.
    private func endVMSetupRun(_ recordID: String, _ run: UUID) {
        if vmSetupRuns[recordID] == run { vmSetupRuns[recordID] = nil }
    }

    private func vmCleanPointTaken(recordID: String) {
        vmSetupFailures.removeValue(forKey: recordID)
        vmPlaybookSucceeded.removeValue(forKey: recordID)
    }

    /// Forgets VM `recordID`'s setup state when it is deleted: a VM created again is new.
    func forgetVMSetup(recordID: String) {
        vmCleanPointTaken(recordID: recordID)
        vmCleanPointIssues.removeValue(forKey: recordID)
        forgetVMSignIn(recordID: recordID)
    }

    private func makeVMFirstBootSetup() -> VMFirstBootSetup {
        VMFirstBootSetup(
            manager: vmManager,
            waitForHelper: { [vmManager] in await vmManager.waitForSetupHelper(recordID: $0) },
            runPlaybook: { [weak self] recordID, playbook in
                guard let self else { throw VMGuestClient.Failure.stopped }
                return try await runVMPlaybook(playbook, recordID: recordID)
            }
        )
    }

    /// Runs the playbook in `vmPlaybookRuns`, so a takeover cancels it, and then it counts as
    /// interrupted rather than failed.
    private func runVMPlaybook(_ playbook: VMPlaybook, recordID: String) async throws -> VMPlaybookResult {
        let vm = VMIdentity.parse(recordID: recordID)
        guard !vmTakenOver.contains(recordID) else { throw VMFirstBootSetup.TakenOver() }
        guard let client = vmManager.guestClient(for: vm.worktree, guest: vm.guest),
              let project = projectAndWorktree(withWorktreeId: vm.worktree)?.project else {
            throw VMGuestClient.Failure.stopped
        }
        let guest = VMPlaybookGuest(
            guest: vm.guest, transferHost: vmManager.transferDirectory(forWorktree: vm.worktree, guest: vm.guest),
            run: { try await client.run($0, timeoutSeconds: $1) },
            isRunning: { [vmManager] in vmManager.runningVMs[recordID] != nil })
        let checkout = URL(fileURLWithPath: project.path, isDirectory: true)
        let source = checkout.appendingPathComponent(VMPlaybookResolver.relativeDirectory, isDirectory: true)
        let context = VMPlaybookContext(kind: .worktree, projectName: project.name, hasWorktreeShare: true)
        let run = Task { [vmManager] in
            try await vmManager.playbookRunner.run(
                recordID: recordID, playbook: playbook, source: source, checkout: checkout, context: context, in: guest)
        }
        vmPlaybookRuns[recordID] = run
        defer { if vmPlaybookRuns[recordID] == run { vmPlaybookRuns[recordID] = nil } }
        let result = await run.result
        // A takeover cancels the run, which then ends as cancelled or with the guest's answer;
        // a run the guest couldn't stop is reported as such either way.
        if case .failure(let error) = result, error is VMPlaybookRunner.StopFailed {
            // Until the VM stops, which ends it. A run its VM's stop already released (a later boot
            // may be running) says nothing about the VM running now.
            if vmPlaybookRuns[recordID] == run, vmManager.runningVMs[recordID] != nil {
                vmPlaybookMayStillRun.insert(recordID)
            }
            throw error
        }
        if vmTakenOver.contains(recordID) { throw VMFirstBootSetup.TakenOver() }
        return try result.get()
    }

    /// The VM tab's "Stop": ends the playbook run without a takeover, so it counts as interrupted.
    func stopVMPlaybook(recordID: String) {
        vmPlaybookRuns[recordID]?.cancel()
    }

    // MARK: - New worktrees

    /// Creates the macOS VM of a worktree just created in a project that gives its new worktrees
    /// one, without booting it; its first boot runs the playbook and takes the clean point.
    /// Never fails the worktree: without a clone source the VM waits for the VM tab or an agent.
    func createVMForNewWorktree(_ worktree: Worktree, projectId: String) {
        guard let project = projects.first(where: { $0.id == projectId }) else { return }
        #if arch(arm64)
        let isAppleSilicon = true
        #else
        let isAppleSilicon = false
        #endif
        guard WorktreeVMManager.shouldCreateVM(
            requested: effectiveVMForNewWorktrees(for: project), isAppleSilicon: isAppleSilicon,
            goldenAvailable: (try? vmManager.vmSource(worktreeID: worktree.id, guest: .macOS)) != .unavailable,
            isRemote: project.host != nil || RemotePath.isReserved(worktree.id)
        ) else { return }
        do {
            try vmManager.createVM(worktreeID: worktree.id, guest: .macOS)
        } catch {
            vmLogger.error("Could not create the VM of a new worktree: \(error.localizedDescription, privacy: .public)")
        }
    }
}

private let vmLogger = Logger(subsystem: "io.nlopez.alas", category: "vm-setup")
