import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform

/// Injectable gg process runner, mirroring `CodeHostCommandRunning` so
/// tests can fake CLI output. Local-only in phase 1 (no SSH rewrite).
public protocol GGCommandRunning: Sendable {
    func run(args: [String], cwd: URL?) async throws -> ProcessResult
    /// Streams stdout lines as they arrive (for `gg sync --jsonl`). Finishes
    /// with `.commandFailed`/`.cliMissing` on a non-zero exit.
    func runStreaming(args: [String], cwd: URL?) -> AsyncThrowingStream<String, Error>
    func runStreaming(
        args: [String],
        cwd: URL?,
        timeout: TimeInterval?
    ) -> AsyncThrowingStream<String, Error>
    func runStreaming(
        args: [String],
        cwd: URL?,
        timeout: TimeInterval?,
        interruption: GGStreamingCancellation?
    ) -> AsyncThrowingStream<String, Error>
}

extension GGCommandRunning {
    public func runStreaming(
        args: [String],
        cwd: URL?,
        timeout: TimeInterval?,
        interruption: GGStreamingCancellation?
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let consumer = Task {
                do {
                    for try await line in runStreaming(args: args, cwd: cwd, timeout: timeout) {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            interruption?.install { consumer.cancel() }
            continuation.onTermination = { _ in consumer.cancel() }
        }
    }

    public func runStreaming(
        args: [String],
        cwd: URL?,
        timeout: TimeInterval?
    ) -> AsyncThrowingStream<String, Error> {
        runStreaming(args: args, cwd: cwd)
    }

    /// Default: buffer the whole command then split into lines. Good enough
    /// for tests and any non-streaming conformer; `ProcessGGCommandRunner`
    /// overrides this with a truly incremental implementation.
    public func runStreaming(args: [String], cwd: URL?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    let result = try await run(args: args, cwd: cwd)
                    for line in result.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
                        continuation.yield(String(line))
                    }
                    if result.exitCode == 0 {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: GGServiceError.map(exitCode: result.exitCode, stderr: result.stderr))
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

public struct ProcessGGCommandRunner: GGCommandRunning, Sendable {
    public typealias ProcessLaunch = @Sendable (
        _ executable: String,
        _ args: [String],
        _ cwd: URL?,
        _ env: [String: String]?,
        _ timeout: TimeInterval
    ) async throws -> ProcessResult

    private static let commandTimeout: TimeInterval = 600
    private static let launchPIDTimeoutMilliseconds: Int32 = 1_000
    private let processLaunch: ProcessLaunch

    public init(
        processLaunch: @escaping ProcessLaunch = { executable, args, cwd, env, timeout in
            try await Process.run(
                executable,
                args: args,
                cwd: cwd,
                env: env,
                timeout: timeout
            )
        }
    ) {
        self.processLaunch = processLaunch
    }

    public func run(args: [String], cwd: URL?) async throws -> ProcessResult {
        return try await processLaunch(
            "/usr/bin/env",
            ["gg"] + args,
            cwd,
            Process.gitEnv(),
            Self.commandTimeout
        )
    }

    public func runStreaming(args: [String], cwd: URL?) -> AsyncThrowingStream<String, Error> {
        runStreaming(args: args, cwd: cwd, timeout: Self.commandTimeout)
    }

    public func runStreaming(
        args: [String],
        cwd: URL?,
        timeout: TimeInterval?
    ) -> AsyncThrowingStream<String, Error> {
        Self.streamProcess(executable: "/usr/bin/env", args: ["gg"] + args, cwd: cwd, env: Process.gitEnv(), timeout: timeout)
    }

    public func runStreaming(
        args: [String],
        cwd: URL?,
        timeout: TimeInterval?,
        interruption: GGStreamingCancellation?
    ) -> AsyncThrowingStream<String, Error> {
        Self.streamProcess(
            executable: "/usr/bin/env",
            args: ["gg"] + args,
            cwd: cwd,
            env: Process.gitEnv(),
            timeout: timeout,
            interruption: interruption
        )
    }

    /// Pipe-lifecycle core of `runStreaming`, parameterized on the
    /// executable/args so tests can exercise the readability-handler /
    /// write-end-close pattern against a trivial subprocess (e.g.
    /// `/bin/sh -c ...`) without depending on the `gg` binary being
    /// installed. `terminationGraceNanoseconds` is how long the process tree
    /// gets to exit after SIGTERM/SIGINT before it is SIGKILLed; tests shorten
    /// it so they don't sit through the production grace period.
    public static func streamProcess(
        executable: String,
        args: [String],
        cwd: URL?,
        env: [String: String]?,
        timeout: TimeInterval? = Process.defaultTimeout,
        interruption: GGStreamingCancellation? = nil,
        terminationGraceNanoseconds: UInt64 = 2_000_000_000
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let processTreeID = UUID().uuidString
            let launchGate = Pipe.closingOnExec()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            // Job control assigns the gated child its own process group before
            // exec; the outer shell only reports its PID and waits for it.
            // Keep the child's stderr, but suppress the outer shell's harmless
            // setpgid race warning so it cannot become part of a command error.
            // The gate is read from fd 4: where `set -m` can't enable job control
            // (dash without a terminal, as on a Linux host), a background job's
            // stdin is /dev/null, and the gate would read EOF and never open.
            process.arguments = [
                "-c",
                #"exec 3>&2 2>/dev/null 4<&0; set -m; /bin/sh -c 'IFS= read -r _ <&4 || exit; exec "$@" 4<&-' alas-launch-gate "$@" 2>&3 3>&- & child=$!; set +m; exec 3>&- 4<&-; printf '%s\n' "$child"; wait "$child"; exit $?"#,
                "alas-launch-wrapper-\(processTreeID)",
                executable,
            ] + args
            process.standardInput = launchGate
            if let cwd { process.currentDirectoryURL = cwd }
            var processEnvironment = env ?? ProcessInfo.processInfo.environment
            processEnvironment["ALAS_GG_PROCESS_TREE_ID"] = processTreeID
            process.environment = processEnvironment
            let outPipe = Pipe.closingOnExec()
            let errPipe = Pipe.closingOnExec()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let buffer = LineBuffer()
            let stderrAccum = StderrAccumulator()
            let timeoutState = GGStreamingTimeoutState()
            let processTree = GGStreamingProcessTree(
                process: process,
                environmentMarker: "ALAS_GG_PROCESS_TREE_ID=\(processTreeID)"
            )
            // `terminationHandler` and these readability handlers are two
            // independent dispatch mechanisms with no ordering guarantee
            // between them: the child exiting does not imply the kernel has
            // already delivered the final EOF read to our handlers. Without
            // an explicit latch, `terminationHandler` can call
            // `continuation.finish()` before the stdout handler has flushed
            // `LineBuffer`'s trailing partial line (or before stderr has
            // appended its last chunk) — `finish()` makes any later `yield`
            // a silent no-op, so that last line is dropped, not delayed.
            // Mirrors `Process+Git.swift`'s `ByteAccumulator` EOF latch.
            let stdoutEOF = EOFLatch()
            let installStdoutHandler = {
                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                        if let tail = buffer.flush() { continuation.yield(tail) }
                        stdoutEOF.markClosed()
                    } else {
                        for line in buffer.feed(data) { continuation.yield(line) }
                    }
                }
            }
            // Drain stderr incrementally as it arrives rather than blocking
            // on it in the termination handler — see `Process+Git.swift`'s
            // `run(_:args:...)` for the same pattern and why it matters: a
            // chatty child can fill the ~64KB pipe buffer and block its own
            // `write()` (and therefore its own exit) if nobody is reading.
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    stderrAccum.markClosed()
                } else {
                    stderrAccum.append(data)
                }
            }
            process.terminationHandler = { [weak processTree] proc in
                guard let processTree else { return }
                processTree.rootDidExit()
                let status = proc.terminationStatus
                Task {
                    await BlockingWork.run { processTree.terminateAndWait(graceNanoseconds: terminationGraceNanoseconds) }
                    // Bound the wait the same way `Process+Git.swift` does:
                    // a stuck handler (e.g. a wedged dispatch queue) must
                    // not hang the stream forever.
                    async let outClosed = stdoutEOF.waitForClose(timeoutNanoseconds: 2_000_000_000)
                    async let errClosed = stderrAccum.waitForClose(timeoutNanoseconds: 2_000_000_000)
                    _ = await (outClosed, errClosed)
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    if timeoutState.didTimeOut, let timeout {
                        continuation.finish(throwing: ProcessError.timedOut(executable: executable, args: args, seconds: timeout))
                    } else if status == 0 {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: GGServiceError.map(exitCode: status, stderr: stderrAccum.text()))
                    }
                }
            }
            do {
                try Self.runWithDefaultSignalMask(process)
                // An early wrapper exit must make the synchronous PID read see EOF.
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                try? launchGate.fileHandleForReading.close()
                guard let launchedPID = Self.readLaunchPID(from: outPipe.fileHandleForReading),
                      let rootIdentity = ACPTerminal.childProcessKey(
                          of: launchedPID,
                          parentPID: process.processIdentifier
                      ),
                      let wrapperIdentity = ACPTerminal.processKey(of: process.processIdentifier)
                else {
                    try? launchGate.fileHandleForWriting.close()
                    process.terminate()
                    continuation.finish(throwing: GGServiceError.commandFailed(stderr: "Failed to capture launched process identity"))
                    return
                }
                processTree.start(
                    rootIdentity: rootIdentity,
                    wrapperIdentity: wrapperIdentity
                )
                interruption?.install {
                    BlockingWork.detach { processTree.interruptAndWait(graceNanoseconds: terminationGraceNanoseconds) }
                }
                let watchdog = timeout.map { timeout in
                    Task {
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        if Task.isCancelled { return }
                        if process.isRunning {
                            timeoutState.markTimedOut()
                            writeStandardError(
                                "[Process watchdog] \(timeout)s timeout — terminating: \(executable) \(args.joined(separator: " "))\n"
                            )
                            await BlockingWork.run { processTree.terminateAndWait(graceNanoseconds: terminationGraceNanoseconds) }
                        }
                    }
                }
                continuation.onTermination = { termination in
                    watchdog?.cancel()
                    interruption?.cancel()
                    switch termination {
                    case .cancelled:
                        processTree.interruptAndWait(graceNanoseconds: terminationGraceNanoseconds)
                    case .finished:
                        processTree.terminateAndWait(graceNanoseconds: terminationGraceNanoseconds)
                    @unknown default:
                        processTree.terminateAndWait(graceNanoseconds: terminationGraceNanoseconds)
                    }
                }
                installStdoutHandler()
                try? launchGate.fileHandleForWriting.write(contentsOf: Data([0x0A]))
                try? launchGate.fileHandleForWriting.close()
            } catch {
                try? launchGate.fileHandleForReading.close()
                try? launchGate.fileHandleForWriting.close()
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                continuation.finish(throwing: GGServiceError.commandFailed(stderr: error.localizedDescription))
                return
            }
        }
    }

    /// On Linux, Foundation starts a process with the calling thread's signal mask, and Swift concurrency's
    /// threads block nearly every signal: the wrapper shell would never see SIGCHLD, so its `wait` never
    /// returns, nor SIGTERM, so it can't be stopped. Start it with nothing blocked, as macOS does.
    static func runWithDefaultSignalMask(_ process: Process) throws {
        #if os(Linux)
        var none = sigset_t(), saved = sigset_t()
        sigemptyset(&none)
        pthread_sigmask(SIG_SETMASK, &none, &saved)
        defer { pthread_sigmask(SIG_SETMASK, &saved, nil) }
        #endif
        try process.run()
    }

    private static func readLaunchPID(from handle: FileHandle) -> pid_t? {
        var data = Data()
        let deadline = DispatchTime.now().uptimeNanoseconds
            + UInt64(launchPIDTimeoutMilliseconds) * 1_000_000
        while data.count < 20 {
            let now = DispatchTime.now().uptimeNanoseconds
            var descriptor = pollfd(
                fd: handle.fileDescriptor,
                events: Int16(POLLIN | POLLHUP),
                revents: 0
            )
            let remaining = now < deadline
                ? Int32(max(1, (deadline - now) / 1_000_000))
                : 0
            var result: Int32
            repeat {
                result = poll(&descriptor, 1, remaining)
            } while result < 0 && errno == EINTR
            guard result > 0 else { return nil }
            guard let byte = try? handle.read(upToCount: 1), !byte.isEmpty else { return nil }
            if byte[0] == 0x0A { break }
            data.append(byte)
        }
        guard let text = String(data: data, encoding: .utf8), let pid = pid_t(text), pid > 0 else { return nil }
        return pid
    }
}

