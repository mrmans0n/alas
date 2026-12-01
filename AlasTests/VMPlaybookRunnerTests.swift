import AlasCore
import Foundation
import Testing
@testable import Alas
@testable import AlasComputerUseKit

@MainActor
struct VMPlaybookRunnerTests {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vm-playbook-runner-\(UUID().uuidString)", isDirectory: true)
    private var source: URL { root.appendingPathComponent("source", isDirectory: true) }
    private var transfer: URL { root.appendingPathComponent("transfer", isDirectory: true) }
    private static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Alas/Resources/VMProvision", isDirectory: true)
    private let playbookFiles = ["macos.yml", "roles/My Role/tasks/main.yml"]
    private static let runnerTag = "test-runner"
    private let baseContext = VMPlaybookContext(kind: .projectBase, projectName: "Alas", hasWorktreeShare: false)

    @MainActor private final class Guest {
        var commands: [String] = []
        var running = true
        /// Thrown by the launcher's start command.
        var startError: (any Error)?
        /// What the launcher's stop command exits with.
        var stopExitCode: Int32 = 0
    }

    private func guest(_ fake: Guest) -> VMPlaybookGuest {
        VMPlaybookGuest(
            guest: .macOS, transferHost: transfer,
            run: { command, _ in
                fake.commands.append(command)
                if command.hasSuffix(" start"), let error = fake.startError { throw error }
                let exitCode = command.hasSuffix(" stop") ? fake.stopExitCode : 0
                return VMGuestRunResult(exitCode: exitCode, stdout: "", stderr: "", truncated: false, timedOut: false)
            },
            isRunning: { fake.running })
    }

    private func makeRunner() throws -> VMPlaybookRunner {
        for path in playbookFiles {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("- hosts: localhost\n".utf8).write(to: url)
        }
        let uv = root.appendingPathComponent("uv")
        try Data("#!/bin/sh\n".utf8).write(to: uv)
        let runner = VMPlaybookRunner()
        runner.resources = Self.resources
        runner.uvBinary = { _ in uv }
        runner.runnerTag = Self.runnerTag
        runner.pollInterval = .zero
        return runner
    }

    /// The source directory's playbook, as a checkout's would resolve.
    private func resolvedPlaybook() throws -> VMPlaybook {
        let resolved = VMPlaybookResolver.resolve(directory: source, checkout: nil, guest: .macOS, runnerTag: Self.runnerTag)
        let playbook = try #require(resolved.playbook)
        #expect(playbook.files == playbookFiles)
        return playbook
    }

