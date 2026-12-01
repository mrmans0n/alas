import AlasComputerUseKit
import AlasCore
import Foundation
import Observation

/// What a playbook run needs from the VM it runs in.
struct VMPlaybookGuest {
    var guest: VMGuestOS
    /// The VM's writable transfer share, on the host.
    var transferHost: URL
    /// Runs a shell command through the guest helper.
    var run: @MainActor (_ command: String, _ timeoutSeconds: Int) async throws -> VMGuestRunResult
    /// False once the VM stopped.
    var isRunning: @MainActor () -> Bool
}

/// What a playbook sees as `alas_*` variables.
struct VMPlaybookContext {
    enum Kind: String { case worktree, projectBase = "project_base" }
    var kind: Kind
    var projectName: String
    /// A project base draft has no worktree share.
    var hasWorktreeShare: Bool
}

struct VMPlaybookResult: Equatable {
    var exitCode: Int32?
    var timedOut: Bool
    /// Why it failed, from the log; nil for a run that succeeded.
    var summary: String?
}

/// Runs a project's playbook in a VM: stages it into the VM's transfer share, starts the
/// launcher detached through the guest helper, and follows its log and exit file from the host,
/// so a run isn't bound by the helper's 600-second command limit.
@MainActor @Observable
final class VMPlaybookRunner {
    struct Progress: Equatable {
        /// The run it belongs to: a run cancelled late leaves a newer run's progress alone.
        let runID: String
        var step: String?
        let log: URL
        let startedAt: Date
    }

    struct StartFailed: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The run had to end (cancelled, timed out, or failed), but the guest couldn't stop it: the
    /// detached playbook may still be changing the VM.
    struct StopFailed: LocalizedError {
        var errorDescription: String? {
            "Alas couldn't stop the playbook in the VM, so it may still be running. Restart the VM before running it again."
        }
    }

    /// Runs in progress, by registry id.
    private(set) var progress: [String: Progress] = [:]

    @ObservationIgnored var uvBinary: (VMGuestOS) async throws -> URL = { try await VMUVCache.standard.binary(for: $0) }
    @ObservationIgnored var resources = VMPlaybookPins.resources
    @ObservationIgnored var runnerID = VMPlaybookPins.runnerID
    @ObservationIgnored var runnerTag = VMPlaybookPins.runnerTag
    @ObservationIgnored var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var pollInterval: Duration = .seconds(1)
    @ObservationIgnored var deadline: TimeInterval = 2 * 60 * 60

    static let stagingDirectory = ".alas-provision"
    /// What progress reads each poll, and what a failure summary reads once.
    private static let progressTailBytes: UInt64 = 64 * 1024
    private static let summaryTailBytes: UInt64 = 1024 * 1024

    /// `checkout` is the repository `source` must stay inside; nil for a snapshot in Alas's own
    /// store.
    func run(
        recordID: String, playbook: VMPlaybook, source: URL, checkout: URL?, context: VMPlaybookContext,
        in guest: VMPlaybookGuest
    ) async throws -> VMPlaybookResult {
        let runID = UUID().uuidString
        let host = try await stage(playbook, from: source, checkout: checkout, runID: runID, context: context, guest: guest)
        let launcher = "/bin/sh '\(VMComputerUseRoute.transferGuestPath(for: guest.guest))/\(Self.stagingDirectory)/\(runID)/provision.sh'"
        let log = host.appendingPathComponent("log")
        // Cancelled while staging: the VM stopped, and a newer run may own it now.
        try Task.checkCancellation()
        let started = now()
        progress[recordID] = Progress(runID: runID, step: nil, log: log, startedAt: started)
        defer { if progress[recordID]?.runID == runID { progress[recordID] = nil } }

        do {
            let start = try await guest.run("\(launcher) start", 60)
            try Task.checkCancellation()
            guard start.exitCode == 0 else {
                throw StartFailed(message: "The playbook launcher didn't start: \(start.stderr.isEmpty ? start.stdout : start.stderr)")
            }
            while true {
                try await sleep(pollInterval)
                guard guest.isRunning() else { throw VMGuestClient.Failure.stopped }
                // A tail that names no step (one long task's output) keeps the last one shown.
                if let step = VMPlaybookLog.currentStep(in: Self.tail(of: log, bytes: Self.progressTailBytes)),
                   progress[recordID]?.runID == runID {
                    progress[recordID]?.step = step
                }
                if let code = Self.exitCode(in: host) {
                    return VMPlaybookResult(
                        exitCode: code, timedOut: false,
                        summary: code == 0 ? nil : VMPlaybookLog.failureSummary(in: Self.tail(of: log, bytes: Self.summaryTailBytes)))
                }
                if now().timeIntervalSince(started) >= deadline {
                    guard await stop(launcher, in: guest) else { throw StopFailed() }
                    return VMPlaybookResult(
                        exitCode: nil, timedOut: true,
                        summary: VMPlaybookLog.failureSummary(in: Self.tail(of: log, bytes: Self.summaryTailBytes)))
                }
            }
        } catch {
            if error is StopFailed { throw error }
            if guest.isRunning(), !(await stop(launcher, in: guest)) { throw StopFailed() }
            if Task.isCancelled || (error as? VMGuestClient.Failure) == .cancelled { throw CancellationError() }
            throw error
        }
    }

