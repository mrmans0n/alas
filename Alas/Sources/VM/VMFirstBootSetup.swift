import AlasComputerUseKit
import AlasCore
import Foundation

/// Why a VM's playbook didn't succeed.
struct VMSetupFailure: Equatable {
    /// Nil when the run timed out, was killed, or never started.
    var exitCode: Int32?
    var timedOut: Bool
    /// From the run's log, or why it couldn't start.
    var summary: String?
    /// The guest couldn't stop the run: it may still change the VM until the VM stops.
    var mayStillRun = false
}

/// A new VM's first boot: once its guest helper answers, runs the project's playbook for the
/// VM's guest, then takes the VM's clean point. A failed run leaves the VM running with no clean
/// point.
@MainActor
struct VMFirstBootSetup {
    enum Outcome: Equatable {
        case cleanPointTaken
        case playbookFailed(VMSetupFailure)
        /// The helper never answered, the VM stopped, or the user took it over or stopped the run:
        /// nothing is recorded, and the next start tries again.
        case interrupted
        /// The playbook succeeded (or there was none), but the clean point couldn't be taken.
        case cleanPointFailed(String)
        /// The clean point was taken, but the VM couldn't start again afterwards.
        case notRestarted(String)
    }

    /// Thrown by `runPlaybook` when the user took the VM over mid-run.
    struct TakenOver: Error {}

    let manager: WorktreeVMManager
    /// Waits until VM `recordID`'s guest helper says hello; false when it never does.
    let waitForHelper: (_ recordID: String) async -> Bool
    /// Runs `playbook` in VM `recordID`.
    let runPlaybook: (_ recordID: String, _ playbook: VMPlaybook) async throws -> VMPlaybookResult
    /// Whether this run still owns the VM's setup. A stop hands it to the VM's next start, so a
    /// run that outlived its VM must not touch the one started after it.
    var isCurrent: () -> Bool = { true }

    enum PlaybookOutcome: Equatable {
        case succeeded, failed(VMSetupFailure), helperUnavailable, interrupted
    }

    func executePlaybook(recordID: String, playbook: VMPlaybook?) async -> PlaybookOutcome {
        let helperReady = await waitForHelper(recordID)
        guard !Task.isCancelled, isCurrent() else { return .interrupted }
        guard helperReady else { return .helperUnavailable }
        guard let playbook else { return .succeeded }
        let result: VMPlaybookResult
        do {
            result = try await runPlaybook(recordID, playbook)
        } catch {
            // Checked first: a run that couldn't be stopped is never just interrupted.
            if error is VMPlaybookRunner.StopFailed {
                return .failed(VMSetupFailure(
                    exitCode: nil, timedOut: false,
                    summary: "Alas couldn't stop the playbook in the VM, so it may still be running. Restart the VM before running it again.",
                    mayStillRun: true))
            }
            if error is TakenOver || error is CancellationError || manager.runningVMs[recordID] == nil {
                return .interrupted
            }
            return .failed(VMSetupFailure(exitCode: nil, timedOut: false, summary: error.localizedDescription))
        }
        guard !Task.isCancelled, isCurrent() else { return .interrupted }
        guard result.exitCode == 0 else {
            return .failed(VMSetupFailure(exitCode: result.exitCode, timedOut: result.timedOut, summary: result.summary))
        }
        return .succeeded
    }

    /// Without a playbook, or with one that already succeeded, goes straight to the clean point.
    func run(recordID: String, playbook: VMPlaybook?, alreadySucceeded: Bool = false) async -> Outcome {
        switch await executePlaybook(recordID: recordID, playbook: alreadySucceeded ? nil : playbook) {
        case .succeeded: break
        case .failed(let failure): return .playbookFailed(failure)
        case .helperUnavailable, .interrupted: return .interrupted
        }
        let vm = VMIdentity.parse(recordID: recordID)
        do {
            try await manager.takeCleanPoint(
                worktreeID: vm.worktree, guest: vm.guest, playbookFingerprint: playbook?.fingerprint,
                publishTemplate: playbook != nil, grants: playbook?.grants ?? [])
        } catch let error as WorktreeVMManager.RestartFailed {
            return .notRestarted(error.message)
        } catch {
            return .cleanPointFailed(error.localizedDescription)
        }
        return .cleanPointTaken
    }
}

/// A first-boot clean point that went wrong after the playbook, for the VM tab's callout.
enum VMCleanPointIssue: Equatable {
    /// The clean point couldn't be taken; "Save clean point now" tries again.
    case notSaved(String)
    /// The clean point was taken, but the VM couldn't start again afterwards.
    case notRestarted(String)

    var message: String {
        switch self {
        case .notSaved(let reason):
            let phrase = reason.hasSuffix(".") ? String(reason.dropLast()) : reason
            return "Couldn't save this VM's clean point: \(phrase)."
        case .notRestarted(let message):
            return message
        }
    }
}
