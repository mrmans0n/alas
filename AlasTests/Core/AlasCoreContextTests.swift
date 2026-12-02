import Foundation
import Testing
@_spi(Testing) @_spi(AppHost) import AlasCore
@testable import Alas

@MainActor
struct AlasCoreContextTests {
    /// A `main` branch with one empty commit, built once and copied per test.
    private static let repoTemplate = Task { () throws -> URL in
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-core-template-\(UUID().uuidString)")
            .appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        // Auto-maintenance would race the per-test copy over maintenance.lock.
        for args in [
            ["init", "-q", "-b", "main"],
            ["config", "maintenance.auto", "false"],
            ["config", "gc.auto", "0"],
            ["commit", "-q", "--allow-empty", "-m", "init"]
        ] {
            let result = try await Process.git(args, cwd: repo)
            guard result.exitCode == 0 else { throw ProcessError.nonZeroExit(result.exitCode, result.stderr) }
        }
        return repo
    }

    /// The headless core drives a worktree, an agent session in it, and a run
    /// of one of its scripts, with no `AppState` or AppKit involved.
    @Test func drivesWorktreeSessionAndRunWithoutAppState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let agent = ACPMockClient()
        agent.script(method: "initialize") { _ in Data(#"{"protocolVersion":1,"sessionCapabilities":{}}"#.utf8) }
        agent.script(method: "session/new") { _ in Data(#"{"sessionId":"agent-session"}"#.utf8) }
        let projectsFile = root.appendingPathComponent("projects.json")
        let context = try AlasCoreContext(
            loadingFrom: PersistenceStore(),
            projectsFile: projectsFile,
            runHistoryStore: try RunHistoryStore(path: root.appendingPathComponent("history.sqlite").path),
            makeSessionManager: { owner, worktree in
                ACPSessionManager(
                    worktreeId: worktree.id,
                    worktreePath: worktree.path.path,
                    owner: owner,
                    persistence: ACPSessionPersistence(path: root.appendingPathComponent("sessions.sqlite").path),
                    setupEvaluator: { _ in .ready },
                    connectionFactory: { _, _, _ in ACPConnection(client: agent) }
                )
            }
        )

        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))
        let saved = try PersistenceStore().readIfExists(ProjectsFile.self, from: projectsFile)
        #expect(saved?.projects.first?.cachedWorktrees.isEmpty == false, "the first refresh's topology is persisted")
        let worktree = try await context.createWorktree(
            projectID: project.id,
            branch: "feature",
            base: "main",
            destination: root.appendingPathComponent("feature")
        )
        let reloaded = try AlasCoreContext(loadingFrom: PersistenceStore(), projectsFile: projectsFile, runHistoryStore: nil)
        _ = try await reloaded.projects.refreshWorktrees(projectId: project.id)
        #expect(reloaded.projects.worktrees(projectId: project.id).map(\.id).contains(worktree.id))

        let sessions = try context.sessionManager(for: worktree)
        defer { sessions.shutdownBackgroundTasks() }
        let session = sessions.createSession(agentId: "gemini")
        await sessions.attach(to: session.id, freshlyCreated: true)
        #expect(session.remoteSessionId == "agent-session")

        let scriptURL = root.appendingPathComponent("hello.sh")
        try "echo \"hello from $ALAS_BRANCH\"\nexit 3\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        let script = RunScript(
            scope: .repo,
            fileName: "hello.sh",
            fileURL: scriptURL,
            displayName: "Hello",
            onExit: .close,
            cwd: nil,
            isExecutable: false
        )
        #expect(try await context.runScript(script, in: worktree) == .failed(exitCode: 3))
        let record = try #require(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key))
        #expect(record.status == .finished(.failed(exitCode: 3)))
        await context.runHistory.flush()
        #expect(context.runHistory.hasReport(worktreeID: worktree.id, runID: record.id))
        let archived = try await context.runHistory.store?.entry(id: record.id)
        guard case let .available(text, _) = archived?.output else {
            Issue.record("the run's output is archived")
            return
        }
        #expect(text.contains("hello from feature"))

        // PDFs are staged by worktree id, images by the checkout's folder name.
        let attachments = Paths.acpAttachmentsDir(forWorktreeId: worktree.id)
        let images = Paths.acpAttachmentsRoot.appendingPathComponent(worktree.path.lastPathComponent)
        defer {
            try? FileManager.default.removeItem(at: attachments)
            try? FileManager.default.removeItem(at: images)
        }
        let hash = String(repeating: "a", count: 64)
        try Paths.ensureDirectoryExists(attachments.appendingPathComponent(hash))
        try Data("pdf".utf8).write(to: attachments.appendingPathComponent("\(hash)/spec.pdf"))
        try Paths.ensureDirectoryExists(images)
        try Data("png".utf8).write(to: images.appendingPathComponent("\(hash).png"))
        // The folders of worktrees whose paths are under this one's, one with a hash-shaped name.
        try Paths.ensureDirectoryExists(attachments.appendingPathComponent("nested"))
        let hashNamed = String(repeating: "b", count: 64)
        try Paths.ensureDirectoryExists(attachments.appendingPathComponent("\(hashNamed)/\(hash)"))
        try Data("pdf".utf8).write(to: attachments.appendingPathComponent("\(hashNamed)/\(hash)/spec.pdf"))

        try await context.archiveWorktree(worktree)
        #expect(FileManager.default.fileExists(atPath: attachments.path), "archiving keeps staged attachments")
        #expect(!context.projects.visibleWorktrees(projectId: project.id).map(\.id).contains(worktree.id))
        #expect(context.sessionManagers[.worktree(worktree.id)] == nil)
        #expect(try await context.runHistory.store?.entry(id: record.id) != nil, "archiving keeps run history")
        #expect(context.projects.operationState(for: worktree) == nil, "the archive claim is released")
        try context.unarchiveWorktree(path: worktree.path, projectID: project.id)
        #expect(context.projects.visibleWorktrees(projectId: project.id).map(\.id).contains(worktree.id))

        let longURL = root.appendingPathComponent("long.sh")
        try "sleep 300\n".write(to: longURL, atomically: true, encoding: .utf8)
        let long = RunScript(
            scope: .repo, fileName: "long.sh", fileURL: longURL,
            displayName: "Long", onExit: .close, cwd: nil, isExecutable: false
        )
        let longRun = Task { try await context.runScript(long, in: worktree) }
        let deadline = ContinuousClock.now + .seconds(30)
        while context.runRecords.record(worktreeID: worktree.id, scriptKey: long.key) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        try await context.deleteWorktree(worktree)
        await #expect(throws: CancellationError.self, "deleting the worktree stops its headless runs") {
            _ = try await longRun.value
        }
        #expect(!context.projects.worktrees(projectId: project.id).map(\.id).contains(worktree.id))
        #expect(context.sessionManagers[.worktree(worktree.id)] == nil)
        #expect(context.runRecords.records(worktreeID: worktree.id).isEmpty)
        #expect(try await context.runHistory.store?.entry(id: record.id) == nil, "the deleted worktree's history goes with it")
        let left = try FileManager.default.contentsOfDirectory(atPath: attachments.path)
        #expect(Set(left) == ["nested", hashNamed], "so do its staged attachments, but not nested worktrees' folders")
        #expect(!FileManager.default.fileExists(atPath: images.path))
    }

    /// A script that ran but never reported its exit status still ran, so
    /// its run is recorded with an unknown outcome instead of being undone.
    @Test func runThatExecutedWithoutReportingKeepsAnUnknownRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "true\n".write(to: root.appendingPathComponent("noop.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "noop.sh", fileURL: root.appendingPathComponent("noop.sh"),
            displayName: "Noop", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            runs: RunService(launch: { _, _ in 7 }),
            runHistoryStore: nil
        )

        await #expect(throws: RunService.RunError.completionNotPublished(exitCode: 7)) {
            try await context.runScript(script, in: worktree)
        }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status == .finished(.unknown))
    }

    /// A process that ends with a cancellation nobody asked for is a run that
    /// never reported, not a deliberate stop: it settles, and the caller learns why.
    @Test(.timeLimit(.minutes(1)))
    func processCancellingItselfSettlesTheRun() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "true\n".write(to: root.appendingPathComponent("noop.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "noop.sh", fileURL: root.appendingPathComponent("noop.sh"),
            displayName: "Noop", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            runs: RunService(launch: { _, _ in throw CancellationError() }),
            runHistoryStore: nil
        )

        await #expect(throws: CancellationError.self) {
            try await context.runScript(script, in: worktree)
        }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status == .finished(.unknown))
    }

    /// A shell that never spawned ran nothing: the previous outcome stays,
    /// and the caller gets the spawn error.
    @Test func processThatNeverSpawnedLeavesThePreviousRecord() async throws {
        struct SpawnFailed: Error {}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "true\n".write(to: root.appendingPathComponent("noop.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "noop.sh", fileURL: root.appendingPathComponent("noop.sh"),
            displayName: "Noop", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            runs: RunService(launch: { _, _ in throw SpawnFailed() }),
            runHistoryStore: nil
        )
        var previous = RunRecord(
            id: "previous", scriptKey: script.key, scriptName: "Noop", worktreeID: worktree.id, branch: "main",
            target: RunExecutionTarget(host: nil, workingDirectory: root.path), status: .running, startedAt: Date()
        )
        context.runRecords.begin(previous)
        let finished = context.runRecords.finish(runID: "previous", outcome: .succeeded, at: Date())
        previous = try #require(finished)

        await #expect(throws: SpawnFailed.self) {
            try await context.runScript(script, in: worktree)
        }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key) == previous)
    }

    /// Cancelling a headless run stops that run, never one that replaced it
    /// before the stop got to run.
    @Test(.timeLimit(.minutes(1)))
    func cancellingARunLeavesTheRunThatReplacedIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "sleep 300\n".write(to: root.appendingPathComponent("long.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "long.sh", fileURL: root.appendingPathComponent("long.sh"),
            displayName: "Long", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(projects: ProjectsManager(persistedProjects: [project]), runHistoryStore: nil)
        let first = Task { try await context.runScript(script, in: worktree) }
        while context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status != .running {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Same turn: the restart takes the slot before the cancellation's stop runs.
        first.cancel()
        let replacement = context.restartRun(script, in: worktree, isHidden: true)
        defer { context.stopRun(scriptKey: script.key, in: worktree) }

        await #expect(throws: CancellationError.self) { _ = try await first.value }
        guard case .started(let replacementID) = replacement else {
            Issue.record("Expected the restart to start, got \(replacement)")
            return
        }
        let current = context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)
        #expect(current?.id == replacementID)
        #expect(current?.status.isActive == true)
    }

    /// Giving up on every run, as quitting does, ends their processes too,
    /// not only the waiting for them.
    @Test(.timeLimit(.minutes(1)))
    func abandoningAllRunsEndsTheirProcesses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pidFile = root.appendingPathComponent("pid")
        try "echo $$ > '\(pidFile.path)'\nsleep 300\n".write(to: root.appendingPathComponent("long.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "long.sh", fileURL: root.appendingPathComponent("long.sh"),
            displayName: "Long", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(projects: ProjectsManager(persistedProjects: [project]), runHistoryStore: nil)
        let run = Task { try await context.runScript(script, in: worktree) }
        var pid: pid_t?
        while pid == nil {
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let shell = try #require(pid)

        context.abandonAllRuns()
        _ = try? await run.value

        // SIGTERM first, SIGKILL after a two second grace.
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(shell, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(kill(shell, 0) != 0, "the run's shell is still alive")
    }

    /// A run stopped on purpose stays stopped even when its shell, cancelled,
    /// then reports it never spawned.
    @Test(.timeLimit(.minutes(1)))
    func stoppedRunStaysStoppedWhenItsSpawnFailsLate() async throws {
        struct SpawnFailed: Error {}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "true\n".write(to: root.appendingPathComponent("noop.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "noop.sh", fileURL: root.appendingPathComponent("noop.sh"),
            displayName: "Noop", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            runs: RunService(launch: { _, _ in
                try? await Task.sleep(for: .seconds(300))
                throw SpawnFailed()
            }),
            runHistoryStore: nil
        )
        let run = Task { try await context.runScript(script, in: worktree) }
        while context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status != .running {
            try await Task.sleep(for: .milliseconds(20))
        }

        run.cancel()
        _ = try? await run.value
        // The cancelled shell's late failure reaches the observation shortly;
        // a rollback would replace the stopped record within that window.
        let deadline = ContinuousClock.now + .seconds(1)
        while context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status == .finished(.stopped),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status == .finished(.stopped))
    }

    /// A caller cancelled before its run even started still stops that run.
    @Test(.timeLimit(.minutes(1)))
    func runScriptCancelledBeforeStartingStopsItsRun() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "sleep 300\n".write(to: root.appendingPathComponent("long.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "long.sh", fileURL: root.appendingPathComponent("long.sh"),
            displayName: "Long", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(projects: ProjectsManager(persistedProjects: [project]), runHistoryStore: nil)

        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await context.runScript(script, in: worktree)
        }

        await #expect(throws: CancellationError.self) { _ = try await run.value }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status == .finished(.stopped))
    }

    /// A script still running is not started a second time next to it.
    @Test(.timeLimit(.minutes(1)))
    func startRunRefusesAScriptStillRunning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "sleep 300\n".write(to: root.appendingPathComponent("long.sh"), atomically: true, encoding: .utf8)
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "long.sh", fileURL: root.appendingPathComponent("long.sh"),
            displayName: "Long", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(projects: ProjectsManager(persistedProjects: [project]), runHistoryStore: nil)
        guard case .started(let firstID) = context.startRun(script, in: worktree, isHidden: true) else {
            Issue.record("Expected the first run to start")
            return
        }
        defer { context.stopRun(scriptKey: script.key, in: worktree) }
        while context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status != .running {
            try await Task.sleep(for: .milliseconds(20))
        }

        let second = context.startRun(script, in: worktree, isHidden: true)

        guard case .refused = second else {
            Issue.record("Expected the second run to be refused, got \(second)")
            return
        }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.id == firstID)
    }

    /// A second run of a script that is still running would displace the
    /// first one's record and drop its history, so it is refused.
    @Test func refusesToStartAScriptThatIsAlreadyRunning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "noop.sh", fileURL: root.appendingPathComponent("noop.sh"),
            displayName: "Noop", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            runs: RunService(launch: { _, _ in 0 }),
            runHistoryStore: nil
        )
        let running = RunRecord(
            id: "first", scriptKey: script.key, scriptName: "Noop", worktreeID: worktree.id, branch: "main",
            target: RunExecutionTarget(host: nil, workingDirectory: root.path), status: .running, startedAt: Date()
        )
        context.runRecords.begin(running)

        await #expect(throws: RunService.RunError.alreadyRunning) {
            try await context.runScript(script, in: worktree)
        }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key) == running)
    }

    /// The headless context admits no run or agent session into a worktree
    /// that is being created or deleted, not even through a cached manager.
    @Test func nothingNewStartsInAWorktreeBeingDeleted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: root.path, projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let script = RunScript(
            scope: .repo, fileName: "noop.sh", fileURL: root.appendingPathComponent("noop.sh"),
            displayName: "Noop", onExit: .close, cwd: nil, isExecutable: false
        )
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            runs: RunService(launch: { _, _ in 0 }),
            runHistoryStore: nil,
            makeSessionManager: { owner, worktree in
                ACPSessionManager(
                    worktreeId: worktree.id,
                    worktreePath: worktree.path.path,
                    owner: owner,
                    persistence: ACPSessionPersistence(
                        path: FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString).sqlite").path
                    )
                )
            }
        )
        _ = try context.sessionManager(for: worktree)
        context.projects.setOperationState(for: worktree, state: .deleting(projectId: "p"))

        await #expect(throws: AlasCoreContext.WorktreeOperationInProgress.self) {
            try await context.runScript(script, in: worktree)
        }
        #expect(throws: AlasCoreContext.WorktreeOperationInProgress.self) {
            try context.sessionManager(for: worktree)
        }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key) == nil)
    }

    /// Once Git has added the worktree it exists, so a refresh failing after
    /// that is left to the next refresh instead of failing the creation,
    /// which a retry could only repeat against the existing path.
    @Test func creationSurvivesARefreshThatFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let environment = TestHostEnvironment()
        environment.refresh = { _ in throw CocoaError(.fileReadUnknown) }
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: []),
            store: TestPersistenceStore(),
            projectsFile: root.appendingPathComponent("projects.json"),
            runHistoryStore: nil,
            environment: environment
        )
        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))

        let worktree = try await context.createWorktree(
            projectID: project.id, branch: "feature", base: "main", destination: root.appendingPathComponent("feature")
        )

        #expect(FileManager.default.fileExists(atPath: worktree.path.path))
        #expect(context.projects.operationState(for: worktree) == nil)
    }

    enum UnsavedCreation: CaseIterable {
        /// Its GG mode is only persisted by the creation's last save.
        case created
        /// Its pending branch name was not saved, then the app's hook
        /// approval was cancelled.
        case failedAfterward
    }

    /// A save that fails during a creation is reported, whether the creation
    /// then stands or fails: what it recorded is otherwise lost on restart.
    @Test(arguments: UnsavedCreation.allCases)
    func creationReportsAProjectListItCannotSave(_ scenario: UnsavedCreation) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let store = TestPersistenceStore()
        let environment = TestHostEnvironment()
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: []),
            store: store,
            projectsFile: root.appendingPathComponent("projects.json"),
            runHistoryStore: nil,
            environment: environment
        )
        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))
        var request = WorktreeCreateRequest(projectID: project.id, base: "main", branch: "feature", destination: root.appendingPathComponent("feature"))
        switch scenario {
        case .created:
            request.ggWorktreeMode = .on
        case .failedAfterward:
            request.namesBranchFromFirstPrompt = true
            request.cancelledHookApprovalFails = true
            environment.repoHookLoader = RepoHookLoader { _, _, _ in .data(Data("true\n".utf8)) }
            environment.repoHookPrompter = RepoHookPrompter(decide: { _, _, _ in .cancel }, decideFailure: { _, _ in .cancel })
        }
        let pending = try await context.beginCreate(request)
        store.writeError = CocoaError(.fileWriteOutOfSpace)

        switch (scenario, await context.finishCreate(pending)) {
        case (.created, .createdButNotSaved), (.failedAfterward, .failed(_, unsaved: .some)):
            break
        case (_, let outcome):
            Issue.record("Expected the save failure to be reported, got \(outcome)")
        }
    }

    /// The removal cannot be undone, so a project list that cannot be saved
    /// afterwards is reported rather than left to restore the deleted row,
    /// by the headless call and by the claimed deletion the app makes.
    @Test(arguments: [false, true])
    func deletionThatCannotSaveTheProjectListIsReported(throughClaim: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let store = TestPersistenceStore()
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: []),
            store: store,
            projectsFile: root.appendingPathComponent("projects.json"),
            runHistoryStore: nil
        )
        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))
        let worktree = try await context.createWorktree(
            projectID: project.id,
            branch: "feature",
            base: "main",
            destination: root.appendingPathComponent("feature")
        )
        store.writeError = CocoaError(.fileWriteOutOfSpace)

        if throughClaim {
            let claim = try context.beginDelete(worktree)
            let outcome = await context.deleteWorktree(worktree, claim: claim, options: WorktreeDeleteOptions())
            guard case .deletedButNotSaved = outcome else {
                Issue.record("Expected the save failure to be reported, got \(outcome)")
                return
            }
        } else {
            await #expect(throws: CocoaError.self) {
                try await context.deleteWorktree(worktree)
            }
        }
        #expect(!context.projects.worktrees(projectId: project.id).map(\.id).contains(worktree.id))
    }

    /// Every deletion path ends in the core's removal, so the VMs of a deleted
    /// worktree are settled there: deleted, or stopped when the deletion keeps them.
    @Test(arguments: [false, true])
    func removalHandsTheWorktreeOverForItsVMs(keepsVMs: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: []),
            store: TestPersistenceStore(),
            projectsFile: root.appendingPathComponent("projects.json"),
            runHistoryStore: nil
        )
        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))
        let worktree = try await context.createWorktree(
            projectID: project.id, branch: "feature", base: "main", destination: root.appendingPathComponent("feature")
        )
        var removed: [(id: String, keepsVMs: Bool)] = []
        context.didRemoveWorktree = { removed.append(($0.id, $1)) }

        let claim = try context.beginDelete(worktree)
        var options = WorktreeDeleteOptions()
        options.keepsVMs = keepsVMs
        #expect(await context.deleteWorktree(worktree, claim: claim, options: options) == .deleted)
        #expect(removed.map(\.id) == [worktree.id])
        #expect(removed.map(\.keepsVMs) == [keepsVMs])
    }

    /// A checkout recreated at the deleted one's path is someone else's work,
    /// so a stale `Worktree` must not remove it, even with `force`.
    @Test func refusesToDeleteACheckoutRecreatedAtTheSamePath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: []),
            store: TestPersistenceStore(),
            projectsFile: root.appendingPathComponent("projects.json"),
            runHistoryStore: nil
        )
        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))
        let destination = root.appendingPathComponent("feature")
        let stale = try await context.createWorktree(projectID: project.id, branch: "feature", base: "main", destination: destination)
        for args in [["worktree", "remove", "--force", destination.path], ["worktree", "add", "-q", "-b", "other", destination.path, "main"]] {
            let result = try await Process.git(args, cwd: repo)
            #expect(result.exitCode == 0, "\(result.stderr)")
        }

        await #expect(throws: WorktreeDeletionRefusal.changed("The path holds a different checkout")) {
            try await context.deleteWorktree(stale, force: true)
        }
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    enum Refusal: String, CaseIterable {
        case dirty, locked, checkpointRecoveryPending, unknownIdentity
    }

    /// A deletion that must not proceed is refused before anything is
    /// stopped, so the worktree's headless runs keep running.
    @Test(arguments: Refusal.allCases)
    func refusedDeletionLeavesHeadlessRunsAlone(_ refusal: Refusal) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: []),
            store: TestPersistenceStore(),
            projectsFile: root.appendingPathComponent("projects.json"),
            runHistoryStore: nil
        )
        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))
        var worktree = try await context.createWorktree(
            projectID: project.id, branch: "feature", base: "main", destination: root.appendingPathComponent("feature")
        )
        let lineageID = try #require(worktree.lineageID)
        switch refusal {
        case .dirty:
            try "dirt".write(to: worktree.path.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
        case .locked:
            let lock = try await Process.git(["worktree", "lock", worktree.path.path], cwd: repo)
            #expect(lock.exitCode == 0, "\(lock.stderr)")
        case .checkpointRecoveryPending:
            try await WorktreeCheckpointStore().writeJournal(CheckpointRestoreJournal(
                lineageID: lineageID,
                checkpointID: UUID(),
                recoveryCheckpointID: UUID(),
                phase: .prepared,
                stagingRoot: worktree.path.appendingPathComponent(".alas-checkpoint-restore-\(UUID().uuidString.lowercased())").path,
                selectedPaths: ["File.swift"],
                expectedFingerprint: "fingerprint",
                expectedIndexChecksum: "checksum"
            ))
        case .unknownIdentity:
            worktree.lineageID = nil
        }
        defer { try? FileManager.default.removeItem(at: Paths.checkpointsRoot.appendingPathComponent(lineageID, isDirectory: true)) }
        let scriptURL = root.appendingPathComponent("long.sh")
        try "sleep 300\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        let script = RunScript(
            scope: .repo, fileName: "long.sh", fileURL: scriptURL,
            displayName: "Long", onExit: .close, cwd: nil, isExecutable: false
        )
        let run = Task { try await context.runScript(script, in: worktree) }
        defer { run.cancel() }
        let deadline = ContinuousClock.now + .seconds(30)
        while context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        await #expect(throws: WorktreeDeletionRefusal.self) {
            try await context.deleteWorktree(worktree)
        }
        #expect(context.runRecords.record(worktreeID: worktree.id, scriptKey: script.key)?.status == .running)
    }

    enum HookApproval: CaseIterable {
        case approvedEarlier, unapproved, cancelled
    }

    /// A headless create runs the repository's create hook only when it was
    /// already approved: there is nobody to ask. A cancelled approval still
    /// leaves a created, listed worktree.
    @Test(arguments: HookApproval.allCases)
    func createRunsOnlyApprovedRepoHooks(_ approval: HookApproval) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.copyItem(at: try await Self.repoTemplate.value, to: repo)
        let environment = TestHostEnvironment()
        environment.repoHookLoader = RepoHookLoader { _, _, _ in .data(Data("touch hook-ran\n".utf8)) }
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: []),
            store: TestPersistenceStore(),
            projectsFile: root.appendingPathComponent("projects.json"),
            runHistoryStore: nil,
            environment: environment
        )
        let project = try await context.addProject(path: repo, displayName: "repo", icon: .default(color: "blue"))
        if approval == .cancelled {
            environment.repoHookPrompter = RepoHookPrompter(decide: { _, _, _ in .cancel }, decideFailure: { _, _ in .cancel })
        }
        if approval == .approvedEarlier {
            guard case let .loaded(hook) = await environment.repoHookLoader.load(event: .worktreeCreate, worktreeRoot: repo, host: nil) else {
                Issue.record("the fake hook loads")
                return
            }
            #expect(context.projects.approveRepoHook(projectId: project.id, hash: hook.hash))
        }

        let worktree = try await context.createWorktree(
            projectID: project.id, branch: "feature", base: "main", destination: root.appendingPathComponent("feature")
        )

        #expect(FileManager.default.fileExists(atPath: worktree.path.appendingPathComponent("hook-ran").path) == (approval == .approvedEarlier))
        #expect(context.projects.worktrees(projectId: project.id).map(\.id).contains(worktree.id))
    }

    /// A caller's prompter replaces the environment's, so opens asked for by
    /// a peer never reach the app's approval queue: approved hooks still run.
    @Test(arguments: [false, true])
    func preparedRepoHookAsksOnlyTheCallersPrompter(approvedEarlier: Bool) async throws {
        let root = URL(fileURLWithPath: "/tmp/alas-hook-\(UUID().uuidString)")
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: Worktree.makeId(path: root), projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let environment = TestHostEnvironment()
        environment.repoHookLoader = RepoHookLoader { _, _, _ in .data(Data("echo hook\n".utf8)) }
        // Asking the environment would throw `cancelled`.
        environment.repoHookPrompter = RepoHookPrompter(decide: { _, _, _ in .cancel }, decideFailure: { _, _ in .cancel })
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            store: TestPersistenceStore(),
            runHistoryStore: nil,
            environment: environment
        )
        if approvedEarlier {
            guard case let .loaded(hook) = await environment.repoHookLoader.load(event: .sessionOpen, worktreeRoot: root, host: nil) else {
                Issue.record("the fake hook loads")
                return
            }
            #expect(context.projects.approveRepoHook(projectId: project.id, hash: hook.hash))
        }

        let script = try await context.preparedRepoHook(
            event: .sessionOpen, project: project, worktree: worktree, context: .sessionOpen, prompter: .skipping
        )

        #expect(script == (approvedEarlier ? "echo hook\n" : nil))
    }

    /// Archiving claims the worktree, so nothing new starts in it and it
    /// cannot be unarchived until the archive is done.
    @Test func archiveClaimRefusesUnarchive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-core-\(UUID().uuidString)")
        let project = ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: Date())
        let worktree = Worktree(
            id: Worktree.makeId(path: root), projectId: "p", name: "main", branch: "main", path: root,
            status: .clean, lastActivity: Date()
        )
        let context = AlasCoreContext(
            projects: ProjectsManager(persistedProjects: [project]),
            store: TestPersistenceStore(),
            runHistoryStore: nil
        )
        context.projects.setOperationState(for: worktree, state: .archiving(projectId: "p"))

        #expect(throws: WorktreeArchiveRefusal.operationInProgress) {
            try context.unarchiveWorktree(path: root, projectID: "p")
        }
        #expect(!context.projects.admitsNewWork(in: worktree))
    }

    private static func scratchStorePath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("alas-rebind-\(UUID().uuidString).sqlite").path
    }

    /// The app replaces a loaded manager whose worktree moved to another
    /// project, so a project's managers come from the environment even when
    /// one is cached.
    @Test func projectManagersComeFromTheEnvironmentOverTheCache() async throws {
        let worktree = Worktree(
            id: "w", projectId: "p", name: "w", branch: "w",
            path: URL(fileURLWithPath: "/tmp/alas-rebind-w"), status: .clean, lastActivity: .distantPast
        )
        let projects = ProjectsManager(persistedProjects: [
            ProjectConfig(id: "p", name: "p", path: "/tmp/alas-rebind", color: "blue", addedAt: .distantPast),
        ])
        projects.insertOptimisticWorktree(worktree)
        let rebuilt = try ACPSessionManager(worktreeId: "w", worktreePath: worktree.path.path, store: ACPSessionStore(path: Self.scratchStorePath()))
        let environment = TestHostEnvironment()
        environment.sessionManager = { _ in rebuilt }
        let context = AlasCoreContext(projects: projects, runHistoryStore: nil, environment: environment)
        context.sessionManagers[.worktree("w")] = try ACPSessionManager(
            worktreeId: "w", worktreePath: worktree.path.path, store: ACPSessionStore(path: Self.scratchStorePath()))

        let managers = await context.acpProjectManagers(projectId: "p", loadingRecentRows: false)

        #expect(managers.count == 1)
        #expect(managers.first?.manager === rebuilt)
    }
}

/// A headless environment whose repository hooks and refresh a test sets.
@MainActor
private final class TestHostEnvironment: AlasHostEnvironment {
    var repoHookLoader = RepoHookLoader()
    var repoHookPrompter: RepoHookPrompter = .skipping
    var refresh: ((String) async throws -> Bool)?
    var sessionManager: ((Worktree) -> ACPSessionManager)?

    func sessionManager(for worktree: Worktree, in core: AlasCoreContext) throws -> ACPSessionManager {
        if let sessionManager { return sessionManager(worktree) }
        return try core.sessionManager(for: worktree)
    }

    func refreshProjectWorktrees(_ projectID: String, in core: AlasCoreContext) async throws -> Bool {
        if let refresh { return try await refresh(projectID) }
        return try await core.projects.refreshWorktrees(projectId: projectID)
    }
}