private final class GGStreamingTimeoutState: @unchecked Sendable {
    private let lock = NSLock()
    private var timedOut = false

    func markTimedOut() {
        lock.lock()
        timedOut = true
        lock.unlock()
    }

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    public init() {}
}

public final class GGStreamingCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var interrupt: (() -> Void)?
    private var requested = false

    public func install(_ interrupt: @escaping () -> Void) {
        lock.lock()
        self.interrupt = interrupt
        let requested = requested
        lock.unlock()
        if requested { interrupt() }
    }

    public func cancel() {
        lock.lock()
        requested = true
        let interrupt = interrupt
        lock.unlock()
        interrupt?()
    }

    public init() {}
}

/// EOF latch for a `FileHandle.readabilityHandler`: `markClosed()` from the
/// handler's EOF branch (empty `availableData`), `waitForClose(timeoutNanoseconds:)`
/// from an awaiter that must not proceed until EOF has actually been
/// observed. Latches `closed` so a waiter arriving after EOF (handler raced
/// ahead) returns immediately, and bounds the wait with a timeout so a
/// stuck handler can't hang the caller forever. Mirrors `Process+Git.swift`'s
/// `ByteAccumulator` (kept separate here since that type is file-private).
private final class EOFLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func markClosed() {
        lock.lock()
        let conts = Array(waiters.values)
        waiters = [:]
        closed = true
        lock.unlock()
        for c in conts { c.resume(returning: true) }
    }

    func waitForClose(timeoutNanoseconds: UInt64) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if closed {
                lock.unlock()
                cont.resume(returning: true)
                return
            }
            let id = UUID()
            waiters[id] = cont
            lock.unlock()
            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                self.resumeTimedOutWaiter(id: id)
            }
        }
    }

    private func resumeTimedOutWaiter(id: UUID) {
        lock.lock()
        guard let cont = waiters.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        lock.unlock()
        cont.resume(returning: false)
    }

    public init() {}
}