    /// Unstructured, so a cancelled run still reaches the guest. Whether the guest stopped it.
    private func stop(_ launcher: String, in guest: VMPlaybookGuest) async -> Bool {
        await Task { (try? await guest.run("\(launcher) stop", 30))?.exitCode == 0 }.value
    }

    /// Stages the run in a host-private directory beside the transfer share, checks it there, and
    /// only then renames it to `<transfer>/.alas-provision/<runID>/`, removing earlier runs. The
    /// guest never sees files that fail the checks.
    private func stage(
        _ playbook: VMPlaybook, from source: URL, checkout: URL?, runID: String, context: VMPlaybookContext,
        guest: VMPlaybookGuest
    ) async throws -> URL {
        guard let resources else { throw StartFailed(message: "Alas is missing its VMProvision resources.") }
        let uv = try await uvBinary(guest.guest)
        // The await can return after a cancellation: the staging may be a newer run's by now.
        try Task.checkCancellation()
        let fm = FileManager.default
        let transfer = guest.transferHost
        // Same volume as the share, so the rename below is atomic; outside it, so the guest
        // can't see it.
        let privateHost = transfer.deletingLastPathComponent()
            .appendingPathComponent(".alas-provision-staging-\(runID)", isDirectory: true)
        let staging = transfer.appendingPathComponent(Self.stagingDirectory, isDirectory: true)
        let host = staging.appendingPathComponent(runID, isDirectory: true)
        do {
            try stageFiles(
                playbook, from: source, checkout: checkout, into: privateHost, uv: uv, resources: resources,
                context: context, guest: guest.guest)
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            guard Darwin.rename(privateHost.path, host.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? fm.removeItem(at: privateHost)
            throw error
        }
        return host
    }

    private func stageFiles(
        _ playbook: VMPlaybook, from source: URL, checkout: URL?, into host: URL, uv: URL, resources: URL,
        context: VMPlaybookContext, guest: VMGuestOS
    ) throws {
        let fm = FileManager.default
        let changed = StartFailed(message: "The playbook changed while Alas was copying it. Run it again.")
        let files = host.appendingPathComponent("vm", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        for path in playbook.files {
            // Checked again here: the source may have changed while uv downloaded.
            guard let file = RepoConfigStore.confinedRegularFile(
                source.appendingPathComponent(path), under: source, checkout: checkout) else { throw changed }
            let destination = files.appendingPathComponent(path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: file).write(to: destination)
        }
        // The fingerprint was taken from the checkout earlier: run only the bytes it names.
        let copied = VMPlaybookResolver.resolve(directory: files, checkout: nil, guest: guest, runnerTag: runnerTag)
        guard copied.playbook?.fingerprint == playbook.fingerprint else { throw changed }
        try fm.copyItem(at: uv, to: host.appendingPathComponent("uv"))
        for name in ["provision.sh", "requirements.txt"] {
            try fm.copyItem(at: resources.appendingPathComponent(name), to: host.appendingPathComponent(name))
        }
        let env = """
            ALAS_GUEST_OS='\(guest.wireName)'
            ALAS_ENTRY='\(playbook.entry)'
            ALAS_RUNNER_ID='\(runnerID)'
            ALAS_PYTHON='\(VMPlaybookPins.python)'

            """
        try Data(env.utf8).write(to: host.appendingPathComponent("run.env"))
        try JSONSerialization.data(withJSONObject: Self.variables(guest: guest, context: context), options: [.sortedKeys])
            .write(to: host.appendingPathComponent("alas-vars.json"))
    }

    static func variables(guest: VMGuestOS, context: VMPlaybookContext) -> [String: Any] {
        var variables: [String: Any] = [
            "alas_guest_os": guest.wireName,
            "alas_context": context.kind.rawValue,
            "alas_transfer_dir": VMComputerUseRoute.transferGuestPath(for: guest),
            "alas_project_name": context.projectName,
        ]
        if context.hasWorktreeShare {
            variables["alas_worktree_dir"] = guest == .linux
                ? LinuxCloudInit.shareMountPoint + "/worktree" : "/Volumes/My Shared Files/worktree"
        }
        // The golden's fixed, documented account password: not a secret.
        if guest == .macOS { variables["ansible_become_password"] = VMGuestAccount.alas.password }
        return variables
    }

    private static func exitCode(in host: URL) -> Int32? {
        guard let text = try? String(contentsOf: host.appendingPathComponent("exit"), encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The log's last `bytes`, starting at a line: a tail that begins mid-line drops that fragment,
    /// so text inside a long line is never read as a step or a failure.
    static func tail(of log: URL, bytes: UInt64) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let offset = size > bytes ? size - bytes : 0
        try? handle.seek(toOffset: offset)
        var data = (try? handle.readToEnd()) ?? Data()
        if offset > 0 {
            guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else { return "" }
            data = data[data.index(after: newline)...]
        }
        return String(decoding: data, as: UTF8.self)
    }
}