    /// The single run directory under the transfer share.
    private func runDirectory() throws -> URL {
        let staging = transfer.appendingPathComponent(".alas-provision", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        return staging.appendingPathComponent(try #require(names.first), isDirectory: true)
    }

    @Test func aRunStagesThePlaybookStartsTheLauncherAndEndsWithItsExitFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = Guest()
        let runner = try makeRunner()
        let playbook = try resolvedPlaybook()
        var polls = 0
        var stepSeen: String?
        runner.sleep = { [unowned runner] _ in
            polls += 1
            let run = try runDirectory()
            if polls == 1 { try Data("ALAS: installing\nTASK [Install jq] ****\n".utf8).write(to: run.appendingPathComponent("log")) }
            if polls == 2 {
                stepSeen = runner.progress["vm"]?.step
                try Data("0\n".utf8).write(to: run.appendingPathComponent("exit"))
            }
        }

        let result = try await runner.run(
            recordID: "vm", playbook: playbook, source: source, checkout: root, context: baseContext, in: guest(fake))

        #expect(result == VMPlaybookResult(exitCode: 0, timedOut: false, summary: nil))
        let run = try runDirectory()
        #expect(fake.commands == ["/bin/sh '/Volumes/My Shared Files/transfer/.alas-provision/\(run.lastPathComponent)/provision.sh' start"])
        for path in ["vm/macos.yml", "vm/roles/My Role/tasks/main.yml", "uv", "provision.sh", "requirements.txt"] {
            #expect(FileManager.default.fileExists(atPath: run.appendingPathComponent(path).path), "\(path)")
        }
        let env = try String(contentsOf: run.appendingPathComponent("run.env"), encoding: .utf8)
        #expect(env.contains("ALAS_ENTRY='macos.yml'") && env.contains("ALAS_GUEST_OS='macos'"))
        let vars = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: run.appendingPathComponent("alas-vars.json"))) as? [String: Any])
        #expect(vars["alas_context"] as? String == "project_base")
        #expect(vars["alas_worktree_dir"] == nil)
        #expect(stepSeen == "Install jq")
        #expect(runner.progress["vm"] == nil)
    }

    @Test func aFailedRunReportsItsExitStatusAndFatalLines() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = transfer.appendingPathComponent(".alas-provision/old", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let runner = try makeRunner()
        let playbook = try resolvedPlaybook()
        runner.sleep = { _ in
            let run = try runDirectory()
            try Data("TASK [Install jq] ***\nfatal: [localhost]: FAILED! => {}\n".utf8).write(to: run.appendingPathComponent("log"))
            try Data("2\n".utf8).write(to: run.appendingPathComponent("exit"))
        }

        let result = try await runner.run(
            recordID: "vm", playbook: playbook, source: source, checkout: root, context: baseContext, in: guest(Guest()))

        #expect(result == VMPlaybookResult(exitCode: 2, timedOut: false, summary: "fatal: [localhost]: FAILED! => {}"))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    /// A file edited after the fingerprint was taken would run bytes nothing recorded.
    @Test func aPlaybookThatChangesAfterResolutionNeverStarts() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = Guest()
        let runner = try makeRunner()
        let playbook = try resolvedPlaybook()
        try Data("- hosts: localhost\n  tasks: []\n".utf8).write(to: source.appendingPathComponent("macos.yml"))

        await #expect(throws: VMPlaybookRunner.StartFailed.self) {
            try await runner.run(
                recordID: "vm", playbook: playbook, source: source, checkout: root, context: baseContext, in: guest(fake))
        }
        #expect(fake.commands.isEmpty)
        #expect(runner.progress["vm"] == nil)
    }

    /// A listed file swapped for a symlink out of the source after resolution is never copied
    /// into the VM-visible share, and the run leaves nothing there.
    @Test func aPlaybookFileSwappedForAnEscapingSymlinkIsNeverStaged() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = Guest()
        let runner = try makeRunner()
        let playbook = try resolvedPlaybook()
        let outside = root.appendingPathComponent("secret.yml")
        try Data("- hosts: localhost\n".utf8).write(to: outside)
        let listed = source.appendingPathComponent("roles/My Role/tasks/main.yml")
        try FileManager.default.removeItem(at: listed)
        try FileManager.default.createSymbolicLink(at: listed, withDestinationURL: outside)

        await #expect(throws: VMPlaybookRunner.StartFailed.self) {
            try await runner.run(
                recordID: "vm", playbook: playbook, source: source, checkout: root, context: baseContext, in: guest(fake))
        }
        #expect(fake.commands.isEmpty)
        try expectNothingStaged()
    }

    /// `.alas/vm` swapped for a symlink out of the checkout after resolution is never copied.
    @Test func aPlaybookDirectorySwappedOutOfTheCheckoutIsNeverStaged() async throws {
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-playbook-outside-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let fake = Guest()
        let runner = try makeRunner()
        let playbook = try resolvedPlaybook()
        try FileManager.default.moveItem(at: source, to: outside)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: outside)

        await #expect(throws: VMPlaybookRunner.StartFailed.self) {
            try await runner.run(
                recordID: "vm", playbook: playbook, source: source, checkout: root, context: baseContext, in: guest(fake))
        }
        #expect(fake.commands.isEmpty)
        try expectNothingStaged()
    }

    /// Neither the transfer share nor the private staging beside it holds anything of the run.
    private func expectNothingStaged() throws {
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: transfer.path)) ?? []).isEmpty)
        let beside = try FileManager.default.contentsOfDirectory(atPath: transfer.deletingLastPathComponent().path)
        #expect(!beside.contains { $0.hasPrefix(".alas-provision-staging-") })
    }

    /// A run cancelled while it fetched uv returns to a VM that may have started again: the
    /// staging is the newer run's, so it touches nothing and sends nothing.
    @Test func aRunCancelledWhileFetchingUVLeavesTheStagingAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = Guest()
        let runner = try makeRunner()
        let playbook = try resolvedPlaybook()
        let newer = transfer.appendingPathComponent(".alas-provision/newer", isDirectory: true)
        try FileManager.default.createDirectory(at: newer, withIntermediateDirectories: true)
        let uv = root.appendingPathComponent("uv")
        runner.uvBinary = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return uv
        }
        let context = baseContext
        let run = Task { [source] in
            try await runner.run(
                recordID: "vm", playbook: playbook, source: source, checkout: root, context: context, in: guest(fake))
        }

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(fake.commands.isEmpty)
        #expect(FileManager.default.fileExists(atPath: newer.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: newer.deletingLastPathComponent().path) == ["newer"])
        #expect(runner.progress["vm"] == nil)
    }

    enum Ending: CaseIterable {
        case cancelledWhileStarting, cancelled, deadline, vmStopped, cancelledButStopFails, deadlineButStopFails
    }

    /// A run that doesn't end by itself is stopped in the guest, unless the VM itself is gone.
    @Test(arguments: Ending.allCases)
    func aRunThatDoesNotFinishIsStopped(_ ending: Ending) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = Guest()
        let runner = try makeRunner()
        let playbook = try resolvedPlaybook()
        var clock = Date(timeIntervalSince1970: 0)
        runner.now = { clock }
        if ending == .cancelledWhileStarting { fake.startError = CancellationError() }
        if ending == .cancelledButStopFails || ending == .deadlineButStopFails { fake.stopExitCode = 1 }
        runner.sleep = { _ in
            switch ending {
            case .cancelledWhileStarting: Issue.record("A run that never started was polled")
            case .cancelled, .cancelledButStopFails: throw CancellationError()
            case .deadline, .deadlineButStopFails: clock = clock.addingTimeInterval(2 * 60 * 60)
            case .vmStopped: fake.running = false
            }
        }

        let outcome = await Result {
            try await runner.run(
                recordID: "vm", playbook: playbook, source: source, checkout: root, context: baseContext, in: guest(fake))
        }

        switch (ending, outcome) {
        case (.cancelled, .failure(let error)), (.cancelledWhileStarting, .failure(let error)):
            #expect(error is CancellationError)
        case (.deadline, .success(let result)): #expect(result.timedOut && result.exitCode == nil)
        case (.vmStopped, .failure(let error)): #expect((error as? VMGuestClient.Failure) == .stopped)
        case (.cancelledButStopFails, .failure(let error)), (.deadlineButStopFails, .failure(let error)):
            #expect(error is VMPlaybookRunner.StopFailed)
        default: Issue.record("Unexpected outcome \(outcome) for \(ending)")
        }
        #expect(fake.commands.last?.hasSuffix("provision.sh' stop") == (ending != .vmStopped))
    }

    // MARK: - The launcher, spawned the way the macOS guest helper spawns commands

    /// Stages `provision.sh` with a fake `uv` whose `ansible-playbook` runs `playbookBody`.
    private func stageLauncher(playbookBody: String) throws -> URL {
        let run = root.appendingPathComponent("run", isDirectory: true)
        try FileManager.default.createDirectory(at: run.appendingPathComponent("vm"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: Self.resources.appendingPathComponent("provision.sh"), to: run.appendingPathComponent("provision.sh"))
        try Data("ansible-core==0\n".utf8).write(to: run.appendingPathComponent("requirements.txt"))
        try Data("- hosts: localhost\n".utf8).write(to: run.appendingPathComponent("vm/macos.yml"))
        try Data("""
            ALAS_GUEST_OS='macos'
            ALAS_ENTRY='macos.yml'
            ALAS_RUNNER_ID='test'
            ALAS_PYTHON='3.13'
            ALAS_STATE_DIR='\(root.appendingPathComponent("state").path)'

            """.utf8).write(to: run.appendingPathComponent("run.env"))
        let uv = run.appendingPathComponent("uv")
        try Data("""
            #!/bin/sh
            # Fake uv: `venv <dir>` makes a venv whose ansible-playbook runs the test's body.
            case "$1" in
            venv)
                for last; do :; done
                mkdir -p "$last/bin"
                printf '#!/bin/sh\\n%s\\n' '\(playbookBody)' >"$last/bin/ansible-playbook"
                chmod 755 "$last/bin/ansible-playbook" ;;
            esac
            exit 0

            """.utf8).write(to: uv)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uv.path)
        return run
    }

    private func helperRun(_ command: String) async -> VMGuestRunResult {
        await VMGuestShellRunner().run(command, timeout: .seconds(30))
    }

    private func waitForFile(_ url: URL, seconds: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !FileManager.default.fileExists(atPath: url.path) {
            guard Date() < deadline else { throw CancellationError() }
            await Task.yield()
        }
    }

    @Test func theLauncherReturnsAtOnceAndItsDetachedRunWritesTheExitStatus() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try stageLauncher(playbookBody: "echo \"TASK [Fake task] ***\"; exit 2")

        let start = await helperRun("/bin/sh '\(run.path)/provision.sh' start")
        #expect(start.exitCode == 0 && !start.timedOut)

        try await waitForFile(run.appendingPathComponent("exit"))
        #expect(try String(contentsOf: run.appendingPathComponent("exit"), encoding: .utf8) == "2\n")
        #expect(try String(contentsOf: run.appendingPathComponent("log"), encoding: .utf8).contains("TASK [Fake task]"))
    }

    @Test func aTailThatStartsMidLineDropsTheFragment() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("log")
        // 30 + 21 bytes; the last 40 start mid-line at "t TASK [Bogus] ***".
        try Data("ALAS: output TASK [Bogus] ***\nTASK [Real step] ***\n".utf8).write(to: log)
        let tail = VMPlaybookRunner.tail(of: log, bytes: 40)
        #expect(tail == "TASK [Real step] ***\n")
        #expect(VMPlaybookLog.currentStep(in: tail) == "Real step")
    }

    @Test func stopEndsTheRunAndEverythingItStarted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let run = try stageLauncher(playbookBody: "echo started; sleep 300")
        let pgidFile = run.appendingPathComponent("pgid")
        // Whatever happens below, never leave the run's `sleep 300` behind.
        defer {
            if let text = try? String(contentsOf: pgidFile, encoding: .utf8),
               let group = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               group > 1, group != getpgrp() {
                kill(-group, SIGKILL)
            }
        }
        _ = await helperRun("/bin/sh '\(run.path)/provision.sh' start")
        let log = run.appendingPathComponent("log")
        let deadline = Date().addingTimeInterval(20)
        while (try? String(contentsOf: log, encoding: .utf8))?.contains("started") != true {
            guard Date() < deadline else {
                Issue.record("The run never started")
                return
            }
            await Task.yield()
        }
        let pgid = try String(contentsOf: pgidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let group = try #require(Int32(pgid))
        try #require(group > 1 && group != getpgrp())

        let stop = await helperRun("/bin/sh '\(run.path)/provision.sh' stop")

        #expect(stop.exitCode == 0)
        // Orphans of the killed run are reaped by launchd; until then the group still answers.
        let gone = Date().addingTimeInterval(20)
        while await helperRun("/bin/kill -s 0 -- -\(pgid)").exitCode == 0 {
            guard Date() < gone else {
                Issue.record("The run's process group outlived stop")
                return
            }
            await Task.yield()
        }
        #expect(!FileManager.default.fileExists(atPath: run.appendingPathComponent("exit").path))
    }
}

private extension Result where Failure == any Error {
    @MainActor init(_ body: @MainActor () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