/// Thread-safe accumulator for stderr bytes read incrementally off a
/// readability handler, composed with an `EOFLatch` so callers can wait
/// until the handler has actually observed EOF before reading `text()`.
private final class StderrAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let eof = EOFLatch()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func markClosed() { eof.markClosed() }

    func waitForClose(timeoutNanoseconds: UInt64) async -> Bool {
        await eof.waitForClose(timeoutNanoseconds: timeoutNanoseconds)
    }

    func text() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }

    public init() {}
}

/// Stateless read-only facade over the gg CLI (peer to `GitService`).
public struct GGService: Sendable {
    public var runner: GGCommandRunning = ProcessGGCommandRunner()
    /// How long `sync --jsonl` waits for gg to exit after its terminal
    /// summary. Covers the streaming runner's cleanup (2 s SIGTERM grace plus
    /// 1 s SIGKILL sweep) and its 2 s pipe drain, with headroom.
    public var syncPostSummaryDeadlineNanoseconds: UInt64 = 6_000_000_000

    private static let supportedSchemaVersion = 1

    /// Returns the gg version string ("0.9.8") or nil when gg is not
    /// installed / not on the login-shell PATH.
    public func probeVersion() async -> String? {
        guard let result = try? await runner.run(args: ["--version"], cwd: nil),
              result.exitCode == 0
        else { return nil }
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        // "gg 0.9.8" → "0.9.8"
        return output.split(separator: " ").last.map(String.init)
    }

    public func probeCapabilities() async -> GGCapabilities {
        let root = try? await runner.run(args: ["--help"], cwd: nil)
        let split = try? await runner.run(args: ["split", "--help"], cwd: nil)
        let unstack = try? await runner.run(args: ["unstack", "--help"], cwd: nil)
        let sc = try? await runner.run(args: ["sc", "--help"], cwd: nil)
        let sync = try? await runner.run(args: ["sync", "--help"], cwd: nil)
        let land = try? await runner.run(args: ["land", "--help"], cwd: nil)
        let ls = try? await runner.run(args: ["ls", "--help"], cwd: nil)
        return GGCapabilities(
            structuredSplit: split?.exitCode == 0
                && split?.stdout.contains("--describe") == true
                && split?.stdout.contains("--plan-json") == true,
            keepCurrentUnstack: unstack?.exitCode == 0
                && unstack?.stdout.contains("--keep-current") == true,
            clientOperationID: root?.exitCode == 0
                && root?.stdout.contains("--client-operation-id") == true,
            stagedOnlyAmend: sc?.exitCode == 0
                && sc?.stdout.contains("--staged-only") == true,
            syncJSONL: sync?.exitCode == 0 && sync?.stdout.contains("--jsonl") == true,
            syncUntilDraft: sync?.exitCode == 0
                && sync?.stdout.contains("--until") == true
                && sync?.stdout.contains("--draft") == true,
            syncRebaseIfNeeded: sync?.exitCode == 0 && sync?.stdout.contains("--rebase-if-needed") == true,
            landJSONL: land?.exitCode == 0 && land?.stdout.contains("--jsonl") == true,
            landAutoMerge: land?.exitCode == 0 && land?.stdout.contains("--auto-merge") == true,
            landRebaseIfNeeded: land?.exitCode == 0 && land?.stdout.contains("--rebase-if-needed") == true,
            localStackSnapshot: ls?.exitCode == 0
                && ls?.stdout.contains("--no-refresh") == true
        )
    }

