import Foundation
import Testing
@testable import Alas

private actor StreamLines {
    private var values: [String] = []

    func append(_ value: String) { values.append(value) }
    func contains(_ value: String) -> Bool { values.contains(value) }
}

/// Exercises `ProcessGGCommandRunner`'s pipe-lifecycle handling (readability
/// handlers on both stdout/stderr, closing the parent's write ends after
/// `process.run()`) against a trivial `/bin/sh` subprocess. This does not
/// depend on the `gg` binary being installed.
///
/// Every test wraps its `for try await` consumption in a timeout so a
/// regression back to the missing-write-end-close deadlock (or a blocking
/// `readDataToEndOfFile` on stderr) fails the test visibly instead of
/// hanging the suite forever.
struct GGCommandRunningStreamingTests {
    /// The deadline only bounds a regression that never finishes; passing
    /// runs return as soon as the stream ends. Loaded CI shards have taken
    /// more than 5 seconds to spawn and reap a trivial `/bin/sh -c printf`.
    private func collectWithTimeout(
        _ stream: AsyncThrowingStream<String, Error>,
        seconds: UInt64 = 30
    ) async throws -> [String] {
        try await withThrowingTaskGroup(of: [String].self) { group in
            group.addTask {
                var lines: [String] = []
                for try await line in stream { lines.append(line) }
                return lines
            }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                throw TimeoutError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private struct TimeoutError: Error {}

    /// SIGTERM grace for the detached-child tests, standing in for the
    /// production 2s. The children under test ignore SIGTERM, so the grace
    /// always runs to completion; it only has to outlast the fork that
    /// spawns the detached child, which takes milliseconds.
    private static let detachedChildTerminationGrace: UInt64 = 500_000_000

    private func fixturePID(at file: URL) -> pid_t? {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0 else { return nil }
        return pid
    }

    private func waitForFixture(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw TimeoutError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Startup is outside the termination grace. The watchdog's timer is
    /// covered separately; these fixtures exercise its real SIGTERM cleanup
    /// after the Python handlers and detached launcher report readiness.
    private func terminateReadyProcessTree(
        script: String,
        environment: [String: String],
        childPIDFile: URL,
        graceNanoseconds: UInt64
    ) async throws -> pid_t {
        let rootPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-root-\(UUID().uuidString).pid")
        let readyFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-ready-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: rootPIDFile) }
        defer { try? FileManager.default.removeItem(at: readyFile) }
        var env = environment
        let treeID = UUID().uuidString
        env["ALAS_GG_PROCESS_TREE_ID"] = treeID
        env["ROOT_PID_FILE"] = rootPIDFile.path
        env["ROOT_READY"] = readyFile.path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", #"/usr/bin/python3 -c "$1" & wait "$!""#,
            "alas-process-tree-fixture",
            "import os\nos.setsid()\nopen(os.environ['ROOT_PID_FILE'], 'w').write(str(os.getpid()))\n" + script,
        ]
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        let tree = GGStreamingProcessTree(
            process: process,
            environmentMarker: "ALAS_GG_PROCESS_TREE_ID=\(treeID)"
        )
        process.terminationHandler = { [weak tree] _ in tree?.rootDidExit() }
        try process.run()
        var transferredChild = false
        defer {
            for identity in ACPTerminal.collectChildDescendants(of: process.processIdentifier) {
                if ACPTerminal.currentlyMatching([identity]).contains(identity) { kill(identity.pid, SIGKILL) }
            }
            if !transferredChild, let pid = fixturePID(at: childPIDFile) { kill(pid, SIGKILL) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        try await waitForFixture { fixturePID(at: rootPIDFile) != nil || !process.isRunning }
        let rootPID = try #require(fixturePID(at: rootPIDFile))
        let rootIdentity = try #require(ACPTerminal.childProcessKey(of: rootPID, parentPID: process.processIdentifier))
        let wrapperIdentity = try #require(ACPTerminal.processKey(of: process.processIdentifier))
        tree.start(rootIdentity: rootIdentity, wrapperIdentity: wrapperIdentity)
        do {
            try await waitForFixture { FileManager.default.fileExists(atPath: readyFile.path) || !process.isRunning }
            try #require(FileManager.default.fileExists(atPath: readyFile.path))
        } catch {
            await BlockingWork.run { tree.terminateAndWait(graceNanoseconds: graceNanoseconds) }
            throw error
        }
        await BlockingWork.run { tree.terminateAndWait(graceNanoseconds: graceNanoseconds) }
        let childPID = try #require(fixturePID(at: childPIDFile))
        transferredChild = true
        return childPID
    }

    @Test func terminationHandlerDoesNotRetainProcessTree() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Packages/AlasCore/Sources/AlasIntegrations/Integrations/GG/GGService.swift"),
            encoding: .utf8
        )
        #expect(source.contains("process.terminationHandler = { [weak processTree] proc in"))
    }

