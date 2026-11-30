import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures

/// Observable state of one language server process, shared by every pane that
/// shows it. Owned by `WorkspaceLSPManager`; the same object survives restarts
/// of its server so views holding it keep updating.
@Observable
@MainActor
public final class LSPServerStatus {
    public enum Phase: Equatable, Sendable {
        case starting
        case indexing([LSPClient.ProgressTask])
        case ready
        case crashed(CrashDetail)
    }

    public struct CrashDetail: Equatable, Sendable {
        public var termination: SpawnedProcess.Termination?
        public var uptime: Duration?
        public var outputTail: [String] = []
        public var initializeError: String?

        public init(termination: SpawnedProcess.Termination? = nil, uptime: Duration? = nil, outputTail: [String] = [], initializeError: String? = nil) {
            self.termination = termination
            self.uptime = uptime
            self.outputTail = outputTail
            self.initializeError = initializeError
        }
    }

    public nonisolated let id = UUID()
    nonisolated public let language: String
    nonisolated public let command: String
    nonisolated public let root: String
    nonisolated public let remoteHost: String?
    public private(set) var phase: Phase = .starting

    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var tasks: [LSPClient.ProgressTask] = []
    /// `initialize` has either succeeded or failed. Exit and failure reports
    /// that arrive before that are held so a server dying mid-initialize
    /// publishes one crash carrying both, not a partial one that is rewritten.
    @ObservationIgnored private var initializeResolved = false
    @ObservationIgnored private var pendingExit: LSPClient.ExitDetail?
    @ObservationIgnored private var pendingInitializeError: String?

    public init(language: String, command: String, root: String, remoteHost: String?) {
        self.language = language
        self.command = command
        self.root = root
        self.remoteHost = remoteHost
    }

    /// Remote marker discovery can return a path on the host or an Alas virtual path.
    public var workspacePath: String {
        remoteHost.map { RemotePath.virtual(host: $0, realPath: RemotePath.realPath(root)) } ?? root
    }

    public func pythonInterpreter(in environment: String) -> URL {
        let workspace = URL(fileURLWithPath: RemotePath.realPath(root), isDirectory: true)
        return URL(fileURLWithPath: environment, isDirectory: true, relativeTo: workspace)
            .appendingPathComponent("bin/python", isDirectory: false)
    }

    /// A fresh process for this server is starting (spawn or restart).
    public func reset() {
        initialized = false
        initializeResolved = false
        pendingExit = nil
        pendingInitializeError = nil
        tasks = []
        set(.starting)
    }

    public func markInitialized() {
        initializeResolved = true
        if let exit = pendingExit {
            // The process exited between the initialize reply and this hop.
            pendingExit = nil
            publishCrash(exit: exit, initializeError: nil)
            return
        }
        initialized = true
        if case .crashed = phase { return }
        set(tasks.isEmpty ? .ready : .indexing(tasks))
    }

    /// Progress that arrives before `initialize` completes is held until then.
    public func applyProgress(_ tasks: [LSPClient.ProgressTask]) {
        self.tasks = tasks
        guard initialized else { return }
        if case .crashed = phase { return }
        set(tasks.isEmpty ? .ready : .indexing(tasks))
    }

    public func recordExit(_ exit: LSPClient.ExitDetail) {
        guard initializeResolved else {
            pendingExit = exit
            return
        }
        // An initialize failure that was waiting for this exit completes now.
        let error = pendingInitializeError
        pendingInitializeError = nil
        publishCrash(exit: exit, initializeError: error)
    }

    /// `exitExpected`: the failure was caused by the server process ending, so
    /// its exit report follows (or already arrived) and the crash is published
    /// once that report merges in.
    public func recordInitializeFailure(_ message: String, exitExpected: Bool = false) {
        initializeResolved = true
        if let exit = pendingExit {
            pendingExit = nil
            publishCrash(exit: exit, initializeError: message)
        } else if exitExpected {
            pendingInitializeError = message
        } else {
            publishCrash(exit: nil, initializeError: message)
        }
    }

    private func publishCrash(exit: LSPClient.ExitDetail?, initializeError: String?) {
        var detail = CrashDetail()
        if case .crashed(let existing) = phase { detail = existing }
        if let exit {
            detail.termination = exit.termination
            detail.uptime = exit.uptime
            detail.outputTail = exit.outputTail
        }
        if let initializeError { detail.initializeError = initializeError }
        set(.crashed(detail))
    }

    private func set(_ newPhase: Phase) {
        if phase != newPhase { phase = newPhase }
    }
}