    /// Loads the current branch's stack via `gg ls --json`. Returns nil
    /// when the branch is not a gg stack (gg emits the all-stacks shape).
    public func currentStack(worktreePath: String, refreshRemote: Bool = true) async throws -> GGStack? {
        try await currentStackSnapshot(
            worktreePath: worktreePath,
            refreshRemote: refreshRemote
        ).stack
    }

    public func currentStackSnapshot(
        worktreePath: String,
        refreshRemote: Bool = true,
        requireRemoteRefresh: Bool = false
    ) async throws -> GGStackSnapshot {
        let result: ProcessResult
        do {
            result = try await runner.run(
                args: requireRemoteRefresh ? ["ls", "--json", "--refresh"] : refreshRemote
                    ? ["ls", "--json"]
                    : ["ls", "--json", "--no-refresh"],
                cwd: URL(fileURLWithPath: worktreePath)
            )
        } catch let error as GGServiceError {
            throw error
        } catch {
            throw GGServiceError.commandFailed(stderr: String(describing: error))
        }
        guard result.exitCode == 0 else {
            if result.exitCode == 127 { throw GGServiceError.map(exitCode: result.exitCode, stderr: result.stderr) }
            if let message = GGActionErrorMessage.parse(fromJSON: Data(result.stdout.utf8)) {
                throw GGServiceError.commandFailed(stderr: message)
            }
            throw GGServiceError.map(exitCode: result.exitCode, stderr: result.stderr)
        }
        return try GGStackSnapshot.decode(fromJSON: Data(result.stdout.utf8))
    }

    public func stackDirectory(repoPath: String) async throws -> GGStackDirectorySnapshot {
        let result = try await runChecked(args: ["ls", "--all", "--json", "--no-refresh"], worktreePath: repoPath)
        return try GGStackDirectorySnapshot.decode(fromJSON: Data(result.stdout.utf8))
    }

    public func remoteStackDirectory(repoPath: String) async throws -> GGRemoteStackDirectorySnapshot {
        let result = try await runChecked(args: ["ls", "--remote", "--json"], worktreePath: repoPath)
        return try GGRemoteStackDirectorySnapshot.decode(fromJSON: Data(result.stdout.utf8))
    }

    /// Caller validates existence and frozen scope, then acquires the project gate.
    /// This is only invoked after a native user confirmation, never by a plugin handler.
    public func followExistingStack(repoPath: String, name: String, clientOperationID: String) async throws {
        guard Self.canFollowExistingStackName(name) else {
            throw GGServiceError.commandFailed(stderr: "This stack name cannot be followed safely.")
        }
        _ = try await runChecked(args: ["co", name, "--worktree", "--client-operation-id", clientOperationID], worktreePath: repoPath)
    }