    @Test func trackingStopsAfterFinalKillSweep() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Packages/AlasCore/Sources/AlasIntegrations/Integrations/GG/GGStreamingProcessTree.swift"),
            encoding: .utf8
        )
        let helper = try #require(source.range(of: "private func signalRootAndGroup"))
        let termination = source[..<helper.lowerBound]
        let kill = try #require(termination.range(of: "signalRootAndGroup(pid, signal: SIGKILL)"))
        let tail = termination[kill.lowerBound...]
        let sweep = try #require(tail.range(of: "refreshDescendants()"))
        let stop = try #require(tail.range(of: "stopTracking()"))
        #expect(sweep.lowerBound < stop.lowerBound)
        #expect(tail[..<stop.lowerBound].contains("repeat {"))
    }

    @Test func rootIdentityIsValidatedBeforeGroupSignals() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Packages/AlasCore/Sources/AlasIntegrations/Integrations/GG/GGStreamingProcessTree.swift"),
            encoding: .utf8
        )
        let start = try #require(source.range(of: "private func signalRootAndGroup"))
        let end = try #require(source.range(of: "private func rootExitSnapshot", range: start.upperBound ..< source.endIndex))
        let helper = source[start.lowerBound ..< end.lowerBound]
        let validation = try #require(helper.range(of: "ACPTerminal.currentlyMatching(Set([rootIdentity])).contains(rootIdentity)"))
        let groupSignal = try #require(helper.range(of: "Foundation.kill(-pid, signal)"))
        #expect(validation.lowerBound < groupSignal.lowerBound)
    }

    @Test func exitedProcessesReleaseForkSources() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Packages/AlasCore/Sources/AlasIntegrations/Integrations/GG/GGStreamingProcessTree.swift"),
            encoding: .utf8
        )
        #expect(source.contains("watchExit: true"))
        #expect(source.contains("forkSources.removeValue(forKey: pid)"))
    }

    @Test func trackingUsesLaunchGatedRootIdentity() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let treeSource = try String(
            contentsOf: root.appendingPathComponent("Packages/AlasCore/Sources/AlasIntegrations/Integrations/GG/GGStreamingProcessTree.swift"),
            encoding: .utf8
        )
        #expect(treeSource.contains("func start(\n        rootIdentity: ACPTerminal.DescendantKey,\n        wrapperIdentity: ACPTerminal.DescendantKey"))
        #expect(treeSource.contains("ACPTerminal.currentlyMatching(Set([rootIdentity, wrapperIdentity]))"))

        let serviceSource = try String(
            contentsOf: root.appendingPathComponent("Packages/AlasCore/Sources/AlasIntegrations/Integrations/GG/GGService.swift"),
            encoding: .utf8
        )
        #expect(serviceSource.contains("set -m;"))
        #expect(serviceSource.contains("child=$!; set +m"))
        #expect(serviceSource.contains(#"IFS= read -r _ <&4 || exit; exec "$@" 4<&-"#))
        #expect(serviceSource.contains("private static let launchPIDTimeoutMilliseconds: Int32 = 1_000"))
        #expect(serviceSource.contains("poll(&descriptor"))
        #expect(!serviceSource.contains("guard now < deadline else { return nil }"))
        #expect(serviceSource.contains("let remaining = now < deadline"))
        let run = try #require(serviceSource.range(of: "try Self.runWithDefaultSignalMask(process)"))
        let closeWriter = try #require(serviceSource.range(
            of: "outPipe.fileHandleForWriting.close()",
            range: run.upperBound ..< serviceSource.endIndex
        ))
        let launchedPID = try #require(serviceSource.range(
            of: "readLaunchPID(from: outPipe.fileHandleForReading)",
            range: closeWriter.upperBound ..< serviceSource.endIndex
        ))
        let identity = try #require(serviceSource.range(
            of: "ACPTerminal.childProcessKey(",
            range: launchedPID.upperBound ..< serviceSource.endIndex
        ))
        let wrapperIdentity = try #require(serviceSource.range(
            of: "ACPTerminal.processKey(of: process.processIdentifier)",
            range: identity.upperBound ..< serviceSource.endIndex
        ))
        let start = try #require(serviceSource.range(
            of: "processTree.start(\n                    rootIdentity: rootIdentity,\n                    wrapperIdentity: wrapperIdentity",
            range: wrapperIdentity.upperBound ..< serviceSource.endIndex
        ))
        let release = try #require(serviceSource.range(of: "launchGate.fileHandleForWriting.write", range: start.upperBound ..< serviceSource.endIndex))
        let cleanup = try #require(serviceSource.range(of: "continuation.onTermination =", range: start.upperBound ..< serviceSource.endIndex))
        #expect(run.lowerBound < identity.lowerBound)
        #expect(closeWriter.lowerBound < launchedPID.lowerBound)
        #expect(launchedPID.lowerBound < identity.lowerBound)
        #expect(identity.lowerBound < start.lowerBound)
        #expect(wrapperIdentity.lowerBound < start.lowerBound)
        #expect(start.lowerBound < release.lowerBound)
        #expect(start.lowerBound < cleanup.lowerBound)
        #expect(cleanup.lowerBound < release.lowerBound)
    }

    @Test func streamingCommandLaunchesAsProcessGroupLeader() async throws {
        let script = #"printf '%s %s\n' "$$" "$(ps -o pgid= -p $$ | tr -d ' ')""#
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            cwd: nil,
            env: nil
        )
        let fields = try #require(try await collectWithTimeout(stream).first?.split(separator: " "))
        #expect(fields.count == 2)
        #expect(fields[0] == fields[1])
    }

    @Test func streamsStdoutLinesInOrderAndFinishesOnCleanExit() async throws {
        let script = "printf 'one\\ntwo\\nthree\\n'"
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            cwd: nil,
            env: nil
        )
        let lines = try await collectWithTimeout(stream)
        #expect(lines == ["one", "two", "three"])
    }

    @Test func preservesUTF8ScalarsSplitAcrossReads() async throws {
        let script = "printf '\\303'; sleep 0.1; printf '\\251\\n'"
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            cwd: nil,
            env: nil
        )
        let lines = try await collectWithTimeout(stream)
        #expect(lines == ["é"])
    }

    @Test func explicitNilTimeoutDoesNotStartWatchdog() async throws {
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", "printf 'ready\\n'"],
            cwd: nil,
            env: nil,
            timeout: nil
        )
        var lines: [String] = []
        for try await line in stream { lines.append(line) }
        #expect(lines == ["ready"])
    }

    @Test func cancellingStreamSendsInterruptBeforeTermination() async throws {
        let interrupted = FileManager.default.temporaryDirectory
            .appendingPathComponent("gg-stream-int-\(UUID().uuidString)")
        let ready = FileManager.default.temporaryDirectory
            .appendingPathComponent("gg-stream-ready-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: interrupted)
            try? FileManager.default.removeItem(at: ready)
        }
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", "trap 'printf interrupted > \"$1\"; exit 130' INT; printf ready > \"$2\"; while :; do sleep 1; done", "alas", interrupted.path, ready.path],
            cwd: nil,
            env: nil,
            timeout: nil
        )
        let task = Task<Void, Error> {
            for try await _ in stream {}
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        _ = await task.result
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: interrupted.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: interrupted.path))
    }

    @Test func cancellingStreamDrainsTerminalStdoutBeforeFinishing() async throws {
        let ready = FileManager.default.temporaryDirectory
            .appendingPathComponent("gg-stream-ready-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ready) }
        let interruption = GGStreamingCancellation()
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", #"trap 'printf "%s\n" terminal; exit 130' INT; printf ready > "$1"; printf '%s\n' ready; while :; do sleep 1; done"#, "alas", ready.path],
            cwd: nil,
            env: nil,
            timeout: nil,
            interruption: interruption
        )
        let lines = StreamLines()
        let consumer = Task {
            for try await line in stream { await lines.append(line) }
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        interruption.cancel()
        _ = try? await consumer.value
        #expect(await lines.contains("terminal"))
    }

    @Test func streamingRunTimesOutHungProcess() async throws {
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", "sleep 2"],
            cwd: nil,
            env: nil,
            timeout: 0.1
        )
        await #expect(throws: ProcessError.self) {
            _ = try await collectWithTimeout(stream)
        }
    }

    @Test func watchdogAllowsGracefulTerminationBeforeKilling() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-term-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        var env = ProcessInfo.processInfo.environment
        env["TERM_MARKER"] = marker.path
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", "trap 'echo term > \"$TERM_MARKER\"; exit 0' TERM; while :; do sleep 0.05; done"],
            cwd: nil,
            env: env,
            timeout: 0.1
        )

        await #expect(throws: ProcessError.self) {
            _ = try await collectWithTimeout(stream)
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func terminationKillsDetachedChildSpawnedByTerminationHandler() async throws {
        let childPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-term-child-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: childPIDFile) }
        var env = ProcessInfo.processInfo.environment
        env["CHILD_PID_FILE"] = childPIDFile.path
        let script = #"""
        import os, signal, time
        def spawn(*_):
            signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
            if os.fork():
                os._exit(0)
            os.setsid()
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            open(os.environ['CHILD_PID_FILE'], 'w').write(str(os.getpid()))
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
            time.sleep(30)
        signal.signal(signal.SIGTERM, spawn)
        open(os.environ['ROOT_READY'], 'w').write('ready')
        time.sleep(30)
        """#
        let childPID = try await terminateReadyProcessTree(
            script: script,
            environment: env,
            childPIDFile: childPIDFile,
            graceNanoseconds: Self.detachedChildTerminationGrace
        )
        defer { kill(childPID, SIGKILL) }
        #expect(kill(childPID, 0) == -1 && errno == ESRCH)
    }

    @Test func terminationGracefullyTerminatesLateDetachedChild() async throws {
        let termMarker = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-late-term-\(UUID().uuidString)")
        let launcherReady = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-late-launcher-\(UUID().uuidString)")
        let childPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-late-term-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: termMarker) }
        defer { try? FileManager.default.removeItem(at: launcherReady) }
        defer { try? FileManager.default.removeItem(at: childPIDFile) }
        var env = ProcessInfo.processInfo.environment
        env["TERM_MARKER"] = termMarker.path
        env["LAUNCHER_READY"] = launcherReady.path
        env["CHILD_PID_FILE"] = childPIDFile.path
        let script = #"""
        import os, signal, time
        def cleanup(*_):
            open(os.environ['TERM_MARKER'], 'w').write('term')
            os._exit(0)
        def spawn_helper(*_):
            signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
            if os.fork():
                signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
                return
            os.setsid()
            if os.fork():
                os._exit(0)
            signal.signal(signal.SIGTERM, cleanup)
            open(os.environ['CHILD_PID_FILE'], 'w').write(str(os.getpid()))
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
            time.sleep(30)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if os.fork() == 0:
            os.setsid()
            if os.fork():
                os._exit(0)
            signal.signal(signal.SIGTERM, spawn_helper)
            open(os.environ['LAUNCHER_READY'], 'w').write('ready')
            time.sleep(30)
        while not os.path.exists(os.environ['LAUNCHER_READY']):
            time.sleep(0.01)
        open(os.environ['ROOT_READY'], 'w').write('ready')
        time.sleep(30)
        """#
        let childPID = try await terminateReadyProcessTree(
            script: script,
            environment: env,
            childPIDFile: childPIDFile,
            // The late child is only found by the 100ms environment scan and
            // must get its SIGTERM *within* the grace for the marker to be
            // written, so give it several scans' worth, not the bare minimum.
            graceNanoseconds: 1_000_000_000
        )
        defer { kill(childPID, SIGKILL) }
        #expect(FileManager.default.fileExists(atPath: termMarker.path))
        #expect(kill(childPID, 0) == -1 && errno == ESRCH)
    }

    @Test func naturalExitKillsLastMinuteDetachedChild() async throws {
        let childPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-exit-child-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: childPIDFile) }
        var env = ProcessInfo.processInfo.environment
        env["CHILD_PID_FILE"] = childPIDFile.path
        let script = #"import os,signal,time; pid=os.fork(); os._exit(0) if pid else None; os.setsid(); signal.signal(signal.SIGTERM, signal.SIG_IGN); open(os.environ['CHILD_PID_FILE'],'w').write(str(os.getpid())); time.sleep(30)"#
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/usr/bin/python3",
            args: ["-c", script],
            cwd: nil,
            env: env,
            terminationGraceNanoseconds: Self.detachedChildTerminationGrace
        )

        _ = try await collectWithTimeout(stream)
        let childPID = try #require(pid_t(try String(contentsOf: childPIDFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(childPID, SIGKILL) }
        #expect(kill(childPID, 0) == -1 && errno == ESRCH)
    }

    @Test func cancelingStreamKillsProcessThatIgnoresTermination() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-stream-\(UUID().uuidString).pid")
        let childPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-gg-stream-child-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        defer { try? FileManager.default.removeItem(at: childPIDFile) }
        var env = ProcessInfo.processInfo.environment
        env["PID_FILE"] = pidFile.path
        env["CHILD_PID_FILE"] = childPIDFile.path
        env["PYTHON_CODE"] = #"import os,signal,time; time.sleep(0.2); pid=os.fork(); time.sleep(0.2) if pid else None; os._exit(0) if pid else None; os.setsid(); signal.signal(signal.SIGTERM, signal.SIG_IGN); f=open(os.environ['CHILD_PID_FILE'],'w'); f.write(str(os.getpid())); f.flush(); time.sleep(30)"#
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", #"/usr/bin/python3 -c "$PYTHON_CODE"; while [ ! -s "$CHILD_PID_FILE" ]; do sleep 0.01; done; echo $$ > "$PID_FILE"; while :; do sleep 1; done"#],
            cwd: nil,
            env: env
        )
        let consumer = Task {
            for try await _ in stream {}
        }
        defer { consumer.cancel() }

        var discoveredProcessID: pid_t?
        for _ in 0 ..< 50 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                discoveredProcessID = pid
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let processID = try #require(discoveredProcessID)
        let childProcessID = try #require(pid_t(try String(contentsOf: childPIDFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(processID, SIGKILL) }
        defer { kill(childProcessID, SIGKILL) }

        consumer.cancel()
        _ = try? await consumer.value
        #expect(kill(processID, 0) == -1)
        #expect(errno == ESRCH)
        for _ in 0 ..< 50 where kill(childProcessID, 0) == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(kill(childProcessID, 0) == -1 && errno == ESRCH)
    }

    @Test func nonZeroExitSurfacesCommandFailedWithAccumulatedStderr() async throws {
        let script = "echo boom 1>&2; exit 3"
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            cwd: nil,
            env: nil
        )
        await #expect(throws: GGServiceError.commandFailed(stderr: "boom")) {
            _ = try await collectWithTimeout(stream)
        }
    }

    @Test func exit127MapsToCLIMissing() async throws {
        let script = "exit 127"
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            cwd: nil,
            env: nil
        )
        await #expect(throws: GGServiceError.cliMissing) {
            _ = try await collectWithTimeout(stream)
        }
    }

    /// A chatty-stderr child (larger than the ~64KB pipe buffer) must not
    /// deadlock the child's own exit. Regresses the "no readability handler
    /// on stderr" finding: without draining stderr incrementally, the
    /// child's `write()` blocks once the pipe fills, it never exits, and
    /// this test times out.
    /// `process.terminationHandler` and the stdout/stderr readability
    /// handlers are two independent async dispatch mechanisms with no
    /// ordering guarantee between them. A trailing unterminated line only
    /// gets flushed from `LineBuffer` on EOF — if the termination handler
    /// finished the continuation before that EOF flush happened, `c` would
    /// be silently dropped (`yield` is a documented no-op after `finish()`).
    /// Writing the last line with no trailing newline immediately before
    /// `exit 0` (no delay) is the most race-prone shape: it maximizes the
    /// chance the child has already exited by the time the readability
    /// handler gets scheduled to drain the final chunk.
    @Test func trailingUnterminatedLineSurvivesTerminationRace() async throws {
        let script = "printf 'a\\nb\\nc'; exit 0"
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            cwd: nil,
            env: nil
        )
        let lines = try await collectWithTimeout(stream)
        #expect(lines == ["a", "b", "c"])
    }

    @Test func largeStderrDoesNotDeadlockChildExit() async throws {
        // ~200KB of stderr output, comfortably over the OS pipe buffer.
        // `head`'s own stdout (not `yes`'s) is redirected to stderr so the
        // pipe still carries `yes`'s output into `head`'s stdin.
        let script = "yes boom | head -c 200000 1>&2; exit 1"
        let stream = ProcessGGCommandRunner.streamProcess(
            executable: "/bin/sh",
            args: ["-c", script],
            cwd: nil,
            env: nil
        )
        await #expect(throws: GGServiceError.self) {
            _ = try await collectWithTimeout(stream)
        }
    }
}
