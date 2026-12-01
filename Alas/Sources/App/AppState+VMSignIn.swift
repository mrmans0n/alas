import AlasComputerUseKit
import AlasCore
import Foundation
import os

extension AppState {
    static let vmSignInCheckTimeoutSeconds = 30

    /// The steps VM `recordID`'s project declares for its guest, read from the primary checkout.
    func vmSignInSteps(recordID: String) -> [VMSignInStep] {
        let vm = VMIdentity.parse(recordID: recordID)
        guard let project = projectAndWorktree(withWorktreeId: vm.worktree)?.project, project.host == nil else { return [] }
        let checkout = URL(fileURLWithPath: project.path, isDirectory: true)
        return repoConfig(worktreeRoot: checkout)?.vmSignIn.steps(for: vm.guest) ?? []
    }

    /// Checks VM `recordID`'s sign-in steps after it started, and notifies when the VM starts
    /// waiting for the person. Claims its run before returning, so a stop right after the start
    /// already ends it.
    func startVMSignInRefresh(recordID: String) {
        let run = beginVMSignInRun(recordID)
        Task { await refreshVMSignIn(recordID: recordID, run: run, notify: true) }
    }

    /// The tab's "Check again": runs every step's check in VM `recordID` again.
    func refreshVMSignIn(recordID: String) async {
        await refreshVMSignIn(recordID: recordID, run: beginVMSignInRun(recordID), notify: false)
    }

    /// "Mark as done" for a step without a check.
    func confirmVMSignIn(recordID: String, stepID: String) {
        do {
            try vmManager.confirmSignIn(recordID: recordID, stepID: stepID)
        } catch {
            vmSignInLogger.error("Saving sign-in step \(stepID, privacy: .public) of VM \(recordID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return
        }
        // Only a running VM has a state; its next start reads the confirmation.
        guard vmSignIn[recordID] != nil else { return }
        reevaluateVMSignIn(recordID: recordID, steps: vmSignInSteps(recordID: recordID))
    }

    /// Forgets VM `recordID`'s sign-in state when it stops or is deleted. A check still running
    /// publishes nothing.
    func forgetVMSignIn(recordID: String) {
        vmSignInRuns[recordID] = nil
        vmSignIn[recordID] = nil
        vmSignInChecks[recordID] = nil
    }

    private func beginVMSignInRun(_ recordID: String) -> UUID {
        let run = UUID()
        vmSignInRuns[recordID] = run
        return run
    }

    /// Whether sign-in run `run` may still publish: the VM runs and no later run replaced it, as
    /// a stop or a restart (a reset swaps the disk under it) does.
    private func isCurrentVMSignInRun(_ recordID: String, _ run: UUID) -> Bool {
        vmSignInRuns[recordID] == run && vmManager.runningVMs[recordID] != nil
    }

    /// Runs every step's check in VM `recordID`, then re-evaluates its state. With `notify`,
    /// posts a notification when the VM starts waiting for the person.
    private func refreshVMSignIn(recordID: String, run: UUID, notify: Bool) async {
        guard isCurrentVMSignInRun(recordID, run) else { return }
        let steps = vmSignInSteps(recordID: recordID)
        guard !steps.isEmpty else {
            vmSignIn[recordID] = nil
            vmSignInChecks[recordID] = nil
            return
        }
        let before = vmSignIn[recordID]
        vmSignInChecks[recordID] = [:]
        vmSignIn[recordID] = .checking
        var checks: [String: VMSignInCheck] = [:]
        // Manual steps need no helper: with no check to run, they show right away.
        if steps.contains(where: { $0.check != nil }) {
            let vm = VMIdentity.parse(recordID: recordID)
            let helperReady = await vmManager.waitForSetupHelper(recordID: recordID)
            guard isCurrentVMSignInRun(recordID, run) else { return }
            if helperReady, let client = vmManager.guestClient(for: vm.worktree, guest: vm.guest) {
                for step in steps {
                    guard let check = step.check else { continue }
                    let result = try? await client.run(check, timeoutSeconds: Self.vmSignInCheckTimeoutSeconds)
                    guard isCurrentVMSignInRun(recordID, run) else { return }
                    checks[step.id] = result.map { $0.timedOut ? .timedOut : ($0.exitCode == 0 ? .passed : .failed) } ?? .failed
                }
            } else {
                // The helper never answered, though this run is still the VM's: its checks count as
                // timed out, so the steps and "Check again" stay in the tab instead of `.checking`.
                for step in steps where step.check != nil { checks[step.id] = .timedOut }
            }
        }
        vmSignInChecks[recordID] = checks
        let state = reevaluateVMSignIn(recordID: recordID, steps: steps)
        guard notify, case .waiting(let pending) = state else { return }
        if case .waiting? = before { return }
        notifyVMSignIn(recordID: recordID, pending: pending)
    }

    @discardableResult
    private func reevaluateVMSignIn(recordID: String, steps: [VMSignInStep]) -> VMSignInState {
        let state = VMSignInState.evaluate(
            steps: steps, checks: vmSignInChecks[recordID] ?? [:],
            confirmed: vmManager.signInConfirmations(recordID: recordID))
        vmSignIn[recordID] = state
        return state
    }

    private func notifyVMSignIn(recordID: String, pending: [VMSignInPending]) {
        let vm = VMIdentity.parse(recordID: recordID)
        guard let (project, worktree) = projectAndWorktree(withWorktreeId: vm.worktree) else { return }
        let kind = vm.guest == .linux ? "Linux" : "macOS"
        harness.notifications.notifyVMSignIn(
            title: "\(worktree.title)'s \(kind) VM needs you to sign in",
            body: pending.map(\.step.title).joined(separator: ", "),
            projectId: project.id, worktreeId: worktree.id)
    }
}

private let vmSignInLogger = Logger(subsystem: "io.nlopez.alas", category: "vm-sign-in")