    /// Match gg's canonical stack-name rules without applying its space-to-hyphen conversion.
    public static func canFollowExistingStackName(_ name: String) -> Bool {
        (1...1024).contains(name.utf8.count) && !name.hasPrefix("-") && !name.hasPrefix(".")
            && !name.hasSuffix(".") && !name.hasSuffix(".lock") && !name.contains("..") && !name.contains("--")
            && !name.contains(where: { " /~^:?*[\\@".contains($0) })
            && !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    /// Streams cross-stack triage events from `gg inbox --jsonl`. Runs at the
    /// project root, sharing bounded per-PR forge requests across worktrees.
    /// Per-stack failures arrive in-band as `stackErrors`, not as thrown errors.
    public func inboxStream(repoPath: String) -> AsyncThrowingStream<GGInboxEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var sawStart = false
                var sawSummary = false
                var fatalMessage: String?
                var totalCandidates: Int?
                var lastCompleted = 0

                do {
                    do {
                        for try await line in runner.runStreaming(
                            args: ["inbox", "--jsonl"],
                            cwd: URL(fileURLWithPath: repoPath)
                        ) {
                            guard !sawSummary else {
                                throw GGServiceError.malformedOutput("gg inbox emitted data after a terminal event.")
                            }
                            guard fatalMessage == nil else {
                                fatalMessage = nil
                                throw GGServiceError.malformedOutput("gg inbox emitted data after a terminal event.")
                            }
                            let event = try GGInboxEvent.decode(line: line)
                            switch event {
                            case .error(let message):
                                fatalMessage = message
                            case .start(let count, _):
                                guard !sawStart else {
                                    throw GGServiceError.malformedOutput("gg inbox emitted duplicate start events.")
                                }
                                sawStart = true
                                totalCandidates = count
                                continuation.yield(event)
                            case .entry(let payload):
                                try Self.validateInboxProgress(
                                    started: sawStart,
                                    expectedTotal: totalCandidates,
                                    completed: payload.completed,
                                    eventTotal: payload.totalCandidates,
                                    lastCompleted: &lastCompleted
                                )
                                continuation.yield(event)
                            case .entryError(let payload):
                                try Self.validateInboxProgress(
                                    started: sawStart,
                                    expectedTotal: totalCandidates,
                                    completed: payload.completed,
                                    eventTotal: payload.totalCandidates,
                                    lastCompleted: &lastCompleted
                                )
                                continuation.yield(event)
                            case .stackError:
                                guard sawStart else {
                                    throw GGServiceError.malformedOutput("gg inbox emitted stack_error before start.")
                                }
                                continuation.yield(event)
                            case .summary:
                                guard sawStart else {
                                    throw GGServiceError.malformedOutput("gg inbox emitted summary before start.")
                                }
                                sawSummary = true
                                continuation.yield(event)
                            }
                        }
                    } catch {
                        if let fatalMessage {
                            throw GGServiceError.commandFailed(stderr: fatalMessage)
                        }
                        throw error
                    }

                    if let fatalMessage {
                        throw GGServiceError.commandFailed(stderr: fatalMessage)
                    }
                    guard sawStart, sawSummary else {
                        throw GGServiceError.malformedOutput("gg inbox ended without a summary event.")
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Streams sync events when the cached `--jsonl` capability is supported;
    /// older gg builds fall back to `--json` and yield a summary event on success.
    /// `until` syncs only up to that entry (position, GG-ID or SHA); `draft`
    /// opens the requests this sync creates as drafts.
    public func sync(
        worktreePath: String,
        supportsJSONL: Bool,
        until: String? = nil,
        draft: Bool = false,
        rebaseIfNeeded: Bool = false
    ) -> AsyncThrowingStream<GGSyncEvent, Error> {
        var scope = until.map { ["--until", $0] } ?? []
        if draft { scope.append("--draft") }
        if rebaseIfNeeded { scope.append("--rebase-if-needed") }
        return AsyncThrowingStream { [scope] continuation in
            Task {
                do {
                    if supportsJSONL {
                        let lines = runner.runStreaming(
                            args: ["sync", "--jsonl"] + scope,
                            cwd: URL(fileURLWithPath: worktreePath)
                        )
                        var sawSummary = false
                        var reportedError: String?
                        do {
                            for try await line in lines {
                                let events = GGSyncEvent.parseEvents(line: line)
                                for event in events {
                                    if reportedError == nil, case .error(let position, _, let message) = event {
                                        reportedError = position.map { "[\($0)] \(message)" } ?? message
                                    }
                                    continuation.yield(event)
                                }
                                if events.contains(.summary) {
                                    sawSummary = true
                                    break
                                }
                            }
                        } catch {
                            throw Self.syncFailure(error, reportedError: reportedError)
                        }
                        guard sawSummary else {
                            throw GGServiceError.malformedOutput(
                                "gg sync ended without a summary event."
                            )
                        }
                        let postSummaryDeadline = syncPostSummaryDeadlineNanoseconds
                        try await withThrowingTaskGroup(of: Void.self) { [reportedError] group in
                            group.addTask {
                                do {
                                    for try await _ in lines {}
                                } catch {
                                    throw Self.syncFailure(error, reportedError: reportedError)
                                }
                            }
                            group.addTask {
                                // Cleanup may take three seconds, followed by up to two seconds draining pipes.
                                try await Task.sleep(nanoseconds: postSummaryDeadline)
                                throw GGServiceError.commandFailed(
                                    stderr: "gg sync did not exit after summary."
                                )
                            }
                            defer { group.cancelAll() }
                            _ = try await group.next()
                        }
                    } else {
                        let result = try await runChecked(
                            args: ["sync", "--json"] + scope,
                            worktreePath: worktreePath
                        )
                        let events = GGSyncEvent.parseEvents(line: result.stdout)
                        if events.isEmpty {
                            continuation.yield(.summary)
                        } else {
                            for event in events { continuation.yield(event) }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// gg reports what failed a sync (a failing lint hook, a rejected push)
    /// as an error event on stdout, then exits non-zero, often with nothing
    /// on stderr. That event, not stderr, explains the exit.
    private static func syncFailure(_ error: Error, reportedError: String?) -> Error {
        guard let reportedError, case GGServiceError.commandFailed = error else { return error }
        return GGServiceError.commandFailed(stderr: reportedError)
    }

    /// Lands ready entries (bottom-up). `until` lands up to a target
    /// (position/GG-ID/SHA); nil lands all currently-approved entries.
    public func land(worktreePath: String, until: String?, strategy: GGLandMergeStrategy = .squashAndRebase, autoMerge: Bool = false) async throws -> GGLandResult {
        let scope = until.map { ["--until", $0] } ?? ["--all"]
        var args = ["land"] + scope + ["--json", "--no-clean"] + strategy.landArguments
        if autoMerge { args.append("--auto-merge") }
        let result = try await runChecked(args: args, worktreePath: worktreePath)
        do {
            return try GGLandResult.decode(fromJSON: Data(result.stdout.utf8))
        } catch GGServiceError.malformedOutput {
            // Exit 0 means the land completed; JSON-shape drift must not
            // surface as a failure after the PRs were already merged.
            return GGLandResult(landed: [])
        }
        // A real in-band error (GGServiceError.commandFailed thrown by
        // decode) and anything else still propagate.
    }

    public func landStream(worktreePath: String, until: String, strategy: GGLandMergeStrategy = .squashAndRebase, autoMerge: Bool = false) -> GGLandStream {
        let interruption = GGStreamingCancellation()
        let events = AsyncThrowingStream { continuation in
            let producer = Task {
                var validator = GGLandStreamValidator()
                do {
                    for try await line in runner.runStreaming(
                        args: ["land", "--until", until, "--wait", "--jsonl", "--no-clean"] + strategy.landArguments + (autoMerge ? ["--auto-merge"] : []),
                        cwd: URL(fileURLWithPath: worktreePath),
                        timeout: nil,
                        interruption: interruption
                    ) {
                        let event = try GGLandEvent.decode(line: line)
                        try validator.accept(event)
                        continuation.yield(event)
                        if case .error(let message) = event {
                            throw GGServiceError.commandFailed(stderr: message)
                        }
                    }
                    try validator.finish()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                interruption.cancel()
                producer.cancel()
            }
        }
        return GGLandStream(events: events, cancel: { interruption.cancel() })
    }

    public func clean(worktreePath: String) async throws {
        let result = try await runAction(
            ["clean", "--all", "--json"],
            cwd: URL(fileURLWithPath: worktreePath)
        )
        do {
            _ = try decodeVersioned(GGCleanResponse.self, from: result)
        } catch GGServiceError.malformedOutput {
            // Exit 0 means clean completed. Older GG builds may not emit JSON.
        }
    }

    public func amendCurrent(worktreePath: String) async throws {
        _ = try await runAction(
            ["sc", "--staged-only"],
            cwd: URL(fileURLWithPath: worktreePath)
        )
    }

    public func absorbStaged(worktreePath: String) async throws {
        _ = try await runAction(["absorb", "-s"], cwd: URL(fileURLWithPath: worktreePath))
    }

    public func drop(worktreePath: String, target: String) async throws -> GGDropResult {
        let result = try await runAction(
            ["drop", target, "--yes", "--json"],
            cwd: URL(fileURLWithPath: worktreePath)
        )
        return try decodeVersioned(GGDropResponse.self, from: result).drop
    }

    public func unstack(
        worktreePath: String,
        target: String,
        name: String,
        createWorktree: Bool
    ) async throws -> GGUnstackResult {
        var args = [
            "unstack", "--target", target, "--name", name, "--no-tui", "--json",
        ]
        args.append(createWorktree ? "--worktree" : "--keep-current")
        let result = try await runAction(args, cwd: URL(fileURLWithPath: worktreePath))
        let wire = try decodeVersioned(GGUnstackResponse.self, from: result).unstack

        let currentStack: String
        if createWorktree {
            currentStack = wire.currentStack ?? wire.originalStack
        } else {
            guard let reportedCurrent = wire.currentStack else {
                throw GGServiceError.malformedOutput(
                    "gg unstack --keep-current did not report current_stack. Update gg and try again."
                )
            }
            guard reportedCurrent == wire.originalStack else {
                throw GGServiceError.malformedOutput(
                    "gg unstack --keep-current changed the current stack unexpectedly."
                )
            }
            currentStack = reportedCurrent
        }

        return GGUnstackResult(
            originalStack: wire.originalStack,
            newStack: wire.newStack,
            movedCommits: wire.movedEntries,
            worktreePath: wire.worktreePath,
            currentStack: currentStack
        )
    }

    public func reorder(worktreePath: String, order: [String]) async throws {
        _ = try await runAction(
            ["reorder", "--order", order.joined(separator: ",")],
            cwd: URL(fileURLWithPath: worktreePath)
        )
    }

    public func restack(worktreePath: String, dryRun: Bool) async throws -> GGRestackResult {
        var args = ["restack", "--json"]
        if dryRun { args.append("--dry-run") }
        let result = try await runAction(args, cwd: URL(fileURLWithPath: worktreePath))
        return try decodeVersioned(GGRestackResponse.self, from: result).restack
    }

    public func rebase(worktreePath: String, target: String?) async throws {
        let args = ["rebase"] + (target.map { [$0] } ?? [])
        _ = try await runAction(args, cwd: URL(fileURLWithPath: worktreePath))
    }

    public func listUndoOperations(worktreePath: String, limit: Int) async throws -> [GGOperationSummary] {
        let result = try await runAction(
            ["undo", "--list", "--json", "--limit", String(limit)],
            cwd: URL(fileURLWithPath: worktreePath)
        )
        return try decodeVersioned(GGUndoListResponse.self, from: result).operations
    }

    public func undo(worktreePath: String, operationID: String) async throws -> GGUndoResult {
        let args = ["undo", operationID, "--json"]
        let cwd = URL(fileURLWithPath: worktreePath)
        let result = try await invoke(args, cwd: cwd)
        if result.exitCode == 127 {
            throw GGServiceError.cliMissing
        }
        if result.exitCode != 0,
           let refusal = try decodeUndoRefusal(from: result)
        {
            throw GGServiceError.undoRefused(
                message: refusal.message,
                hint: refusal.hints.isEmpty ? nil : refusal.hints.joined(separator: "\n")
            )
        }
        guard result.exitCode == 0 else { throw actionError(from: result) }

        let response = try decodeVersioned(GGUndoResponse.self, from: result)
        if let refusal = response.refusal {
            throw GGServiceError.undoRefused(
                message: refusal.message,
                hint: refusal.hints.isEmpty ? nil : refusal.hints.joined(separator: "\n")
            )
        }
        guard response.status == "succeeded", let undone = response.undone else {
            throw GGServiceError.malformedOutput("gg undo did not return the required undone operation.")
        }
        return GGUndoResult(undone: undone)
    }

    public func describeSplit(worktreePath: String, target: String) async throws -> GGSplitDescription {
        let result = try await runAction(
            ["split", "--describe", "--commit", target, "--json"],
            cwd: URL(fileURLWithPath: worktreePath)
        )
        return try decodeVersioned(GGSplitDescription.self, from: result)
    }

    public func applySplit(worktreePath: String, planURL: URL) async throws -> GGSplitApplyResult {
        let result = try await runAction(
            ["split", "--plan-json", planURL.path, "--json"],
            cwd: URL(fileURLWithPath: worktreePath)
        )
        return try decodeVersioned(GGSplitApplyResult.self, from: result)
    }

    public func continueOp(worktreePath: String) async throws {
        _ = try await runChecked(args: ["continue"], worktreePath: worktreePath)
    }

    public func abortOp(worktreePath: String) async throws {
        _ = try await runChecked(args: ["abort"], worktreePath: worktreePath)
    }

    public func checkout(worktreePath: String, target: String) async throws {
        _ = try await runChecked(args: ["mv", target], worktreePath: worktreePath)
    }

    private static func validateInboxProgress(
        started: Bool,
        expectedTotal: Int?,
        completed: Int,
        eventTotal: Int,
        lastCompleted: inout Int
    ) throws {
        guard started, let expectedTotal else {
            throw GGServiceError.malformedOutput("gg inbox emitted an entry before start.")
        }
        guard eventTotal == expectedTotal else {
            throw GGServiceError.malformedOutput("gg inbox entry total did not match start total.")
        }
        guard lastCompleted < completed, completed <= eventTotal else {
            throw GGServiceError.malformedOutput("gg inbox emitted invalid entry progress.")
        }
        lastCompleted = completed
    }

    /// Runs a gg command and maps a non-zero exit to `GGServiceError`, the
    /// same way `currentStack` does.
    private func runChecked(args: [String], worktreePath: String) async throws -> ProcessResult {
        try await runAction(args, cwd: URL(fileURLWithPath: worktreePath))
    }

    private func invoke(_ args: [String], cwd: URL) async throws -> ProcessResult {
        let result: ProcessResult
        do {
            result = try await runner.run(args: args, cwd: cwd)
        } catch let error as GGServiceError {
            throw error
        } catch {
            throw GGServiceError.commandFailed(stderr: String(describing: error))
        }
        return result
    }

    private func runAction(_ args: [String], cwd: URL) async throws -> ProcessResult {
        let result = try await invoke(args, cwd: cwd)
        guard result.exitCode == 0 else { throw actionError(from: result) }
        return result
    }

    private func actionError(from result: ProcessResult) -> GGServiceError {
        if result.exitCode == 127 { return .cliMissing }
        let parsed = GGActionErrorMessage.parse(fromJSON: Data(result.stdout.utf8))
        let message = parsed
            ?? result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = message.lowercased()

        if normalized.contains("immutable commit") || normalized.contains("immutable target") {
            return .immutableTargets(message: message)
        }
        if normalized.contains("dirty working") || normalized.contains("working tree is dirty") {
            return .dirtyWorkingTree(message: message)
        }
        if normalized.contains("stale split plan") {
            return .staleSplitPlan(message: message)
        }
        if normalized.contains("stale target") {
            return .staleTarget(message: message)
        }
        if normalized.contains("conflict")
            && (normalized.contains("continue") || normalized.contains("abort") || normalized.contains("paused"))
        {
            return .pausedConflict(message: message)
        }
        if normalized.contains("partial mutation") || normalized.contains("partially mutated") {
            return .partialMutation(message: message)
        }
        return .commandFailed(stderr: message)
    }

    private func decodeVersioned<T: Decodable>(_ type: T.Type, from result: ProcessResult) throws -> T {
        let data = Data(result.stdout.utf8)
        let version: Int
        do {
            version = try JSONDecoder().decode(GGSchemaVersion.self, from: data).version
        } catch {
            throw GGServiceError.malformedOutput(String(describing: error))
        }
        guard version == Self.supportedSchemaVersion else {
            throw GGServiceError.unsupportedSchema(version)
        }
        if let message = GGActionErrorMessage.parse(fromJSON: data) {
            throw actionError(from: ProcessResult(exitCode: 1, stdout: result.stdout, stderr: message))
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(type, from: data)
        } catch let error as GGServiceError {
            throw error
        } catch {
            throw GGServiceError.malformedOutput(String(describing: error))
        }
    }

    private func decodeUndoRefusal(from result: ProcessResult) throws -> GGUndoRefusal? {
        do {
            let response = try decodeVersioned(GGUndoResponse.self, from: result)
            return response.status == "refused" ? response.refusal : nil
        } catch let error as GGServiceError {
            if case .unsupportedSchema = error { throw error }
            return nil
        }
    }

    public init(runner: GGCommandRunning = ProcessGGCommandRunner(), syncPostSummaryDeadlineNanoseconds: UInt64 = 6_000_000_000) {
        self.runner = runner
        self.syncPostSummaryDeadlineNanoseconds = syncPostSummaryDeadlineNanoseconds
    }
}

public struct GGLandStream: Sendable {
    public let events: AsyncThrowingStream<GGLandEvent, Error>
    public let cancel: @Sendable () -> Void

    public init(events: AsyncThrowingStream<GGLandEvent, Error>, cancel: @escaping @Sendable () -> Void) {
        self.events = events
        self.cancel = cancel
    }
}

private struct GGLandStreamValidator {
    private enum ReportedEntry {
        case queued(prNumber: Int)
        case completed(successful: Bool)
    }

    private var start: (stack: String, base: String, totalEntries: Int)?
    private var entries: [Int: ReportedEntry] = [:]
    private var sawTerminalEvent = false

    mutating func accept(_ event: GGLandEvent) throws {
        guard !sawTerminalEvent else {
            throw GGServiceError.malformedOutput("gg land emitted data after a terminal event.")
        }

        switch event {
        case .start(let stack, let base, let totalEntries):
            guard start == nil else {
                throw GGServiceError.malformedOutput("gg land emitted duplicate start events.")
            }
            guard totalEntries >= 0 else {
                throw GGServiceError.malformedOutput("gg land start reported a negative entry count.")
            }
            start = (stack, base, totalEntries)

        case .wait(let wait):
            try validatePosition(wait.position, event: "wait")
            switch entries[wait.position] {
            case nil:
                break
            case .queued(let prNumber) where wait.phase == .mergeTrain && wait.prNumber == prNumber:
                break
            case .queued:
                throw GGServiceError.malformedOutput("gg land wait did not match its queued entry.")
            case .completed:
                throw GGServiceError.malformedOutput("gg land emitted wait after that entry completed.")
            }

        case .entry(let entry):
            try validatePosition(entry.position, event: "entry")
            // gg reports submission before polling a merge train, then updates
            // the same entry when GitLab confirms the merge.
            if let previous = entries[entry.position] {
                guard case .queued(let prNumber) = previous,
                      entry.prNumber == prNumber, entry.action == "merged", entry.error == nil
                else {
                    throw GGServiceError.malformedOutput("gg land emitted an invalid update for a reported entry.")
                }
            }
            if entry.error == nil, let prNumber = entry.prNumber,
               entry.action == "queued" || entry.action == "already_queued" {
                entries[entry.position] = .queued(prNumber: prNumber)
            } else {
                entries[entry.position] = .completed(successful: entry.error == nil)
            }

        case .summary(let summary):
            guard let start else {
                throw GGServiceError.malformedOutput("gg land emitted summary before start.")
            }
            guard summary.stack == start.stack, summary.base == start.base else {
                throw GGServiceError.malformedOutput("gg land summary did not match start identity.")
            }
            var summaryPositions = Set<Int>()
            for entry in summary.landed {
                guard entry.position >= 1, entry.position <= start.totalEntries else {
                    throw GGServiceError.malformedOutput("gg land summary reported an entry outside its start range.")
                }
                guard summaryPositions.insert(entry.position).inserted else {
                    throw GGServiceError.malformedOutput("gg land summary reported duplicate entry positions.")
                }
            }
            guard entries.allSatisfy({ position, entry in
                if case .completed(successful: false) = entry { return true }
                return summaryPositions.contains(position)
            }) else {
                throw GGServiceError.malformedOutput("gg land summary omitted a completed entry.")
            }
            sawTerminalEvent = true

        case .error:
            sawTerminalEvent = true
        }
    }

    func finish() throws {
        guard sawTerminalEvent else {
            throw GGServiceError.malformedOutput("gg land ended without a summary or error event.")
        }
    }

    private func validatePosition(_ position: Int, event: String) throws {
        guard let start else {
            throw GGServiceError.malformedOutput("gg land emitted \(event) before start.")
        }
        guard position >= 1, position <= start.totalEntries else {
            throw GGServiceError.malformedOutput("gg land emitted \(event) outside its start range.")
        }
    }
}

private struct GGSchemaVersion: Decodable {
    let version: Int

    public init(version: Int) {
        self.version = version
    }
}

private struct GGCleanResponse: Decodable {
    struct Clean: Decodable {
        let cleaned: [String]
        let skipped: [String]
    }

    let clean: Clean

    public init(clean: Clean) {
        self.clean = clean
    }
}

private struct GGDropResponse: Decodable {
    let drop: GGDropResult

    public init(drop: GGDropResult) {
        self.drop = drop
    }
}

private struct GGUnstackResponse: Decodable {
    struct Unstack: Decodable {
        let originalStack: String
        let newStack: String
        let movedEntries: [GGUnstackCommit]
        let worktreePath: String?
        let currentStack: String?
    }

    let unstack: Unstack

    public init(unstack: Unstack) {
        self.unstack = unstack
    }
}

private struct GGRestackResponse: Decodable {
    let restack: GGRestackResult

    public init(restack: GGRestackResult) {
        self.restack = restack
    }
}

private struct GGUndoListResponse: Decodable {
    let operations: [GGOperationSummary]

    public init(operations: [GGOperationSummary]) {
        self.operations = operations
    }
}

private struct GGUndoResponse: Decodable {
    let status: String
    let undone: GGOperationSummary?
    let refusal: GGUndoRefusal?

    public init(status: String, undone: GGOperationSummary?, refusal: GGUndoRefusal?) {
        self.status = status
        self.undone = undone
        self.refusal = refusal
    }
}

private struct GGUndoRefusal: Decodable {
    let message: String
    let hints: [String]

    private enum CodingKeys: String, CodingKey {
        case message, hints
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = try container.decode(String.self, forKey: .message)
        hints = try container.decodeIfPresent([String].self, forKey: .hints) ?? []
    }
}

/// Session-cached gg availability, probed once at startup and re-probed
/// (force) after the Settings install flow completes.
@MainActor
@Observable
public final class GGAvailability {
    public static let shared = GGAvailability()

    public private(set) var version: String?
    public private(set) var hasProbed = false
    public private(set) var ggMCPBinaryPath: String?
    public private(set) var capabilities = GGCapabilities(
        structuredSplit: false,
        keepCurrentUnstack: false
    )

    public var isInstalled: Bool { version != nil }

    /// Resolves an executable path via `which` on the login-shell PATH.
    /// Never executes the target binary (gg-mcp is a stdio server that
    /// would block if run); `which` only resolves.
    public static let defaultWhich: @Sendable (String) async -> String? = { name in
        guard let result = try? await Process.run(
            "/usr/bin/env", args: ["which", name], env: Process.gitEnv()
        ), result.exitCode == 0 else { return nil }
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    public func probe(
        service: GGService = GGService(),
        which: @Sendable (String) async -> String? = GGAvailability.defaultWhich,
        force: Bool = false
    ) async {
        if hasProbed && !force { return }
        let detectedVersion = await service.probeVersion()
        let detectedMCPBinaryPath = detectedVersion != nil ? await which("gg-mcp") : nil
        let detectedCapabilities = detectedVersion != nil
            ? await service.probeCapabilities()
            : GGCapabilities(structuredSplit: false, keepCurrentUnstack: false)

        if version != detectedVersion { version = detectedVersion }
        if ggMCPBinaryPath != detectedMCPBinaryPath { ggMCPBinaryPath = detectedMCPBinaryPath }
        if capabilities != detectedCapabilities { capabilities = detectedCapabilities }
        if !hasProbed { hasProbed = true }
    }

    public init() {}
}
