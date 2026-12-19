import Foundation
import Synchronization
import Testing
@_spi(Testing) @testable import AlasCore
@_spi(Testing) @_spi(AppHost) @testable import AlasHostCore

@MainActor
struct HostProtocolServerTests {
    /// A client that takes a snapshot and subscribes after its cursor hears
    /// it subscribed, then each change after the snapshot.
    @Test func subscribersHearTheirResponseThenTheChanges() async throws {
        let fixture = try Fixture()
        let client = Client()
        let connection = fixture.server.connect(caller: .localUser(uid: 501), send: client.receive)
        defer { connection.close() }

        await connection.receive(HostClientMessage(id: 1, request: .snapshot))
        guard case .response(1, .snapshot(let snapshot)) = client.messages.first else {
            Issue.record("expected a snapshot, got \(client.messages)")
            return
        }
        #expect(snapshot.worktrees.map(\.worktree) == [fixture.worktree])
        await connection.receive(HostClientMessage(id: 2, request: .subscribe(after: snapshot.cursor)))
        fixture.projects.setOperationState(for: fixture.worktree, state: .archiving(projectId: "p"))

        try await client.waitFor { $0.count == 3 }
        #expect(client.messages[1] == .response(id: 2, result: .subscribed))
        guard case .events(let events, let cursor) = client.messages[2] else {
            Issue.record("expected events, got \(client.messages[2])")
            return
        }
        #expect(events == [
            .worktreeChanged(WorktreeSnapshot(worktree: fixture.worktree, operation: .archiving, isArchived: false)),
        ])
        #expect(cursor.generation == snapshot.cursor.generation && cursor.sequence > snapshot.cursor.sequence)
    }

    /// A client that reads slowly holds its events back, where they coalesce,
    /// instead of being sent each intermediate state.
    @Test func aSlowClientGetsTheLatestState() async throws {
        let fixture = try Fixture()
        let client = Client()
        let connection = fixture.server.connect(caller: .localUser(uid: 501), send: client.receive)
        defer { connection.close() }
        await connection.receive(HostClientMessage(id: 1, request: .snapshot))
        guard case .response(1, .snapshot(let snapshot)) = client.messages.first else { return }
        await connection.receive(HostClientMessage(id: 2, request: .subscribe(after: snapshot.cursor)))

        client.holdsEvents = true
        fixture.projects.setOperationState(for: fixture.worktree, state: .archiving(projectId: "p"))
        try await client.waitFor { _ in client.heldEvents != nil }
        fixture.projects.setOperationState(for: fixture.worktree, state: .preparingDelete)
        fixture.projects.setOperationState(for: fixture.worktree, state: .deleting(projectId: "p"))
        // Let the host publish both changes while the client is still busy.
        try await client.waitFor { _ in fixture.host.worktrees.list().first?.operation == .deleting }
        await Task.yield()
        client.release()

        try await client.waitFor { $0.count == 4 }
        guard case .events(let events, _) = client.messages[3] else {
            Issue.record("expected events, got \(client.messages[3])")
            return
        }
        #expect(events == [
            .worktreeChanged(WorktreeSnapshot(worktree: fixture.worktree, operation: .deleting, isArchived: false)),
        ])
    }

    /// Requests overlap, but their messages leave in order: events never
    /// pass their subscribe response, and nothing follows an unsubscribe.
    @Test func messagesLeaveInTheOrderTheyAreQueued() async throws {
        let fixture = try Fixture()
        let client = Client()
        let connection = fixture.server.connect(caller: .localUser(uid: 501), send: client.receive)
        defer { connection.close() }
        await connection.receive(HostClientMessage(id: 1, request: .snapshot))
        guard case .response(1, .snapshot(let snapshot)) = client.messages.first else { return }

        client.heldResponseID = 2
        let subscribing = Task { await connection.receive(HostClientMessage(id: 2, request: .subscribe(after: snapshot.cursor))) }
        try await client.waitFor { _ in client.isHolding }
        let listing = Task { await connection.receive(HostClientMessage(id: 3, request: .listSessions)) }
        fixture.projects.setOperationState(for: fixture.worktree, state: .archiving(projectId: "p"))
        try await client.waitFor { _ in fixture.host.worktrees.list().first?.operation == .archiving }
        await Task.yield()
        #expect(client.messages.count == 1, "nothing passes the held subscribe response")
        client.release()
        await subscribing.value
        await listing.value
        try await client.waitFor { $0.count == 4 }
        #expect(client.messages[1] == .response(id: 2, result: .subscribed))
        #expect(client.messages[2] == .response(id: 3, result: .sessions(sessions: [])))
        guard case .events = client.messages[3] else {
            Issue.record("expected events last, got \(client.messages)")
            return
        }

        // An unsubscribe while a batch is being written comes after it, and
        // nothing comes after the unsubscribe.
        client.holdsEvents = true
        fixture.projects.setOperationState(for: fixture.worktree, state: .preparingDelete)
        try await client.waitFor { _ in client.heldEvents != nil }
        let unsubscribing = Task { await connection.receive(HostClientMessage(id: 4, request: .unsubscribe)) }
        fixture.projects.setOperationState(for: fixture.worktree, state: .deleting(projectId: "p"))
        try await client.waitFor { _ in fixture.host.worktrees.list().first?.operation == .deleting }
        await Task.yield()
        client.release()
        await unsubscribing.value
        try await client.waitFor { $0.last == .response(id: 4, result: .unsubscribed) }
        await Task.yield()
        #expect(client.messages.last == .response(id: 4, result: .unsubscribed))
    }

    @Test(arguments: [
        (HostClientMessage(version: 99, id: 1, request: .snapshot), HostError.unsupportedVersion(supported: HostProtocolVersion.current)),
        (
            HostClientMessage(id: 2, request: .archiveWorktree(
                worktree: WorktreeRef(projectID: "p", path: "/srv/missing"), lineageID: nil, branch: "missing"
            )),
            HostError.notFound(what: "worktree /srv/missing in project p")
        ),
        (
            HostClientMessage(id: 8, request: .unarchiveWorktree(worktree: WorktreeRef(projectID: "p", path: "/srv/missing"))),
            HostError.notFound(what: "worktree /srv/missing in project p")
        ),
        // A delete or archive names the checkout the client saw; one
        // replaced or switched since is not removed in its place.
        (
            HostClientMessage(id: 5, request: .archiveWorktree(
                worktree: WorktreeRef(projectID: "p", path: "/srv/feature"), lineageID: "seen", branch: "feature"
            )),
            HostError.worktreeArchive(refusal: .changed("The worktree changed since it was listed."))
        ),
        // The list can lag the disk: what is listed matches, but the path
        // holds no such checkout.
        (
            HostClientMessage(id: 7, request: .deleteWorktree(
                worktree: WorktreeRef(projectID: "p", path: "/srv/feature"),
                lineageID: "listed", branch: "feature", force: true, deleteBranchIfMerged: false
            )),
            HostError.worktreeDeletion(refusal: .changed("The checkout at this path changed."))
        ),
        (
            HostClientMessage(id: 6, request: .archiveWorktree(
                worktree: WorktreeRef(projectID: "p", path: "/srv/feature"), lineageID: "listed", branch: "feature"
            )),
            HostError.worktreeArchive(refusal: .changed("The checkout at this path changed."))
        ),
        (
            HostClientMessage(id: 3, request: .deleteWorktree(
                worktree: WorktreeRef(projectID: "p", path: "/srv/feature"),
                lineageID: "seen", branch: "feature", force: true, deleteBranchIfMerged: false
            )),
            HostError.worktreeDeletion(refusal: .changed("The worktree changed since it was listed."))
        ),
        (
            HostClientMessage(id: 4, request: .deleteWorktree(
                worktree: WorktreeRef(projectID: "p", path: "/srv/feature"),
                lineageID: "listed", branch: "old-branch", force: true, deleteBranchIfMerged: false
            )),
            HostError.worktreeDeletion(refusal: .changed("The worktree changed since it was listed."))
        ),
        (HostClientMessage(id: 9, request: .removeProject(projectID: "missing")), HostError.notFound(what: "project missing")),
    ])
    func refusedRequestsAnswerWithTheirError(_ message: HostClientMessage, _ error: HostError) async throws {
        let fixture = try Fixture()
        let client = Client()
        let connection = fixture.server.connect(caller: .localUser(uid: 501), send: client.receive)
        await connection.receive(message)
        #expect(client.messages == [.response(id: message.id, result: .failure(error: error))])
    }

    /// The refusals `host.worktrees.lifecycle.v1` added reach only a client that
    /// sent `discardUnsavedEdits`; an older one gets the message it can decode.
    @Test(arguments: [false, true])
    func newLifecycleRefusalsAreTypedOnlyForClientsThatAcknowledgeDiscards(typed: Bool) {
        let refusals: [any Error] = [
            WorktreeDeletionRefusal.unsavedEdits, WorktreeDeletionRefusal.ownedByWorkspaceCheckout("Owned."), WorktreeArchiveRefusal.unsavedEdits,
        ]
        let mapped = refusals.map { HostProtocolConnection.hostError(HostProtocolConnection.lifecycleRefusal($0, typed: typed)) }
        #expect(mapped == (typed
            ? [.worktreeDeletion(refusal: .unsavedEdits), .worktreeDeletion(refusal: .ownedByWorkspaceCheckout("Owned.")), .worktreeArchive(refusal: .unsavedEdits)]
            : refusals.map { .failed(message: $0.localizedDescription) }))
        #expect(HostProtocolConnection.hostError(HostProtocolConnection.lifecycleRefusal(WorktreeDeletionRefusal.needsForce("dirty"), typed: typed))
            == .worktreeDeletion(refusal: .needsForce("dirty")))
    }

    /// Only a listed worktree can be followed: an unknown id would keep a
    /// review refresh waking with no removal to ever end it.
    @Test func onlyListedWorktreesCanBeFollowed() async throws {
        let fixture = try Fixture()
        let client = Client()
        let connection = fixture.server.connect(caller: .localUser(uid: 501), send: client.receive)
        defer { connection.close() }
        let snapshot = try await fixture.host.snapshot()
        await connection.receive(HostClientMessage(id: 1, request: .subscribe(after: snapshot.cursor)))
        await connection.receive(HostClientMessage(id: 2, request: .followWorktree(worktreeID: "/srv/missing")))
        await connection.receive(HostClientMessage(id: 3, request: .followWorktree(worktreeID: fixture.worktree.id)))

        #expect(client.messages.contains(.response(id: 2, result: .failure(error: .notFound(what: "worktree /srv/missing")))))
        #expect(client.messages.contains(.response(id: 3, result: .done)))
    }

    /// Only a client that accepts `reviewStatus` hears it, intact over the
    /// wire, and once: reading the same status again publishes nothing.
    @Test func aReviewStatusReachesOnlyClientsThatAcceptIt() async throws {
        let fixture = try Fixture()
        let core = fixture.host.core
        let status = ShepherdFixtures.snapshot(ShepherdFixtures.request())
        let worktree = fixture.worktree
        core.reviewStatusRefresh = { _ in core.reviewLoop(for: worktree, baseBranch: "main").setSnapshotForTests(status) }
        let plain = Client()
        let accepting = Client()
        let plainConnection = fixture.server.connect(caller: .localUser(uid: 501), send: plain.receive)
        let acceptingConnection = fixture.server.connect(caller: .localUser(uid: 501), send: accepting.receive)
        defer {
            plainConnection.close()
            acceptingConnection.close()
        }
        let cursor = try await fixture.host.snapshot().cursor
        await plainConnection.receive(HostClientMessage(id: 1, request: .subscribe(after: cursor)))
        await acceptingConnection.receive(HostClientMessage(id: 1, request: .subscribeAccepting(after: cursor, events: ["reviewStatus"])))
        let ref = WorktreeRef(projectID: "p", path: worktree.path.path)

        await acceptingConnection.receive(HostClientMessage(id: 2, request: .reviewStatus(worktree: ref)))
        #expect(accepting.messages.contains(.response(id: 2, result: .reviewStatus(snapshot: status))))
        func events(_ messages: [HostServerMessage]) -> [HostEvent] {
            messages.flatMap { message -> [HostEvent] in
                guard case .events(let batch, _) = message else { return [] }
                return batch
            }
        }
        try await accepting.waitFor { !events($0).isEmpty }
        let batch = try #require(accepting.messages.first { !events([$0]).isEmpty })
        #expect(events([batch]) == [.reviewStatus(worktreeID: worktree.id, snapshot: status)])
        #expect(try JSONDecoder().decode(HostServerMessage.self, from: JSONEncoder().encode(batch)) == batch)

        await acceptingConnection.receive(HostClientMessage(id: 3, request: .reviewStatus(worktree: ref)))
        fixture.projects.setOperationState(for: worktree, state: .archiving(projectId: "p"))
        let archiving = HostEvent.worktreeChanged(WorktreeSnapshot(worktree: worktree, operation: .archiving, isArchived: false))
        try await accepting.waitFor { events($0).contains(archiving) }
        try await plain.waitFor { events($0).contains(archiving) }
        #expect(events(accepting.messages).filter { $0 != archiving }.count == 1)
        #expect(events(plain.messages) == [archiving])
    }

    /// Only a client that accepts `reviewsChanged` hears that a worktree's
    /// reviews changed.
    @Test func aReviewChangeReachesOnlyClientsThatAcceptIt() async throws {
        let fixture = try Fixture()
        let worktree = fixture.worktree
        let plain = Client()
        let accepting = Client()
        let plainConnection = fixture.server.connect(caller: .localUser(uid: 501), send: plain.receive)
        let acceptingConnection = fixture.server.connect(caller: .localUser(uid: 501), send: accepting.receive)
        defer {
            plainConnection.close()
            acceptingConnection.close()
        }
        let cursor = try await fixture.host.snapshot().cursor
        await plainConnection.receive(HostClientMessage(id: 1, request: .subscribe(after: cursor)))
        await acceptingConnection.receive(HostClientMessage(id: 1, request: .subscribeAccepting(after: cursor, events: ["reviewsChanged"])))
        func events(_ messages: [HostServerMessage]) -> [HostEvent] {
            messages.flatMap { message -> [HostEvent] in
                guard case .events(let batch, _) = message else { return [] }
                return batch
            }
        }

        _ = fixture.host.reviews.finish(origin: worktree, sessionID: nil, verdict: .approve, summary: "ok", projectWorktrees: [worktree])
        let changed = HostEvent.reviewsChanged(worktreeID: worktree.id)
        try await accepting.waitFor { events($0).contains(changed) }
        // A later event both clients get proves the plain one had its chance.
        fixture.projects.setOperationState(for: worktree, state: .archiving(projectId: "p"))
        try await plain.waitFor { events($0).contains { if case .worktreeChanged = $0 { true } else { false } } }
        #expect(!events(plain.messages).contains(changed))
    }

    /// A caller may keep only the connection, as the Remote gateway does:
    /// it still serves after the server value is gone.
    @Test func aConnectionServesAfterItsServerIsReleased() async throws {
        let fixture = try Fixture()
        let client = Client()
        let connection = HostProtocolServer(host: fixture.host).connect(caller: .localUser(uid: 501), send: client.receive)

        await connection.receive(HostClientMessage(id: 1, request: .listSessions))

        #expect(client.messages == [.response(id: 1, result: .sessions(sessions: []))])
    }

    /// Once the host stops serving, a connection opened before it answers
    /// that the host is stopping instead of serving the request.
    @Test func aClosedServerServesNoRequestOnOpenConnections() async throws {
        let fixture = try Fixture()
        let client = Client()
        let connection = fixture.server.connect(caller: .localUser(uid: 501), send: client.receive)

        fixture.server.close()
        await connection.receive(HostClientMessage(id: 1, request: .listSessions))

        #expect(client.messages == [.response(id: 1, result: .failure(error: .failed(message: "The host is stopping.")))])
    }

    /// Shutdown waits for a request still being served (here held in its
    /// script discovery, where a Git or SSH check would run) rather than
    /// exiting under it; the request then finds the host stopping.
    @Test func shutdownWaitsForARequestStillBeingServed() async throws {
        let fixture = try Fixture()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let server = HostProtocolServer(host: fixture.host) { _, _ in
            entered.continuation.yield()
            for await _ in release.stream { break }
            return [Self.devScript()]
        }
        let client = Client()
        let connection = server.connect(caller: .localUser(uid: 501), send: client.receive)
        let request = Task { await connection.receive(HostClientMessage(id: 1, request: .startRun(
            scriptKey: "repo:dev.sh", worktree: WorktreeRef(projectID: "p", path: fixture.worktree.path.path)
        ))) }
        for await _ in entered.stream { break }

        var shutdownFinished = false
        let shutdownBegan = AsyncStream<Void>.makeStream()
        let shutdown = Task {
            shutdownBegan.continuation.yield()
            await fixture.host.shutdown()
            shutdownFinished = true
        }
        // Both run on the main actor: this resumes once shutdown is suspended
        // on its first wait.
        for await _ in shutdownBegan.stream { break }
        #expect(!shutdownFinished)
        #expect(client.messages.isEmpty)
        release.continuation.yield()
        await request.value
        await shutdown.value

        #expect(client.messages == [.response(id: 1, result: .runStart(start: .refused(
            title: "Host stopping", message: "The host is stopping and starts no new runs."
        )))])
    }

    /// Archiving stopped everything in a worktree; a run does not start or
    /// restart there again, including one archived while its scripts were found.
    @Test(arguments: [false, true], [false, true])
    func runsDoNotStartInArchivedWorktrees(archivedDuringDiscovery: Bool, restart: Bool) async throws {
        let fixture = try Fixture()
        let projects = fixture.projects
        let worktree = fixture.worktree
        if !archivedDuringDiscovery {
            projects.setWorktreeHidden(projectId: "p", path: worktree.path, hidden: true)
        }
        let server = HostProtocolServer(host: fixture.host) { _, _ in
            await MainActor.run { projects.setWorktreeHidden(projectId: "p", path: worktree.path, hidden: true) }
            return [Self.devScript()]
        }
        let client = Client()
        let connection = server.connect(caller: .localUser(uid: 501), send: client.receive)
        let ref = WorktreeRef(projectID: "p", path: fixture.worktree.path.path)
        await connection.receive(HostClientMessage(
            id: 1, request: restart ? .restartRun(scriptKey: "repo:dev.sh", worktree: ref) : .startRun(scriptKey: "repo:dev.sh", worktree: ref)
        ))
        #expect(client.messages == [.response(id: 1, result: .runStart(start: .refused(
            title: "Worktree archived", message: "Unarchive the worktree to run scripts in it."
        )))])
    }

    /// The listing is the server's discovery with each script's run location;
    /// an archived worktree is refused as an unknown one is.
    @Test func runScriptsAreListedForListedWorktreesOnly() async throws {
        let fixture = try Fixture()
        let server = HostProtocolServer(host: fixture.host) { _, _ in [Self.devScript(cwd: "web")] }
        let client = Client()
        let connection = server.connect(caller: .remotePeer(deviceID: "d"), send: client.receive)
        let ref = WorktreeRef(projectID: "p", path: fixture.worktree.path.path)
        await connection.receive(HostClientMessage(id: 1, request: .listRunScripts(worktree: ref)))
        fixture.projects.setWorktreeHidden(projectId: "p", path: fixture.worktree.path, hidden: true)
        await connection.receive(HostClientMessage(id: 2, request: .listRunScripts(worktree: ref)))
        #expect(client.messages == [
            .response(id: 1, result: .runScripts(scripts: [HostRunScript(
                scope: .repo, fileName: "dev.sh", name: "Dev", cwd: "web",
                target: RunExecutionTarget(host: nil, workingDirectory: "/srv/feature/web")
            )])),
            .response(id: 2, result: .failure(error: .notFound(what: "worktree /srv/feature in project p"))),
        ])
    }

    /// A paired Mac or the local user updates a host that can update itself;
    /// an agent can't, and a host that can't is refused and advertises nothing.
    @Test(arguments: [
        (caller: HostCaller.remotePeer(deviceID: "d"), updates: true, canUpdate: true),
        (caller: .localUser(uid: 501), updates: true, canUpdate: true),
        (caller: .session(id: "s"), updates: false, canUpdate: true),
        (caller: .remotePeer(deviceID: "d"), updates: false, canUpdate: false),
    ])
    func onlyAPersonUpdatesAHostThatCanUpdateItself(_ c: (caller: HostCaller, updates: Bool, canUpdate: Bool)) async throws {
        let fixture = try Fixture()
        var updates = 0
        if c.canUpdate { fixture.host.selfUpdate = { updates += 1 } }
        let client = Client()
        let connection = HostProtocolServer(host: fixture.host).connect(caller: c.caller, send: client.receive)
        await connection.receive(HostClientMessage(id: 1, request: .updateHost))
        #expect(updates == (c.updates ? 1 : 0))
        #expect(fixture.host.servedCapabilities.contains(HostProtocolCapability.updateV1) == c.canUpdate)
        guard case .response(_, let result)? = client.messages.first else {
            Issue.record("expected a response")
            return
        }
        #expect((result == .done) == c.updates)
    }

    /// A run asked for over the host protocol is shown as the script says, or
    /// for a restart as its open console is. It becomes the active tab only to
    /// replace the active console, so the host's screen stays where it was.
    /// Only a local caller is asked about an unapproved repository hook.
    @Test(arguments: [
        (restart: false, console: RunScriptConsole.hidden, openConsoleIsHidden: Bool?.some(false), active: false, hidden: true, activates: false),
        (restart: false, console: .shown, openConsoleIsHidden: nil, active: false, hidden: false, activates: false),
        (restart: true, console: .shown, openConsoleIsHidden: true, active: false, hidden: true, activates: false),
        (restart: true, console: .hidden, openConsoleIsHidden: nil, active: false, hidden: true, activates: false),
        (restart: true, console: .shown, openConsoleIsHidden: false, active: true, hidden: false, activates: true),
    ], [HostCaller.remotePeer(deviceID: "d"), .localUser(uid: 501)])
    func hostProtocolRunsFollowTheConsoleSettingAndActivateOnlyInPlaceOfTheActiveConsole(
        _ run: (restart: Bool, console: RunScriptConsole, openConsoleIsHidden: Bool?, active: Bool, hidden: Bool, activates: Bool),
        caller: HostCaller
    ) async throws {
        let (restart, console, openConsoleIsHidden, active, hidden, activates) = run
        let environment = RecordingRunEnvironment()
        environment.openConsoleIsHidden = openConsoleIsHidden
        environment.launcher.hostsActiveConsole = active
        let fixture = try Fixture(environment: environment)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("alas-run-\(UUID().uuidString).sh")
        try "#!/bin/sh\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let server = HostProtocolServer(host: fixture.host) { _, _ in [Self.devScript(console: console, fileURL: file)] }
        let connection = server.connect(caller: caller, send: Client().receive)
        let ref = WorktreeRef(projectID: "p", path: fixture.worktree.path.path)
        await connection.receive(HostClientMessage(id: 1, request: restart
            ? .restartRun(scriptKey: "repo:dev.sh", worktree: ref) : .startRun(scriptKey: "repo:dev.sh", worktree: ref)))
        await fixture.host.core.waitForStartingRunsForTesting()
        #expect(environment.launcher.requests.map(\.isHidden) == [hidden])
        #expect(environment.launcher.requests.map(\.activatesConsole) == [activates])
        #expect(environment.launcher.requests.map(\.promptsForRepoHooks) == [caller == .localUser(uid: 501)])
        let record = try #require(fixture.host.runs.list(worktreeID: fixture.worktree.id).first)
        #expect(record.consoleIsHidden == hidden)
    }

    nonisolated static func devScript(
        cwd: String? = nil, console: RunScriptConsole = .shown, fileURL: URL = URL(fileURLWithPath: "/srv/feature/dev.sh")
    ) -> RunScript {
        RunScript(
            scope: .repo, fileName: "dev.sh", fileURL: fileURL,
            displayName: "Dev", onExit: .close, cwd: cwd, isExecutable: true, console: console
        )
    }

    /// A host without gg says so only for a worktree its settings mean as a
    /// stack; any other keeps its pull request drawer.
    @Test(arguments: [
        (GGWorktreeContext.inactive(reason: .cliMissing), true, true),
        (.inactive(reason: .cliMissing), false, false),
        (.inactive(reason: .branchUsernameMissing), true, true),
        (.inactive(reason: .policyOff), true, false),
        (.active(stackName: "auth"), true, false),
    ])
    func aGGStackProblemShowsOnlyForAWorktreeMeantAsAStack(_ context: GGWorktreeContext, meantAsStack: Bool, shows: Bool) {
        #expect((AlasCoreContext.ggStackProblem(context, meantAsStack: meantAsStack) != nil) == shows)
    }

    /// A stack action needs what the Mac saw to still hold: Sync and Rebase
    /// the stack it named, Continue and Abort a paused operation, Absorb
    /// staged changes.
    @Test(arguments: [
        (HostGGStackAction.sync, "The stack changed on the host. Review it and try again."),
        (.rebase, "The stack changed on the host. Review it and try again."),
        (.continueOperation, "No gg operation is paused on the host."),
        (.abortOperation, "No gg operation is paused on the host."),
        (.absorbStaged, "Stage changes first."),
    ])
    func aStackActionRefusesWhatNoLongerHolds(_ action: HostGGStackAction, refusal: String) async throws {
        let fixture = try await RepoFixture(environment: RecordingRunEnvironment(servesWorktreeGit: true))
        defer { fixture.tearDown() }
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let ref = WorktreeRef(projectID: fixture.projectID, path: worktree.path.path)

        #expect(try await fixture.request(.ggStackAction(worktree: ref, stackName: "auth", action: action))
            == .failure(error: .failed(message: refusal)))
    }

    /// A land confirmed on the Mac holds only while it would merge the same
    /// entries: one inserted below the target, or the target gone, refuses it.
    @Test func aLandScopeChangesWhenAnEntryLandsInsideIt() {
        func stack(_ ids: [String]) -> GGStack {
            GGStack(name: "auth", base: "main", totalCommits: ids.count, syncedCommits: ids.count, currentPosition: 1, behindBase: 0,
                    entries: ids.enumerated().map { GGStackEntry(position: $0.offset + 1, sha: "s\($0.offset)", title: $0.element, ggId: $0.element) })
        }
        let confirmed = AlasCoreContext.ggLandScope(through: "c-2", in: stack(["c-1", "c-2", "c-3"]))
        #expect(confirmed == ["c-1", "c-2"])
        #expect(AlasCoreContext.ggLandScope(through: "c-2", in: stack(["c-1", "c-x", "c-2", "c-3"])) != confirmed)
        #expect(AlasCoreContext.ggLandScope(through: "c-2", in: stack(["c-1", "c-3"])) == nil)
    }

    /// A removed project leaves the host and the persisted list.
    @Test func removeProjectForgetsIt() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }

        #expect(try await fixture.request(.removeProject(projectID: fixture.projectID)) == .done)

        guard case .snapshot(let snapshot) = try await fixture.request(.snapshot) else {
            Issue.record("expected a snapshot")
            return
        }
        #expect(snapshot.projects.isEmpty)
        let persisted = try #require(try PersistenceStore().readIfExists(ProjectsFile.self, from: fixture.projectsFile))
        #expect(persisted.projects.isEmpty)
    }

    /// A project's and a worktree's gg modes set from a Mac are saved and
    /// listed, and a worktree set back to its project's lists none; a host
    /// that serves no worktree Git refuses them and keeps the modes it had.
    @Test(arguments: [true, false])
    func setGGModesSavesAndListsThem(served: Bool) async throws {
        let fixture = try await RepoFixture(environment: RecordingRunEnvironment(servesWorktreeGit: served))
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        let worktreeID = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first?.id)

        let response = try await fixture.request(.setProjectGGMode(projectID: fixture.projectID, mode: .on))
        let worktreeResponse = try await fixture.request(.setWorktreeGGMode(worktree: ref, mode: .off))

        let expected: GGProjectMode = served ? .on : .auto
        let expectedWorktrees: [String: GGWorktreeMode] = served ? [worktreeID: .off] : [:]
        if served { #expect(response == .done && worktreeResponse == .done) } else { #expect(response != .done && worktreeResponse != .done) }
        guard case .snapshot(let snapshot) = try await fixture.request(.snapshot) else {
            Issue.record("expected a snapshot")
            return
        }
        #expect(snapshot.projects.map(\.ggMode) == [expected])
        #expect(snapshot.projects.map(\.ggWorktreeModes) == [expectedWorktrees])
        let persisted = try #require(try PersistenceStore().readIfExists(ProjectsFile.self, from: fixture.projectsFile))
        #expect(persisted.projects.map(\.ggMode) == [expected])
        #expect(persisted.projects.map(\.ggWorktreeModes) == [expectedWorktrees])

        guard served else { return }
        #expect(try await fixture.request(.setWorktreeGGMode(worktree: ref, mode: .inherit)) == .done)
        guard case .snapshot(let inherited) = try await fixture.request(.snapshot) else {
            Issue.record("expected a snapshot")
            return
        }
        #expect(inherited.projects.map(\.ggWorktreeModes) == [[:]])
    }

    /// A project with a session in one of its worktrees stays, whether its
    /// agent runs or is still starting.
    @Test(arguments: [false, true])
    func removeProjectRefusesWhileWorkIsLive(waitsForTheAgent: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let core = fixture.core
        let worktree = try #require(core.projects.worktrees(projectId: fixture.projectID).first)
        _ = try await fixture.host.sessions.create(
            .worktree(WorktreeRef(projectID: fixture.projectID, path: worktree.path.path)), agentID: "gemini", caller: .app
        )
        if waitsForTheAgent {
            try await eventually { @MainActor in core.sessionManagers.values.contains { !$0.runners.isEmpty } }
        }

        #expect(try await fixture.request(.removeProject(projectID: fixture.projectID)) == .failure(error: .projectBusy))
        #expect(core.projects.projects.map(\.id) == [fixture.projectID])
        let persisted = try #require(try PersistenceStore().readIfExists(ProjectsFile.self, from: fixture.projectsFile))
        #expect(persisted.projects.map(\.id) == [fixture.projectID])
        let manager = try #require(core.sessionManagers[.worktree(worktree.id)])
        try await eventually { @MainActor in !manager.runners.isEmpty }
    }

    /// A session archived before it ever attached no longer keeps its
    /// project from being removed.
    @Test func removeProjectAfterAnUnattachedSessionIsArchived() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        fixture.core.sessionAttachScheduler = { _, _ in }
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let session = try await fixture.host.sessions.create(
            .worktree(WorktreeRef(projectID: fixture.projectID, path: worktree.path.path)), agentID: "gemini", caller: .app
        )
        try await fixture.host.sessions.archive(session.id, caller: .app)

        #expect(try await fixture.request(.removeProject(projectID: fixture.projectID)) == .done)
    }

    /// A worktree is read as a session in it would be, keyed by the worktree.
    @Test func worktreeReadsAnswerWithTheSessionReplyKeyedByTheWorktree() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let notes = worktree.path.appendingPathComponent("notes.txt")
        try "hi\n".write(to: notes, atomically: true, encoding: .utf8)
        let ref = WorktreeRef(projectID: fixture.projectID, path: worktree.path.path)

        guard case .worktreeRead(.fileContents(worktree.id, "notes.txt", "hi\n", false, let version?)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .file(path: "notes.txt")))
        else {
            Issue.record("expected the file's contents with its version")
            return
        }
        #expect(version.contentHash == WorktreeFileVersion.contentHash(of: Data("hi\n".utf8)))
        let modified = try FileManager.default.attributesOfItem(atPath: notes.path)[.modificationDate] as? Date
        #expect(version.modified == modified)
        guard case .worktreeRead(.fileTree(worktree.id, nil, let nodes, _)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .files(path: nil, comparisonMode: nil)))
        else {
            Issue.record("expected a file tree")
            return
        }
        #expect(nodes.contains { $0.path == "notes.txt" })
        guard case .worktreeRead(.fileUnavailable(worktree.id, "../outside", .pathRejected, _, _)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .file(path: "../outside")))
        else {
            Issue.record("expected the escape refused")
            return
        }
        #expect(try await fixture.request(.readWorktree(worktree: WorktreeRef(projectID: fixture.projectID, path: "/srv/missing"), read: .file(path: "a")))
            == .failure(error: .notFound(what: "worktree /srv/missing in project \(fixture.projectID)")))
        // An archived worktree is not listed, so it is not read either.
        fixture.core.projects.setWorktreeHidden(projectId: fixture.projectID, path: worktree.path, hidden: true)
        #expect(try await fixture.request(.readWorktree(worktree: ref, read: .file(path: "notes.txt")))
            == .failure(error: .notFound(what: "worktree \(ref.path) in project \(fixture.projectID)")))
    }

    /// A peer that picks a base branch sees the worktree's commits and files
    /// against it, as the local Changes tab's base picker shows them.
    @Test func aWorktreesChangesCompareAgainstTheBaseAPeerPicks() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        for arguments in [["branch", "picked"], ["commit", "-q", "--allow-empty", "-m", "Later"]] {
            let result = try await Process.git(arguments, cwd: repo)
            #expect(result.exitCode == 0, "\(arguments): \(result.stderr)")
        }
        try "new\n".write(to: repo.appendingPathComponent("later.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "later.txt"], cwd: repo)
        _ = try await Process.git(["commit", "-q", "-m", "Add later"], cwd: repo)

        guard case .worktreeRead(.changeList(_, let ref1, _, let files, _, _, let commits, _, _, _, _, _)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .changes(comparisonMode: nil, base: "picked")))
        else {
            Issue.record("expected a change list")
            return
        }
        #expect(ref1 == "picked")
        #expect(commits.map(\.subject) == ["Add later", "Later"])
        #expect(commits.allSatisfy { $0.authoredAt != nil && $0.filesChanged != nil })
        #expect(files.map(\.path) == ["later.txt"])
        guard case .worktreeRead(.fileTree(_, nil, let nodes, _)) = try await fixture.request(
            .readWorktree(worktree: ref, read: .files(path: nil, comparisonMode: nil, base: "picked")))
        else {
            Issue.record("expected a file tree")
            return
        }
        #expect(nodes.first { $0.path == "later.txt" }?.badge == "A")
    }

    /// The host merges only what the peer confirmed: the same request at the same head, checked out
    /// with nothing uncommitted, and still mergeable.
    @Test(arguments: [
        (localHead: ShepherdFixtures.head, dirty: false, confirmedHead: ShepherdFixtures.head, sameRequest: true, merges: true),
        (localHead: "b4", dirty: false, confirmedHead: ShepherdFixtures.head, sameRequest: true, merges: false),
        (localHead: ShepherdFixtures.head, dirty: true, confirmedHead: ShepherdFixtures.head, sameRequest: true, merges: false),
        (localHead: ShepherdFixtures.head, dirty: false, confirmedHead: "c5", sameRequest: true, merges: false),
        (localHead: ShepherdFixtures.head, dirty: false, confirmedHead: ShepherdFixtures.head, sameRequest: false, merges: false),
    ])
    func aPeersMergeGoesAheadOnlyAsConfirmed(
        localHead: String, dirty: Bool, confirmedHead: String, sameRequest: Bool, merges: Bool
    ) {
        let request = ShepherdFixtures.request()
        let snapshot = ShepherdFixtures.snapshot(request, localHead: localHead, dirty: dirty)
        let requestID = sameRequest ? request.id : request.id + "-other"
        #expect(AlasCoreContext.canMerge(snapshot, requestID: requestID, headSHA: confirmedHead) == merges)
    }

    /// "Load older" pages a worktree's commits before one it names, dated, and refuses anything but a
    /// commit SHA or HEAD, which git could otherwise read as an option.
    @Test func aWorktreesOlderCommitsArePagedBeforeTheOneNamed() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        for subject in ["First", "Second", "Third"] {
            let result = try await Process.git(["commit", "-q", "--allow-empty", "-m", subject], cwd: repo)
            #expect(result.exitCode == 0, "\(result.stderr)")
        }

        guard case .commits(let firstPage, nil) = try await fixture.request(.olderCommits(worktree: ref, before: "HEAD", count: 2)) else {
            Issue.record("expected a page of commits")
            return
        }
        #expect(firstPage.map(\.rawSubject) == ["Second", "First"])
        guard case .commits(let nextPage, _) = try await fixture.request(
            .olderCommits(worktree: ref, before: firstPage[0].sha, count: 1))
        else {
            Issue.record("expected the next page")
            return
        }
        #expect(nextPage.map(\.rawSubject) == ["First"])
        guard case .failure(.invalidRequest) = try await fixture.request(
            .olderCommits(worktree: ref, before: "--output=/tmp/x", count: 1))
        else {
            Issue.record("expected an option refused")
            return
        }
    }

    /// Past a list of commits ahead cut short, "Load older" lists on as the list does, a merge's side
    /// included, then the history from where the branch left its comparison ref.
    @Test func olderCommitsPastACutShortListContinueItThenTheHistoryBelow() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        func git(_ arguments: String...) async throws -> String {
            let result = try await Process.git(arguments, cwd: repo)
            #expect(result.exitCode == 0, "\(arguments): \(result.stderr)")
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await git("commit", "-q", "--allow-empty", "-m", "Base")
        let base = try await git("rev-parse", "HEAD")
        _ = try await git("checkout", "-q", "-b", "side")
        _ = try await git("commit", "-q", "--allow-empty", "-m", "Side")
        _ = try await git("checkout", "-q", "-")
        _ = try await git("commit", "-q", "--allow-empty", "-m", "Main")
        _ = try await git("merge", "-q", "--no-ff", "side", "-m", "Merge")

        // The list showed the merge; the page lists on from it.
        guard case .commits(let page, let aheadCount) = try await fixture.request(
            .olderCommits(worktree: ref, before: "HEAD", count: 4, comparisonRef: base, skip: 1))
        else {
            Issue.record("expected a page of commits")
            return
        }
        #expect(aheadCount == 2)
        #expect(Set(page.prefix(2).map(\.rawSubject)) == ["Main", "Side"])
        #expect(page.dropFirst(2).first?.rawSubject == "Base")
    }

    /// A peer's search dialog finds a worktree's files by name and its lines
    /// by content, as the local dialog would.
    @Test func aWorktreeIsSearchedByFileNameAndContent() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        try FileManager.default.createDirectory(
            at: worktree.path.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "let needle = 1\n".write(
            to: worktree.path.appendingPathComponent("src/haystack.swift"), atomically: true, encoding: .utf8)
        let ref = WorktreeRef(projectID: fixture.projectID, path: worktree.path.path)

        guard case .fileMatches(let files) = try await fixture.request(.searchFiles(worktree: ref, query: "haystack")) else {
            Issue.record("expected file matches")
            return
        }
        #expect(files.first?.path == "src/haystack.swift")
        #expect(files.first?.matchIndices.isEmpty == false)

        let options = HostContentSearchOptions(caseSensitive: false, wholeWord: false, regex: false)
        guard case .contentMatches(let hits, let failure) =
            try await fixture.request(.searchContent(worktree: ref, query: "needle", options: options))
        else {
            Issue.record("expected content matches")
            return
        }
        // Content search needs ripgrep, which a CI host may lack; it says so then.
        if failure != .searchToolMissing {
            #expect(failure == nil)
            #expect(hits.map(\.path) == ["src/haystack.swift"])
            #expect(hits.first?.line == 1)
        }
    }

    @Test(arguments: ["png", ""]) func transcriptImagesOutsideWorktreeTravelOverHostChannel(_ suffix: String) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let ref = WorktreeRef(projectID: fixture.projectID, path: worktree.path.path)
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("shot-\(UUID())\(suffix.isEmpty ? "" : "." + suffix)")
        defer { try? FileManager.default.removeItem(at: image) }
        let data = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg=="))
        try data.write(to: image)
        let reply = try await fixture.request(.readWorktree(worktree: ref, read: .transcriptImage(path: image.path)))
        #expect(reply == .worktreeRead(reply: .fileBytes(sessionId: worktree.id, path: image.path, data: data, byteSize: data.count)))
        // The editor's byte endpoint retains its worktree-only contract.
        let editor = try await fixture.request(.readWorktree(worktree: ref, read: .fileBytes(path: image.path, revision: nil)))
        #expect(editor == .worktreeRead(reply: .fileUnavailable(
            sessionId: worktree.id, path: image.path, reason: .pathRejected, byteSize: nil, message: nil)))
    }

    /// A preview reads a file's raw bytes, from the working tree or a stored
    /// side, under the text read's path rules and refused over the cap.
    @Test func aMacReadsAWorktreeFilesBytes() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let id = worktree.id
        func git(_ arguments: String...) async throws -> String {
            let result = try await Process.git(arguments, cwd: repo)
            #expect(result.exitCode == 0, "\(arguments): \(result.stderr)")
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func read(_ path: String, at revision: HostFileRevision? = nil) async throws -> RemoteServerMessage? {
            guard case .worktreeRead(let reply) = try await fixture.request(
                .readWorktree(worktree: ref, read: .fileBytes(path: path, revision: revision)))
            else { return nil }
            return reply
        }
        func bytes(_ data: Data, _ path: String = "icon.png") -> RemoteServerMessage {
            .fileBytes(sessionId: id, path: path, data: data, byteSize: data.count)
        }
        func refused(_ path: String, _ reason: RemoteFileAccessReason) -> RemoteServerMessage {
            .fileUnavailable(sessionId: id, path: path, reason: reason, byteSize: nil, message: nil)
        }
        let before = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0xFF, 0x01])
        let committed = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0xFF, 0x02, 0x0A])
        let working = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0xFE])
        let icon = repo.appendingPathComponent("icon.png")
        try before.write(to: icon)
        _ = try await git("add", "icon.png")
        _ = try await git("commit", "-q", "-m", "Add icon")
        try committed.write(to: icon)
        _ = try await git("commit", "-q", "-am", "Change icon")
        let sha = try await git("rev-parse", "HEAD")
        try working.write(to: icon)
        try Data([1]).write(to: repo.appendingPathComponent("new.bin"))

        #expect(try await read("icon.png") == bytes(working))
        #expect(try await read("icon.png", at: .index) == bytes(committed))
        #expect(try await read("icon.png", at: .head) == bytes(committed))
        #expect(try await read("icon.png", at: .base(comparisonMode: nil)) == bytes(committed))
        #expect(try await read("icon.png", at: .commit(sha: sha)) == bytes(committed))
        #expect(try await read("icon.png", at: .parent(sha: sha)) == bytes(before))
        #expect(try await read("new.bin", at: .base(comparisonMode: nil)) == refused("new.bin", .notFound))

        // Over the cap, refused with its size before it is read.
        for revision in [nil, HostFileRevision.commit(sha: sha)] {
            #expect(await fixture.core.remoteFileBytes(in: .found(worktree), path: "icon.png", revision: revision, maxBytes: 4)
                == .failure(reason: .tooLarge, byteSize: revision == nil ? working.count : committed.count, message: nil))
        }

        // The text read's path rules.
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("link.png"), withDestinationURL: icon)
        try Data("*.log\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        try Data([1]).write(to: repo.appendingPathComponent("debug.log"))
        #expect(try await read("link.png") == refused("link.png", .notFound))
        #expect(try await read("debug.log") == refused("debug.log", .pathRejected))
        #expect(try await read(".git/config") == refused(".git/config", .pathRejected))
        #expect(try await read(".git/config", at: .index) == refused(".git/config", .pathRejected))

        // Only verified commit SHAs name a revision.
        let tree = try await git("rev-parse", "HEAD^{tree}")
        for name in ["HEAD~1", tree, String(repeating: "0", count: 40)] {
            #expect(try await read("icon.png", at: .commit(sha: name)) == refused("icon.png", .pathRejected))
        }
    }

    /// Stash, checkpoint and range sides read as their diffs compare them,
    /// with only stashes and checkpoints the host lists and verified range ends.
    @Test func aMacReadsStashCheckpointAndRangeSidesBytes() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let id = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first).id
        func git(_ arguments: String...) async throws -> String {
            let result = try await Process.git(arguments, cwd: repo)
            #expect(result.exitCode == 0, "\(arguments): \(result.stderr)")
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func read(_ path: String, at revision: HostFileRevision) async throws -> RemoteServerMessage? {
            guard case .worktreeRead(let reply) = try await fixture.request(
                .readWorktree(worktree: ref, read: .fileBytes(path: path, revision: revision)))
            else { return nil }
            return reply
        }
        func bytes(_ data: Data, _ path: String = "icon.png") -> RemoteServerMessage {
            .fileBytes(sessionId: id, path: path, data: data, byteSize: data.count)
        }
        func refused(_ path: String, _ reason: RemoteFileAccessReason, _ message: String? = nil) -> RemoteServerMessage {
            .fileUnavailable(sessionId: id, path: path, reason: reason, byteSize: nil, message: message)
        }
        let icon = repo.appendingPathComponent("icon.png")
        let added = Data([0x89, 0x50, 0x01]), changed = Data([0x89, 0x50, 0x02])
        let checkpointed = Data([0x89, 0x50, 0x03]), stashed = Data([0x89, 0x50, 0x04]), untracked = Data([0x89, 0x50, 0x05])
        try added.write(to: icon)
        _ = try await git("add", "icon.png")
        _ = try await git("commit", "-q", "-m", "Add icon")
        let first = try await git("rev-parse", "HEAD")
        try changed.write(to: icon)
        _ = try await git("commit", "-q", "-am", "Change icon")
        let second = try await git("rev-parse", "HEAD")

        #expect(try await read("icon.png", at: .rangeBase(base: first, head: second, threeDot: false)) == bytes(added))
        #expect(try await read("icon.png", at: .rangeBase(base: second, head: first, threeDot: true)) == bytes(added))
        #expect(try await read("icon.png", at: .rangeBase(base: "HEAD~1", head: second, threeDot: false))
            == refused("icon.png", .pathRejected))

        // A pull request's sides are the commits its provider names to the
        // host for the diff it last served, at that diff's head, asked once
        // per diff read however many reads share it, and only ones the host has.
        let provider = FakeReviewProvider(kind: .github)
        provider.imageRevisions = CodeHostReviewImageRevisions(beforeSHA: first, afterSHA: second)
        let pullRequest = try await fixture.openPullRequestReview(provider)
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        func side(
            _ after: Bool, path: String = "icon.png", head: String = provider.headSHA, in other: Worktree? = nil
        ) async -> RemoteFileBytesResult {
            await fixture.core.remoteFileBytes(
                in: .found(other ?? worktree), path: path,
                revision: .providerReview(sessionID: pullRequest, after: after, head: head))
        }
        func diffRead() async throws {
            _ = try await fixture.request(.readProviderReview(worktree: ref, sessionID: pullRequest, withDiff: true))
        }
        #expect(await side(false) == .failure(
            reason: .gitFailed, byteSize: nil, message: "This review's diff isn't loaded on the host. Reload it and try again."))
        try await diffRead()
        provider.holdsRevisions = true
        async let before = side(false)
        async let after = side(true)
        try await eventually { await MainActor.run { provider.releaseRevisions != nil } }
        provider.releaseRevisions?.resume()
        #expect(await [before, after] == [.success(data: added), .success(data: changed)])
        #expect(provider.revisionCalls == 1)
        #expect(await side(true, head: "stale") == .failure(
            reason: .gitFailed, byteSize: nil, message: "This pull request changed since it was loaded. Reload it and try again."))
        // A side the host has no commit for (a fork's) is read through its
        // provider, from the review's own repository, for a file of the diff it served.
        let missing = String(repeating: "1", count: 40)
        provider.imageRevisions = CodeHostReviewImageRevisions(beforeSHA: second, afterSHA: missing)
        provider.headRepositoryOwner = "fork"
        provider.diff = "diff --git a/icon.png b/icon.png\nBinary files a/icon.png and b/icon.png differ\n"
        #expect(await side(false) == .success(data: added))
        try await diffRead()
        #expect(await side(false) == .success(data: changed))
        #expect(await side(true) == .success(data: provider.fileData))
        #expect(await side(true, path: "other.png") == .failure(reason: .pathRejected, byteSize: nil, message: nil))
        provider.fileError = ProcessError.outputTooLarge(maxBytes: RemoteWorktreeFileAccess.maxPreviewBytes)
        #expect(await side(true) == .failure(reason: .tooLarge, byteSize: nil, message: nil))
        #expect(provider.revisionCalls == 2)
        // The before side, and an after side with no head repository, read the base repository.
        provider.fileError = nil
        provider.imageRevisions = CodeHostReviewImageRevisions(beforeSHA: missing, afterSHA: missing)
        provider.headRepositoryOwner = nil
        try await diffRead()
        #expect(await [side(false), side(true)] == Array(repeating: .success(data: provider.fileData), count: 2))
        #expect(provider.fileReads
            == Array(repeating: "fork/app@\(missing):icon.png", count: 2) + Array(repeating: "acme/app@\(missing):icon.png", count: 2))
        // Another worktree can't read this one's review, cached or not.
        let other = Worktree(
            id: "other", projectId: worktree.projectId, name: "other", branch: "other",
            path: worktree.path, status: .clean, lastActivity: .distantPast)
        #expect(await side(false, in: other) == .failure(reason: .pathRejected, byteSize: nil, message: nil))

        // Unchanged since HEAD when the checkpoint was taken: HEAD's bytes, not the working file's.
        // Even with the working file unreadable now.
        let unchanged = try await fixture.checkpoint("Unchanged", in: ref).id
        try FileManager.default.removeItem(at: icon)
        try checkpointed.write(to: icon)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: icon.path)
        #expect(try await read("icon.png", at: .checkpoint(id: unchanged)) == bytes(changed))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: icon.path)
        let checkpoint = try await fixture.checkpoint("Before", in: ref).id
        try untracked.write(to: repo.appendingPathComponent("new.png"))
        #expect(try await read("icon.png", at: .checkpoint(id: checkpoint)) == bytes(checkpointed))
        #expect(try await read("new.png", at: .checkpoint(id: checkpoint)) == refused("new.png", .notFound))

        try stashed.write(to: icon)
        _ = try await git("stash", "push", "-q", "--include-untracked")
        guard case .stashes(let stashes) = try await fixture.request(.listStashes(worktree: ref)) else {
            Issue.record("expected stashes")
            return
        }
        let stash = HostStashRef(try #require(stashes.first))
        #expect(try await read("icon.png", at: .stashBase(stash)) == bytes(changed))
        #expect(try await read("icon.png", at: .stash(stash, untracked: false)) == bytes(stashed))
        #expect(try await read("new.png", at: .stash(stash, untracked: true)) == bytes(untracked, "new.png"))
        #expect(try await read("icon.png", at: .stash(HostStashRef(ref: stash.ref, sha: second), untracked: false))
            == refused("icon.png", .gitFailed, "This stash changed since it was listed. Refresh and try again."))
    }

    /// A file's history follows its renames, naming the file as each commit
    /// had it, and is cut at the cap with `truncated` set.
    @Test func aMacReadsAFilesHistory() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let id = worktree.id
        func git(_ arguments: String...) async throws {
            let result = try await Process.git(arguments, cwd: repo)
            #expect(result.exitCode == 0, "\(arguments): \(result.stderr)")
        }
        func write(_ text: String, _ path: String) throws {
            try text.write(to: repo.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try write("1\n2\n3\n", "a.txt")
        try await git("add", "a.txt")
        try await git("commit", "-q", "-m", "feat: add a")
        try write("1\n2\n3\n4\n", "a.txt")
        try await git("commit", "-q", "-am", "Edit a")
        try await git("mv", "a.txt", "b.txt")
        try await git("commit", "-q", "-m", "Rename a to b")
        try write("1\n2\nx\n4\n", "b.txt")
        try await git("commit", "-q", "-am", "Edit b")
        try write("new\n", "untracked.txt")

        guard case .worktreeRead(.fileHistory(id, "b.txt", let entries, false)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .fileHistory(path: "b.txt")))
        else {
            Issue.record("expected b.txt's history")
            return
        }
        #expect(entries.map(\.commit.rawSubject) == ["Edit b", "Rename a to b", "Edit a", "feat: add a"])
        #expect(entries.map(\.pathAtCommit) == ["b.txt", "b.txt", "a.txt", "a.txt"])
        #expect(entries.map { [$0.commit.insertions, $0.commit.deletions] } == [[1, 1], [0, 0], [1, 0], [3, 0]])

        let capped = await fixture.core.remoteFileHistory(in: .found(worktree), path: "b.txt", limit: 2)
        #expect(capped == .success(entries: Array(entries.prefix(2)), truncated: true))
        #expect(await fixture.core.remoteFileHistory(in: .found(worktree), path: "untracked.txt")
            == .success(entries: [], truncated: false))
        for path in [".git/config", "../x", "/etc/passwd"] {
            #expect(try await fixture.request(.readWorktree(worktree: ref, read: .fileHistory(path: path)))
                == .worktreeRead(reply: .fileHistoryFailed(sessionId: id, path: path, reason: .pathRejected, message: nil)))
        }
    }

    /// A range is read as a commit is, its replies named by the range. Refs
    /// must be SHAs, as stored review targets pin them, or a root's parent.
    @Test(arguments: [false, true])
    func rangeReadsAnswerAsCommitRepliesNamedByTheirRange(threeDot: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        func headSHA() async throws -> String {
            try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let base = try await headSHA()
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        #expect(try await Process.git(["add", "a.txt"], cwd: repo).exitCode == 0)
        #expect(try await Process.git(["commit", "-q", "-m", "Add a"], cwd: repo).exitCode == 0)
        let head = try await headSHA()
        let id = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first).id
        func read(_ read: HostWorktreeRead) async throws -> HostResponse {
            try await fixture.request(.readWorktree(worktree: ref, read: read))
        }

        for base in [base, "\(head)^"] {
            let spec = HostWorktreeRead.rangeSpec(base: base, head: head, threeDot: threeDot)
            guard case .worktreeRead(.commitFiles(id, spec, let files, false)) =
                try await read(.rangeFiles(base: base, head: head, threeDot: threeDot))
            else {
                Issue.record("expected the range's files")
                return
            }
            #expect(files.map(\.path) == ["a.txt"])
            guard case .worktreeRead(.commitDiffResult(id, spec, "a.txt", let hunks, false, _)) =
                try await read(.rangeDiff(base: base, head: head, threeDot: threeDot, path: "a.txt", originalPath: nil))
            else {
                Issue.record("expected the range's diff")
                return
            }
            #expect(!hunks.isEmpty)
        }
        if !threeDot {
            // A review from a root commit stores the empty tree as its base.
            let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
            guard case .worktreeRead(.commitFiles(id, _, let files, _)) =
                try await read(.rangeFiles(base: emptyTree, head: head, threeDot: false))
            else {
                Issue.record("expected the files from the empty tree")
                return
            }
            #expect(files.map(\.path).contains("a.txt"))
        }
        #expect(try await read(.rangeFiles(base: "main", head: head, threeDot: threeDot)) == .worktreeRead(reply: .commitFilesFailed(
            sessionId: id, sha: HostWorktreeRead.rangeSpec(base: "main", head: head, threeDot: threeDot),
            reason: .pathRejected, message: nil)))
        let tree = try await Process.git(["rev-parse", "HEAD^{tree}"], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard case .worktreeRead(.commitDiffFailed(id, _, "a.txt", .gitFailed, _)) =
            try await read(.rangeDiff(base: base, head: tree, threeDot: threeDot, path: "a.txt", originalPath: nil))
        else {
            Issue.record("expected a tree refused as a range end")
            return
        }
    }

    /// A linked worktree's branch is renamed and listed under its new name;
    /// the main checkout's is refused, as the local menu never offers it, and
    /// so is a rename of a branch the worktree is no longer listed on.
    @Test func renameBranchRenamesALinkedWorktreeOnly() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let main = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let linked = fixture.root.appendingPathComponent("feature")
        #expect(try await Process.git(["worktree", "add", "-q", "-b", "feature", linked.path], cwd: main.path).exitCode == 0)
        try await fixture.host.worktrees.refresh(projectID: fixture.projectID, caller: .app)
        let linkedRef = WorktreeRef(projectID: fixture.projectID, path: linked.path)

        #expect(try await fixture.request(.renameBranch(worktree: linkedRef, from: "feature", to: "renamed")) == .done)
        #expect(fixture.core.projects.worktrees(projectId: fixture.projectID)
            .first { $0.path.standardizedFileURL.path == linked.standardizedFileURL.path }?.branch == "renamed")
        #expect(try await fixture.request(.renameBranch(worktree: linkedRef, from: "feature", to: "again"))
            == .failure(error: .failed(message: "The worktree changed since it was listed.")))
        #expect(try await fixture.request(.renameBranch(
            worktree: WorktreeRef(projectID: fixture.projectID, path: main.path.path), from: main.branch, to: "nope"
        )) == .failure(error: .failed(message: "This worktree's branch cannot be renamed.")))
    }

    /// A staged rename is unstaged and discarded as both paths, as locally.
    @Test(arguments: [
        (HostWorktreeChange.unstage(paths: ["renamed.sh"]), " D .alas/scripts/hello.sh\n?? renamed.sh\n"),
        (HostWorktreeChange.discard(paths: ["renamed.sh"]), ""),
    ])
    func renamesAreUnstagedAndDiscardedAsBothPaths(change: HostWorktreeChange, porcelain: String) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        #expect(try await Process.git(["mv", ".alas/scripts/hello.sh", "renamed.sh"], cwd: repo).exitCode == 0)

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: change)) == .done)
        #expect(try await Process.git(["status", "--porcelain"], cwd: repo).stdout == porcelain)
    }

    @Test func commitThenAmendRewordsTheNewCommit() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        func mutate(_ change: HostWorktreeChange) async throws -> HostResponse {
            try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: change))
        }
        func head(_ format: String) async throws -> String {
            try await Process.git(["log", "-1", "--format=\(format)"], cwd: repo).stdout
        }

        #expect(try await mutate(.stage(paths: ["new.txt"])) == .done)
        #expect(try await mutate(.commit(subject: "Add new", body: "", amend: false)) == .done)
        #expect(try await head("%s") == "Add new\n")
        #expect(try await mutate(.commit(subject: "Reword", body: "Why", amend: true)) == .done)
        #expect(try await head("%s") == "Reword\n")
        #expect(try await head("%b") == "Why\n\n")
        #expect(try await Process.git(["rev-list", "--count", "HEAD"], cwd: repo).stdout == "2\n")
    }

    /// An app host keeps git, hunks included, and session recaps to the user at it, and to the
    /// user's own phone or full-scope browser; another paired Mac stays refused.
    @Test(arguments: [
        (RemoteDeviceKind.phone, RemoteDeviceScope.full, true),
        (.browser, .full, true),
        (.browser, .delegation, false),
        (.alasInstance, .full, false),
    ])
    func anAppHostServesGitAndRecapsToTheUsersOwnClients(kind: RemoteDeviceKind, scope: RemoteDeviceScope, served: Bool) async throws {
        let fixture = try await RepoFixture(environment: RecordingRunEnvironment())
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let server = HostProtocolServer(host: fixture.host)
        server.delegationPairing = RemotePairingService(store: MemoryDeviceStore(devices: [RemoteDevice(
            id: "d1", name: "d1", tokenHash: "d1", createdAt: .distantPast, lastSeenAt: nil, kind: kind, scope: scope
        )]))
        let client = Client()
        let connection = server.connect(caller: .remotePeer(deviceID: "d1"), send: client.receive)
        await connection.receive(HostClientMessage(id: 1, request: .mutateWorktree(
            worktree: ref, branch: "main", change: .stage(paths: ["new.txt"]))))
        guard case .response(1, let result) = client.messages.last else {
            Issue.record("no response")
            return
        }
        let refused = HostResponse.failure(error: .invalidRequest(reason: "This host does not serve git actions."))
        #expect(result == (served ? .done : refused))

        // Hunks too, which an app host otherwise doesn't serve: this one is past the gate, and stale.
        await connection.receive(HostClientMessage(id: 2, request: .mutateWorktree(worktree: ref, branch: "main", change: .hunk(
            path: "new.txt", stage: .unstaged, index: 0, header: "@@", linesHash: "", action: .stage))))
        guard case .response(2, let hunk) = client.messages.last else {
            Issue.record("no hunk response")
            return
        }
        let unserved = HostResponse.failure(error: .invalidRequest(reason: "This host does not serve this git action."))
        #expect(served ? hunk != unserved && hunk != refused : hunk == refused)

        // A recap reaches the environment past the same gate; this one writes none.
        await connection.receive(HostClientMessage(id: 3, request: .sessionRecap(sessionID: "s1")))
        guard case .response(3, let recap) = client.messages.last else {
            Issue.record("no recap response")
            return
        }
        let reason = served ? "This host does not summarize sessions." : "Only the user's own phone or browser asks for recaps."
        #expect(recap == .failure(error: .invalidRequest(reason: reason)))
    }

    enum Refusal: CaseIterable {
        case branchChanged, checkedOutSinceListed, staleDiscard, staleConflict, conflictedDirectory, nothingStaged, tooManyPaths,
            pendingCheckpoint, appHost, hidden, archivedWhileQueued
    }

    @Test(arguments: Refusal.allCases)
    func gitActionsAreRefused(_ refusal: Refusal) async throws {
        let environment: RecordingRunEnvironment? = switch refusal {
        case .pendingCheckpoint: RecordingRunEnvironment(servesWorktreeGit: true, blocksForCheckpoint: true)
        case .appHost: RecordingRunEnvironment()
        default: nil
        }
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        let (repo, ref) = refusal == .conflictedDirectory ? try await fixture.stopPullOnConflicts() : try await fixture.mainWorktree()
        var branch = "main"
        var change = HostWorktreeChange.stage(paths: ["x"])
        let expected: HostError
        switch refusal {
        case .branchChanged:
            branch = "other"
            expected = .failed(message: "The worktree changed since it was listed.")
        case .checkedOutSinceListed:
            // Nothing relists the worktree here: git alone knows it moved.
            #expect(try await Process.git(["checkout", "-q", "-b", "other"], cwd: repo).exitCode == 0)
            expected = .failed(message: "The worktree changed since it was listed.")
        case .tooManyPaths:
            change = .stage(paths: (0...10_000).map { "file\($0)" })
            expected = .invalidRequest(reason: "One request can name at most 10000 paths.")
        case .staleDiscard:
            change = .discard(paths: ["missing.txt"])
            expected = .failed(message: "These changes are no longer in the worktree.")
        case .staleConflict:
            // Not unmerged: taking a side would overwrite the host's edit.
            try "edited\n".write(to: repo.appendingPathComponent(".alas/scripts/hello.sh"), atomically: true, encoding: .utf8)
            change = .useTheirs(path: ".alas/scripts/hello.sh")
            expected = .failed(message: "The conflict on .alas/scripts/hello.sh changed; refresh and try again.")
        case .conflictedDirectory:
            // A folder holding a conflict is not one: its merged files keep their edits.
            let other = repo.appendingPathComponent(".alas/scripts/other.sh")
            try "staged\n".write(to: other, atomically: true, encoding: .utf8)
            #expect(try await Process.git(["add", ".alas/scripts/other.sh"], cwd: repo).exitCode == 0)
            try "edited\n".write(to: other, atomically: true, encoding: .utf8)
            change = .useTheirs(path: ".alas/scripts")
            expected = .failed(message: "The conflict on .alas/scripts changed; refresh and try again.")
        case .nothingStaged:
            change = .commit(subject: "Empty", body: "", amend: false)
            expected = .failed(message: "Nothing is staged to commit.")
        case .pendingCheckpoint:
            expected = .failed(message: "A checkpoint restore was interrupted on the host; recover it from Checkpoints first.")
        case .appHost:
            expected = .invalidRequest(reason: "This host does not serve git actions.")
            guard case .capabilities(let capabilities) = try await fixture.request(.capabilities) else {
                Issue.record("expected capabilities")
                return
            }
            #expect(!capabilities.contains(HostProtocolCapability.worktreesGitV1))
            #expect(try await fixture.request(.listStashes(worktree: ref))
                == .failure(error: .invalidRequest(reason: "This host does not serve this git action.")))
            #expect(try await fixture.request(.upstreamStatus(worktree: ref))
                == .failure(error: .invalidRequest(reason: "This host does not serve this git action.")))
            #expect(try await fixture.request(.followFile(worktree: ref, path: "notes.txt"))
                == .failure(error: .invalidRequest(reason: "This host does not serve file editing.")))
        case .hidden:
            fixture.core.projects.setWorktreeHidden(projectId: fixture.projectID, path: repo, hidden: true)
            expected = .notFound(what: "worktree \(ref.path) in project \(fixture.projectID)")
        case .archivedWhileQueued:
            // Past the endpoint's check, then archived while waiting on the gate.
            let listed = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
            fixture.core.projects.setWorktreeHidden(projectId: fixture.projectID, path: repo, hidden: true)
            await #expect(throws: HostError.notFound(what: "worktree \(ref.path) in project \(fixture.projectID)")) {
                try await fixture.host.worktrees.mutate(listed, branch: branch, change: change, caller: .app)
            }
            return
        }

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: branch, change: change)) == .failure(error: expected))
        if refusal == .staleConflict {
            #expect(try String(contentsOf: repo.appendingPathComponent(".alas/scripts/hello.sh"), encoding: .utf8) == "edited\n")
        }
        if refusal == .conflictedDirectory {
            #expect(try String(contentsOf: repo.appendingPathComponent(".alas/scripts/other.sh"), encoding: .utf8) == "edited\n")
        }
    }

    /// Paths come from the client: the host acts only inside the worktree,
    /// never through `..`, an absolute path, or a symlink out of it, and
    /// never on an empty path or one git would cut at a NUL.
    @Test(arguments: [
        ("../outside/inside.txt", "The path ../outside/inside.txt is outside the worktree."),
        ("/etc/hosts", "The path /etc/hosts is outside the worktree."),
        ("link/inside.txt", "The path link/inside.txt is outside the worktree."),
        ("", "A path is empty or holds a NUL character."),
        ("inside\0.txt", "A path is empty or holds a NUL character."),
    ])
    func gitActionsRefusePathsOutsideTheWorktree(_ path: String, reason: String) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let outside = fixture.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "keep\n".write(to: outside.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("link"), withDestinationURL: outside)

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .discard(paths: [path])))
            == .failure(error: .invalidRequest(reason: reason)))
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("inside.txt").path))
    }

    /// A client path is one path: a glob or pathspec magic matches nothing else.
    @Test(arguments: ["*.txt", ":(glob)*.txt"])
    func gitActionsTakePathsLiterally(_ path: String) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .stage(paths: [path])))
            == .failure(error: .failed(message: "fatal: pathspec '\(path)' did not match any files")))
        #expect(try await Process.git(["diff", "--cached", "--name-only"], cwd: repo).stdout == "")
    }

    /// A file in a folder that is gone is still inside a worktree reached
    /// through a symlinked path.
    @Test(arguments: [
        (HostWorktreeChange.unstage(paths: [".alas/scripts/hello.sh"]), " D .alas/scripts/hello.sh\n"),
        (HostWorktreeChange.discard(paths: [".alas/scripts/hello.sh"]), ""),
    ])
    func deletedFoldersOfASymlinkedWorktreeAreInside(change: HostWorktreeChange, porcelain: String) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let real = fixture.root.appendingPathComponent("real")
        let alias = fixture.root.appendingPathComponent("alias")
        try await GitTemplate.repository(at: real)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let projectID = try await fixture.host.projects.add(path: alias, displayName: "alias", icon: .default(), caller: .app).id
        let worktree = try #require(fixture.core.projects.worktrees(projectId: projectID).first)
        #expect(try await Process.git(["rm", "-r", "-q", ".alas"], cwd: real).exitCode == 0)
        let ref = WorktreeRef(projectID: projectID, path: worktree.path.path)

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: change)) == .done)
        #expect(try await Process.git(["status", "--porcelain"], cwd: real).stdout == porcelain)
    }

    /// The Mac learns why a pull stopped, and the host is left mid-rebase:
    /// relisted, the worktree is detached, and a commit or push on it is
    /// refused until the rebase is finished. Aborted, it is listed on its
    /// branch again, so the Mac's next change passes.
    @Test func pullStoppedOnConflictsLeavesTheRebaseInPlace() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.stopPullOnConflicts()
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/rebase-merge").path))

        try await fixture.host.worktrees.refresh(projectID: fixture.projectID, caller: .app)
        let branch = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first).branch
        #expect(branch == "(detached)")
        for change in [HostWorktreeChange.commit(subject: "Mid-rebase", body: "", amend: true), .push(forceWithLease: true)] {
            #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: branch, change: change)) == .failure(error: .failed(
                message: "A rebase, merge, cherry-pick or revert is in progress; finish or abort it first."
            )))
        }

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: branch, change: .abortOperation(kind: .rebase))) == .done)
        #expect(fixture.core.projects.worktrees(projectId: fixture.projectID).first?.branch == "main")
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .stage(paths: ["new.txt"]))) == .done)
    }

    /// Mid-rebase the worktree is still listed on its branch while git is
    /// detached: the Mac resolves and continues, or aborts, from there.
    @Test(arguments: [true, false])
    func aRebaseStoppedOnConflictsIsLeftFromTheMac(continues: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.stopPullOnConflicts()
        let ours = try await Process.git(["rev-parse", "ORIG_HEAD"], cwd: repo).stdout
        func mutate(_ change: HostWorktreeChange) async throws -> HostResponse {
            try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: change))
        }

        if continues {
            #expect(try await mutate(.useTheirs(path: ".alas/scripts/hello.sh")) == .done)
            #expect(try await mutate(.continueOperation(kind: .rebase)) == .done)
            #expect(try await Process.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: repo).stdout == "main\n")
            // A rebase's "theirs" is the commit being replayed.
            #expect(try String(contentsOf: repo.appendingPathComponent(".alas/scripts/hello.sh"), encoding: .utf8) == "ours\n")
        } else {
            #expect(try await mutate(.abortOperation(kind: .rebase)) == .done)
            #expect(try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout == ours)
        }
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/rebase-merge").path))
        guard case .worktreeRead(.changeList(_, _, _, _, _, _, _, _, _, _, let operation, _)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .changes(comparisonMode: nil)))
        else {
            Issue.record("expected the changes")
            return
        }
        #expect(operation == nil)
    }

    /// As locally, a conflicting cherry-pick stays in place: the Mac sees it
    /// in the changes and can leave it.
    @Test func aConflictingCherryPickLeavesAnOperationTheMacCanSeeAndLeave() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let script = repo.appendingPathComponent(".alas/scripts/hello.sh")
        for (branch, contents) in [("other", "theirs\n"), ("main", "ours\n")] {
            let checkout = branch == "other" ? ["checkout", "-q", "-b", "other"] : ["checkout", "-q", "main"]
            #expect(try await Process.git(checkout, cwd: repo).exitCode == 0)
            try contents.write(to: script, atomically: true, encoding: .utf8)
            let commit = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-am", contents]
            #expect(try await Process.git(commit, cwd: repo).exitCode == 0)
        }
        func sha(_ ref: String) async throws -> String {
            try await Process.git(["rev-parse", ref], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let (theirs, head) = try (await sha("other"), await sha("HEAD"))
        func mutate(_ change: HostWorktreeChange) async throws -> HostResponse {
            try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: change))
        }
        func changes() async throws -> (MergeOperation?, [RemoteChangedFile]) {
            guard case .worktreeRead(.changeList(_, _, _, let files, let staged, let unstaged, _, _, _, _, let operation, _)) =
                try await fixture.request(.readWorktree(worktree: ref, read: .changes(comparisonMode: nil)))
            else { throw HostError.failed(message: "expected the changes") }
            return (operation, files + staged + unstaged)
        }

        #expect(try await mutate(.cherryPick(sha: theirs)) == .done)
        let (operation, files) = try await changes()
        #expect(operation == .cherryPick(sha: theirs, summary: "theirs"))
        #expect(files.contains { $0.conflict != nil })

        #expect(try await mutate(.abortOperation(kind: .cherryPick)) == .done)
        #expect(try await changes().0 == nil)
        #expect(try await sha("HEAD") == head)
        #expect(try await Process.git(["status", "--porcelain"], cwd: repo).stdout == "")
    }

    /// A Mac merges or rebases onto another listed branch only, never over
    /// changes git would lose or into an operation already in progress.
    @Test func aMacMergesAndRebasesAListedWorktree() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let script = repo.appendingPathComponent(".alas/scripts/hello.sh")
        func git(_ arguments: String...) async throws {
            #expect(try await Process.git(arguments, cwd: repo).exitCode == 0)
        }
        func commit(_ contents: String) async throws {
            try contents.write(to: script, atomically: true, encoding: .utf8)
            try await git("commit", "-q", "-am", contents)
        }
        func sha(_ ref: String) async throws -> String {
            try await Process.git(["rev-parse", ref], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func mutate(_ change: HostWorktreeChange, on branch: String = "feature") async throws -> HostResponse {
            try await fixture.request(.mutateWorktree(worktree: ref, branch: branch, change: change))
        }
        try await git("branch", "-q", "feature")
        try await commit("main\n")
        let main = try await sha("main")
        try await git("checkout", "-q", "feature")
        try await fixture.host.worktrees.refresh(projectID: fixture.projectID, caller: .app)

        #expect(try await mutate(.merge(branch: "feature"))
            == .failure(error: .failed(message: "A worktree can't merge or rebase onto its own branch.")))
        for (change, name) in [(HostWorktreeChange.rebase(onto: "--abort"), "--abort"), (.merge(branch: "nope"), "nope")] {
            #expect(try await mutate(change) == .failure(error: .failed(message: "\(name) isn't a branch of this repository.")))
        }

        try "dirty\n".write(to: script, atomically: true, encoding: .utf8)
        let head = try await sha("HEAD")
        guard case .failure(.failed(let message)) = try await mutate(.merge(branch: "main")) else {
            Issue.record("a merge over a dirty file must be refused")
            return
        }
        #expect(!message.isEmpty)
        #expect(try await sha("HEAD") == head)

        try await git("checkout", "-q", "--", ".alas/scripts/hello.sh")
        try await commit("feature\n")
        #expect(try await mutate(.rebase(onto: "main")) == .done)
        guard case .rebase? = try await GitService().mergeState(worktreePath: repo) else {
            Issue.record("expected a rebase in progress")
            return
        }
        // Mid-rebase the host lists the worktree detached.
        try await fixture.host.worktrees.refresh(projectID: fixture.projectID, caller: .app)
        #expect(try await mutate(.merge(branch: "main"), on: "(detached)") == .failure(error: .failed(
            message: "A rebase, merge, cherry-pick or revert is in progress; finish or abort it first."
        )))

        #expect(try await mutate(.abortOperation(kind: .rebase), on: "(detached)") == .done)
        try await git("reset", "-q", "--hard", "HEAD~1")
        #expect(try await mutate(.merge(branch: "main")) == .done)
        #expect(try await Process.git(["merge-base", "--is-ancestor", main, "HEAD"], cwd: repo).exitCode == 0)
    }

    /// Only an object ID crosses to git, and only one of this repository's commits.
    @Test(arguments: [
        ("HEAD", HostError.invalidRequest(reason: "A commit is named by its SHA.")),
        ("--abort", .invalidRequest(reason: "A commit is named by its SHA.")),
        (String(repeating: "a", count: 40), .notFound(what: "commit \(String(repeating: "a", count: 40))")),
    ])
    func cherryPickAndRevertTakeOnlyThisRepositorysCommits(_ sha: String, _ error: HostError) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let head = try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout

        for change in [HostWorktreeChange.cherryPick(sha: sha), .revert(sha: sha)] {
            #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: change)) == .failure(error: error))
        }
        #expect(try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout == head)
        #expect(try await GitService().mergeState(worktreePath: repo) == nil)
    }

    enum DuringRebase: CaseIterable { case stage, commit, wrongKind, outsidePath }

    /// Only a way out of the rebase passes for the branch git left: anything
    /// else is refused as before, and the rebase stays.
    @Test(arguments: DuringRebase.allCases)
    func onlyTheWayOutPassesTheGateDuringARebase(_ change: DuringRebase) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.stopPullOnConflicts()
        let (sent, expected): (HostWorktreeChange, HostError) = switch change {
        case .stage: (.stage(paths: ["x"]), .failed(message: "The worktree changed since it was listed."))
        case .commit: (.commit(subject: "x", body: "", amend: true), .failed(message: "The worktree changed since it was listed."))
        case .wrongKind: (.continueOperation(kind: .cherryPick), .failed(message: "The operation on the host changed; refresh and try again."))
        case .outsidePath: (.useOurs(path: "../x"), .invalidRequest(reason: "The path ../x is outside the worktree."))
        }

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: sent)) == .failure(error: expected))
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/rebase-merge").path))
    }

    /// A Mac saves against the version it read: its bytes land as sent, with
    /// the file's mode, and a new file or folder only where nothing is.
    @Test func aMacSavesAHostFileAgainstTheVersionItRead() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let scripts = repo.appendingPathComponent(".alas/scripts")
        let hello = scripts.appendingPathComponent("hello.sh")
        try Data("old\r\n".utf8).write(to: hello)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hello.path)
        let path = ".alas/scripts/hello.sh"
        func write(_ path: String, _ text: String, expected: WorktreeFileVersion?) async throws -> HostResponse {
            try await fixture.request(.writeFile(worktree: ref, path: path, text: text, expected: expected))
        }
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }

        guard case .fileWritten(let written) = try await write(path, "new\r\n", expected: try await fixture.fileVersion(path, in: ref)) else {
            Issue.record("expected the save to land")
            return
        }
        #expect(written.contentHash == WorktreeFileVersion.contentHash(of: Data("new\r\n".utf8)))
        #expect(try Data(contentsOf: hello) == Data("new\r\n".utf8))
        #expect(try mode(hello) == 0o755)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scripts.path).allSatisfy { !$0.hasPrefix(".hello.sh.alas-") })
        guard case .fileWritten = try await write(path, "newer\n", expected: written) else {
            Issue.record("expected a save against the version written to land")
            return
        }

        let created = repo.appendingPathComponent("new.txt")
        guard case .fileWritten = try await write("new.txt", "", expected: nil) else {
            Issue.record("expected the file created")
            return
        }
        #expect(try Data(contentsOf: created).isEmpty)
        #expect(try mode(created) == 0o644)
        guard case .failure(.fileChanged(let existing?)) = try await write("new.txt", "", expected: nil) else {
            Issue.record("expected a second create refused")
            return
        }
        #expect(existing.contentHash == WorktreeFileVersion.contentHash(of: Data()))
        // A file that appears after the probe is not replaced by a create either.
        await #expect(throws: POSIXError(.EEXIST)) {
            let (folder, name) = try AlasCoreContext.writableFolder("new.txt", in: repo)
            return try await RemoteWorktreeFileAccess.replaceAtomically(name, in: folder, with: Data("x".utf8), creating: true)
        }
        #expect(try Data(contentsOf: created).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: repo.path).allSatisfy { !$0.hasPrefix(".new.txt.alas-") })

        #expect(try await fixture.request(.createFolder(worktree: ref, path: "docs")) == .done)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("docs").path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(try await fixture.request(.createFolder(worktree: ref, path: "docs"))
            == .failure(error: .failed(message: "docs already exists on the host.")))
        #expect(try await fixture.request(.createFolder(worktree: ref, path: "new.txt"))
            == .failure(error: .failed(message: "new.txt already exists on the host.")))
        #expect(try await write("gone/x.txt", "", expected: nil)
            == .failure(error: .failed(message: "The folder holding gone/x.txt is no longer on the host.")))

        // Rename File moves a file, never over one that is there, and only where the host edits files.
        #expect(try await fixture.request(.moveFile(worktree: ref, path: "new.txt", destination: "docs/moved.txt")) == .done)
        #expect(!FileManager.default.fileExists(atPath: created.path))
        #expect(try Data(contentsOf: repo.appendingPathComponent("docs/moved.txt")).isEmpty)
        #expect(try await fixture.request(.moveFile(worktree: ref, path: path, destination: "docs/moved.txt"))
            == .failure(error: .failed(message: "docs/moved.txt already exists on the host.")))
        #expect(try Data(contentsOf: hello) == Data("newer\n".utf8))
        #expect(try await fixture.request(.moveFile(worktree: ref, path: "docs/moved.txt", destination: "../out.txt"))
            == .failure(error: .invalidRequest(reason: "The host does not edit ../out.txt.")))
    }

    enum OutsideChange: CaseIterable { case edited, deleted, touched }

    /// The bytes decide a conflict: a save over a file edited or deleted since
    /// it was read is refused and leaves it be; one only touched lands.
    @Test(arguments: OutsideChange.allCases)
    func aSaveIsCheckedAgainstTheFilesContentNotItsTimestamp(_ change: OutsideChange) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let notes = repo.appendingPathComponent("notes.txt")
        try Data("a\n".utf8).write(to: notes)
        let read = try await fixture.fileVersion("notes.txt", in: ref)
        switch change {
        case .edited: try Data("theirs\n".utf8).write(to: notes)
        case .deleted: try FileManager.default.removeItem(at: notes)
        case .touched:
            try FileManager.default.setAttributes([.modificationDate: read.modified.addingTimeInterval(60)], ofItemAtPath: notes.path)
        }

        let response = try await fixture.request(.writeFile(worktree: ref, path: "notes.txt", text: "mine\n", expected: read))
        let onDisk = (try? Data(contentsOf: notes)).map { String(decoding: $0, as: UTF8.self) }
        switch change {
        case .edited:
            guard case .failure(.fileChanged(let current?)) = response else {
                Issue.record("expected the save refused, got \(response)")
                return
            }
            #expect(current.contentHash == WorktreeFileVersion.contentHash(of: Data("theirs\n".utf8)))
            #expect(onDisk == "theirs\n")
        case .deleted:
            #expect(response == .failure(error: .fileChanged(current: nil)))
            #expect(onDisk == nil)
        case .touched:
            guard case .fileWritten = response else {
                Issue.record("expected the save to land, got \(response)")
                return
            }
            #expect(onDisk == "mine\n")
        }
    }

    enum UnwritablePath: CaseIterable {
        case parentDirectory, absolute, nul, dotGit, dotGitCase, symlinkFinal, symlinkParentOutside, symlinkParentInside, directory, ignored,
            colonPrefixed, nestedWorktree, parentSwappedAfterTheCheck
    }

    /// Paths come from the client: a save lands only on a regular file inside
    /// the worktree, reached through no symlink, never in `.git` or on a file
    /// git ignores, and touches nothing it refuses.
    @Test(arguments: UnwritablePath.allCases)
    func fileWritesStayOnRegularFilesInsideTheWorktree(_ shape: UnwritablePath) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let outside = fixture.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let inside = outside.appendingPathComponent("inside.txt")
        try Data("keep\n".utf8).write(to: inside)
        let config = repo.appendingPathComponent(".git/config")
        let hello = repo.appendingPathComponent(".alas/scripts/hello.sh")
        let (configBytes, helloBytes) = (try Data(contentsOf: config), try Data(contentsOf: hello))
        let path: String
        switch shape {
        case .parentDirectory: path = "../outside/inside.txt"
        case .absolute: path = inside.path
        case .nul: path = "notes\0.txt"
        case .dotGit: path = ".git/config"
        case .dotGitCase: path = ".GIT/config"
        case .symlinkFinal:
            path = "alias.txt"
            try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent(path), withDestinationURL: inside)
        case .symlinkParentOutside:
            path = "out/inside.txt"
            try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("out"), withDestinationURL: outside)
        case .symlinkParentInside:
            path = "scripts/hello.sh"
            try FileManager.default.createSymbolicLink(
                at: repo.appendingPathComponent("scripts"), withDestinationURL: repo.appendingPathComponent(".alas/scripts")
            )
        case .directory: path = ".alas"
        case .ignored:
            path = "debug.log"
            try Data("*.log\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
            try Data("a\n".utf8).write(to: repo.appendingPathComponent(path))
        case .colonPrefixed:
            // Pathspec magic would check `x.env` at the top instead.
            path = ":/x.env"
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(":"), withIntermediateDirectories: true)
            try Data(":/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
            try Data("a\n".utf8).write(to: repo.appendingPathComponent(path))
        case .nestedWorktree:
            // Its own gate guards it, not this one's.
            path = "nested/wt/a.txt"
            #expect(try await Process.git(["worktree", "add", "-q", "-b", "nested", "nested/wt"], cwd: repo).exitCode == 0)
        case .parentSwappedAfterTheCheck:
            path = "dir/new.txt"
            let dir = repo.appendingPathComponent("dir")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            fixture.core.beforeFileChange = {
                try? FileManager.default.removeItem(at: dir)
                try FileManager.default.createSymbolicLink(at: dir, withDestinationURL: outside)
            }
        }

        let response = try await fixture.request(.writeFile(worktree: ref, path: path, text: "x", expected: nil))
        #expect(response == .failure(error: .invalidRequest(reason: "The host does not edit \(path).")))
        #expect(try Data(contentsOf: inside) == Data("keep\n".utf8))
        #expect(try Data(contentsOf: config) == configBytes)
        #expect(try Data(contentsOf: hello) == helloBytes)
        if shape == .ignored || shape == .colonPrefixed {
            #expect(try Data(contentsOf: repo.appendingPathComponent(path)) == Data("a\n".utf8))
        }
        if shape == .nestedWorktree {
            #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent(path).path))
        }
        if shape == .parentSwappedAfterTheCheck {
            // Real again for the check, swapped again before the folder is made.
            let dir = repo.appendingPathComponent("dir")
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            #expect(try await fixture.request(.createFolder(worktree: ref, path: "dir/made"))
                == .failure(error: .invalidRequest(reason: "The host does not edit dir/made.")))
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["inside.txt"])
        }
        // A read never hands out a version a save would refuse.
        if shape == .nestedWorktree { try Data("a\n".utf8).write(to: repo.appendingPathComponent(path)) }
        let read = try await fixture.request(.readWorktree(worktree: ref, read: .file(path: path)))
        switch shape {
        case .nestedWorktree:
            guard case .worktreeRead(.fileContents(_, _, _, _, .none)) = read else {
                Issue.record("expected the content without a version, got \(read)")
                return
            }
        case .ignored:
            guard case .worktreeRead(.fileUnavailable(_, _, .pathRejected, _, _)) = read else {
                Issue.record("expected the read refused, got \(read)")
                return
            }
        default:
            if case .worktreeRead(.fileContents(_, _, _, _, .some)) = read { Issue.record("expected no version, got \(read)") }
        }
    }

    /// A folder has no ignore rules, and its tree lists every file: what a
    /// Mac can read there it can save, unless reached through a symlink. In a git project the same file is
    /// refused (`fileWritesStayOnRegularFilesInsideTheWorktree`).
    @Test func ignoredFilesAreEditedInFolderProjects() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let root = fixture.root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = try await fixture.host.projects.add(path: root, displayName: "plain", icon: .default(), kind: .folder, caller: .app).id
        let worktree = try #require(fixture.core.projects.worktrees(projectId: id).first)
        let ref = WorktreeRef(projectID: id, path: worktree.path.path)
        try Data("*.log\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        let log = root.appendingPathComponent("debug.log")
        try Data("a\n".utf8).write(to: log)

        let version = try await fixture.fileVersion("debug.log", in: ref)
        guard case .fileWritten = try await fixture.request(.writeFile(worktree: ref, path: "debug.log", text: "b\n", expected: version)) else {
            Issue.record("expected the ignored file saved in a folder")
            return
        }
        #expect(try Data(contentsOf: log) == Data("b\n".utf8))

        // Read through a symlinked folder, but not saved there, so it carries no version.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("real"), withIntermediateDirectories: true)
        try Data("a\n".utf8).write(to: root.appendingPathComponent("real/a.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("real"))
        let read = try await fixture.request(.readWorktree(worktree: ref, read: .file(path: "alias/a.txt")))
        guard case .worktreeRead(.fileContents(_, _, "a\n", _, .none)) = read else {
            Issue.record("expected the content without a version, got \(read)")
            return
        }
    }

    enum WriteGate: CaseIterable { case restoreHold, pendingRecovery, overCap, appHost }

    /// A save waits for nothing: refused while a restore holds the worktree or
    /// waits to finish, past the read cap, and on a host that edits no files.
    @Test(arguments: WriteGate.allCases)
    func fileWritesAreRefusedWhileTheWorktreeIsHeld(_ gate: WriteGate) async throws {
        let environment: RecordingRunEnvironment? = switch gate {
        case .pendingRecovery: RecordingRunEnvironment(servesWorktreeGit: true, blocksForCheckpoint: true)
        case .appHost: RecordingRunEnvironment()
        case .restoreHold, .overCap: nil
        }
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let notes = repo.appendingPathComponent("notes.txt")
        try Data("a\n".utf8).write(to: notes)
        let read = try await fixture.fileVersion("notes.txt", in: ref)
        var text = "b\n"
        let expected: HostError
        switch gate {
        case .restoreHold:
            let id = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first).id
            fixture.core.checkpointRestoreHolds[UUID()] = [SessionOwnerID.worktree(id).storageKey]
            expected = .failed(message: "A checkpoint restore is running on the host; save again once it finishes.")
        case .pendingRecovery:
            expected = .failed(message: "A checkpoint restore was interrupted on the host; recover it from Checkpoints first.")
        case .overCap:
            text = String(repeating: "a", count: RemoteWorktreeFileAccess.maxFileBytes + 1)
            expected = .invalidRequest(reason: "The host edits files up to 512 KB.")
        case .appHost:
            expected = .invalidRequest(reason: "This host does not serve file editing.")
        }

        #expect(try await fixture.request(.writeFile(worktree: ref, path: "notes.txt", text: text, expected: read)) == .failure(error: expected))
        #expect(try Data(contentsOf: notes) == Data("a\n".utf8))
    }

    /// A save needs no branch: mid-rebase, with git detached and the listing
    /// still on the branch, a conflicted file is resolved by hand.
    @Test func aFileIsSavedMidRebaseWhileTheListingLags() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.stopPullOnConflicts()
        let path = ".alas/scripts/hello.sh"
        let read = try await fixture.fileVersion(path, in: ref)

        guard case .fileWritten = try await fixture.request(.writeFile(worktree: ref, path: path, text: "resolved\n", expected: read)) else {
            Issue.record("expected the save to land")
            return
        }
        #expect(try Data(contentsOf: repo.appendingPathComponent(path)) == Data("resolved\n".utf8))
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/rebase-merge").path))
    }

    /// A Mac hears when a file it follows changes, however it is saved, and
    /// only while it follows it; a Mac that does not follow it hears nothing.
    @Test func aFollowedFileChangeReachesOnlyTheMacsFollowingIt() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let notes = repo.appendingPathComponent("notes.txt")
        try "a\n".write(to: notes, atomically: true, encoding: .utf8)
        let a = try await fixture.fileFollower()
        let b = try await fixture.fileFollower()
        defer {
            a.connection.close()
            b.connection.close()
        }
        #expect(await a.request(.followFile(worktree: ref, path: "../notes.txt"))
            == .failure(error: .invalidRequest(reason: "The host does not edit ../notes.txt.")))
        #expect(await a.request(.followFile(worktree: ref, path: "notes.txt")) == .done)
        let hashes = ["b\n", "c\n"].map { WorktreeFileVersion.contentHash(of: Data($0.utf8)) }

        try "b\n".write(to: notes, atomically: true, encoding: .utf8)
        try await a.client.waitFor(within: .seconds(60)) { Self.notesVersions($0).last??.contentHash == hashes[0] }
        // A rename save swaps the file for a new one, which is watched too.
        try "c\n".write(to: notes, atomically: true, encoding: .utf8)
        try await a.client.waitFor(within: .seconds(60)) { Self.notesVersions($0).last??.contentHash == hashes[1] }
        try FileManager.default.removeItem(at: notes)
        try await a.client.waitFor(within: .seconds(60)) { Self.notesVersions($0).last == .some(nil) }

        #expect(await a.request(.unfollowFile(worktree: ref, path: "notes.txt")) == .done)
        try "d\n".write(to: notes, atomically: true, encoding: .utf8)
        // A later event both Macs get proves each had its chance.
        fixture.core.projects.setOperationState(for: worktree, state: .archiving(projectId: fixture.projectID))
        for mac in [a, b] {
            try await mac.client.waitFor { Self.events($0).contains { if case .worktreeChanged = $0 { true } else { false } } }
        }
        #expect(Self.notesVersions(a.client.messages).map { $0?.contentHash } == hashes + [nil])
        #expect(Self.notesVersions(b.client.messages).isEmpty)
        let batch = try #require(a.client.messages.first { !Self.notesVersions([$0]).isEmpty })
        #expect(try JSONDecoder().decode(HostServerMessage.self, from: JSONEncoder().encode(batch)) == batch)
    }

    /// One Mac going away leaves the file watched for the others, through
    /// its folder being removed and made again; the last one to let go ends
    /// the watch.
    @Test func aFileStaysWatchedWhileAnyMacFollowsIt() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let docs = repo.appendingPathComponent("docs")
        let notes = docs.appendingPathComponent("notes.txt")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "a\n".write(to: notes, atomically: true, encoding: .utf8)
        let a = try await fixture.fileFollower()
        let b = try await fixture.fileFollower()
        defer { b.connection.close() }
        for mac in [a, b] {
            #expect(await mac.request(.followFile(worktree: ref, path: "docs/notes.txt")) == .done)
        }
        a.connection.close()

        let hashes = ["b\n", "c\n"].map { WorktreeFileVersion.contentHash(of: Data($0.utf8)) }
        try "b\n".write(to: notes, atomically: true, encoding: .utf8)
        try await b.client.waitFor(within: .seconds(60)) { Self.notesVersions($0, "docs/notes.txt").last??.contentHash == hashes[0] }
        // As a branch switch does.
        try FileManager.default.removeItem(at: docs)
        try await b.client.waitFor(within: .seconds(60)) { Self.notesVersions($0, "docs/notes.txt").last == .some(nil) }
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "c\n".write(to: notes, atomically: true, encoding: .utf8)
        try await b.client.waitFor(within: .seconds(60)) { Self.notesVersions($0, "docs/notes.txt").last??.contentHash == hashes[1] }
        #expect(await b.request(.unfollowFile(worktree: ref, path: "docs/notes.txt")) == .done)
        #expect(fixture.host.eventSource?.fileWatcher.watches.isEmpty == true)
    }

    private static func events(_ messages: [HostServerMessage]) -> [HostEvent] {
        messages.flatMap { message -> [HostEvent] in
            guard case .events(let batch, _) = message else { return [] }
            return batch
        }
    }

    /// The versions `fileChanged` sent for `path`, in order.
    private static func notesVersions(_ messages: [HostServerMessage], _ path: String = "notes.txt") -> [WorktreeFileVersion?] {
        var versions: [WorktreeFileVersion?] = []
        for case .fileChanged(_, path, let version) in events(messages) {
            versions.append(version)
        }
        return versions
    }

    /// A branch with no upstream is pushed as the review pill pushes it,
    /// setting the upstream it then tracks, which its upstream status reads.
    @Test func pushPublishesTheBranchAndTracksIt() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let origin = fixture.root.appendingPathComponent("origin.git")
        #expect(try await Process.git(["init", "-q", "--bare", origin.path]).exitCode == 0)
        #expect(try await Process.git(["remote", "add", "origin", origin.path], cwd: repo).exitCode == 0)
        #expect(try await fixture.request(.upstreamStatus(worktree: ref)) == .upstreamStatus(status: nil))

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .push(forceWithLease: false))) == .done)
        #expect(try await Process.git(["rev-parse", "main"], cwd: origin).stdout
            == Process.git(["rev-parse", "HEAD"], cwd: repo).stdout)
        #expect(try await Process.git(["rev-parse", "--abbrev-ref", "@{u}"], cwd: repo).stdout == "origin/main\n")
        #expect(try await Process.git(["commit", "-q", "--allow-empty", "-m", "Local"], cwd: repo).exitCode == 0)
        #expect(try await fixture.request(.upstreamStatus(worktree: ref))
            == .upstreamStatus(status: HostUpstreamStatus(ref: "origin/main", ahead: 1, behind: 0)))
    }

    @Test func aMacStashesAndPopsAHostWorktreesChanges() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        #expect(try await fixture.request(.mutateWorktree(
            worktree: ref, branch: "main", change: .stash(message: "wip", includeUntracked: true)
        )) == .done)
        let status = try await Process.git(["status", "--porcelain"], cwd: repo).stdout
        #expect(status == "")
        guard case .stashes(let stashes) = try await fixture.request(.listStashes(worktree: ref)) else {
            Issue.record("expected stashes")
            return
        }
        #expect(stashes.map(\.subject) == ["On main: wip"])
        let stash = HostStashRef(try #require(stashes.first))
        guard case .stashFiles(let files) = try await fixture.request(.stashFiles(worktree: ref, stash: stash)) else {
            Issue.record("expected stash files")
            return
        }
        #expect(files.map(\.path) == ["new.txt"])
        #expect(files.first?.isUntracked == true)
        guard case .diff(let diff) = try await fixture.request(.stashDiff(worktree: ref, stash: stash, path: "new.txt")) else {
            Issue.record("expected a diff")
            return
        }
        #expect(diff.hunks.count == 1)
        // The host reads it bounded: past the cap, git's output is cut and reported.
        let listed = try #require(await GitService().stashes(worktreePath: repo).first)
        let file = try #require(await GitService().stashFiles(worktreePath: repo, stash: listed).first)
        #expect(try await GitService().stashDiff(worktreePath: repo, stash: listed, file: file, maxOutputBytes: 8).truncated)

        let popped = try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .popStash(stash)))
        #expect(popped == .done)
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("new.txt").path))
        #expect(try await fixture.request(.listStashes(worktree: ref)) == .stashes(stashes: []))
    }

    enum StaleStash: CaseIterable { case otherSHA, unlistedRef, optionRef, missingFile }

    /// The Mac names a stash by ref and SHA; the host acts only on the one
    /// `git stash list` still holds, and never hands git a ref it did not list.
    @Test(arguments: StaleStash.allCases)
    func stashActionsActOnlyOnTheStashTheMacSaw(_ stale: StaleStash) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        #expect(try await Process.git(["stash", "push", "-q", "--include-untracked"], cwd: repo).exitCode == 0)
        let list = try await Process.git(["stash", "list", "--format=%gd %H"], cwd: repo).stdout
        let listed = list.split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let stash = HostStashRef(ref: listed[0], sha: listed[1])

        switch stale {
        case .missingFile:
            #expect(try await fixture.request(.stashDiff(worktree: ref, stash: stash, path: "nope.txt"))
                == .failure(error: .invalidRequest(reason: "The stash has no file nope.txt.")))
        case .otherSHA, .unlistedRef, .optionRef:
            let head = try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let seen = switch stale {
            case .otherSHA: HostStashRef(ref: stash.ref, sha: head)
            case .unlistedRef: HostStashRef(ref: "stash@{3}", sha: stash.sha)
            default: HostStashRef(ref: "--index", sha: stash.sha)
            }
            let changed = HostResponse.failure(error: .failed(message: "This stash changed since it was listed. Refresh and try again."))
            for change in [HostWorktreeChange.dropStash(seen), .applyStash(seen), .popStash(seen)] {
                #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: change)) == changed)
            }
            #expect(try await fixture.request(.stashFiles(worktree: ref, stash: seen)) == changed)
        }
        #expect(try await Process.git(["stash", "list", "--format=%gd %H"], cwd: repo).stdout == list)
    }

    /// As locally, a conflicting pop keeps the stash and leaves the conflict
    /// in the worktree to resolve.
    @Test func aConflictingStashPopKeepsTheStashAndShowsTheConflict() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let script = repo.appendingPathComponent(".alas/scripts/hello.sh")
        try "stashed\n".write(to: script, atomically: true, encoding: .utf8)
        #expect(try await Process.git(["stash", "push", "-q"], cwd: repo).exitCode == 0)
        try "committed\n".write(to: script, atomically: true, encoding: .utf8)
        #expect(try await Process.git(["commit", "-q", "-am", "Conflict"], cwd: repo).exitCode == 0)
        guard case .stashes(let stashes) = try await fixture.request(.listStashes(worktree: ref)) else {
            Issue.record("expected stashes")
            return
        }
        let stash = HostStashRef(try #require(stashes.first))

        guard case .failure(.failed(let message)) = try await fixture.request(
            .mutateWorktree(worktree: ref, branch: "main", change: .popStash(stash))
        ) else {
            Issue.record("expected the pop to fail")
            return
        }
        #expect(message.contains("CONFLICT"))
        guard case .stashes(let after) = try await fixture.request(.listStashes(worktree: ref)) else {
            Issue.record("expected stashes")
            return
        }
        #expect(after.map(HostStashRef.init) == [stash])
        guard case .worktreeRead(.changeList(_, _, _, let files, let staged, let unstaged, _, _, _, _, _, _)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .changes(comparisonMode: nil)))
        else {
            Issue.record("expected the changes")
            return
        }
        #expect((files + staged + unstaged).contains { $0.path == ".alas/scripts/hello.sh" && $0.conflict != nil })

        // No operation is in progress, yet the conflict is the Mac's to resolve.
        #expect(try await fixture.request(.mutateWorktree(
            worktree: ref, branch: "main", change: .useTheirs(path: ".alas/scripts/hello.sh")
        )) == .done)
        #expect(try String(contentsOf: script, encoding: .utf8) == "stashed\n")
        #expect(try await Process.git(["diff", "--name-only", "--diff-filter=U"], cwd: repo).stdout == "")
    }

    @Test func aMacCreatesInspectsAndDeletesAHostCheckpoint() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let file = repo.appendingPathComponent("a.txt")
        try "one\n".write(to: file, atomically: true, encoding: .utf8)

        let manifest = try await fixture.checkpoint("  Before  ", in: ref)
        #expect(manifest.label == "Before")
        guard case .checkpoints(let catalog, _) = try await fixture.request(.listCheckpoints(worktree: ref)) else {
            Issue.record("expected checkpoints")
            return
        }
        #expect(catalog.summaries.map(\.label) == ["Before"])
        try "two\n".write(to: file, atomically: true, encoding: .utf8)
        guard case .diff(let diff) = try await fixture.request(.checkpointDiff(worktree: ref, id: manifest.id, path: "a.txt")) else {
            Issue.record("expected a diff")
            return
        }
        #expect(diff.hunks.count == 1)

        #expect(try await fixture.request(.mutateWorktree(
            worktree: ref, branch: "main", change: .deleteCheckpoint(id: manifest.id)
        )) == .done)
        guard case .checkpoints(let after, _) = try await fixture.request(.listCheckpoints(worktree: ref)) else {
            Issue.record("expected checkpoints")
            return
        }
        #expect(after.summaries.isEmpty)
        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .createCheckpoint(label: " ")))
            == .failure(error: .invalidRequest(reason: "A checkpoint needs a name.")))
    }

    @Test func aCheckpointRestoreWaitsForTheWorktreesSessions() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let file = repo.appendingPathComponent("a.txt")
        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        let manifest = try await fixture.checkpoint("Before", in: ref)
        try "two\n".write(to: file, atomically: true, encoding: .utf8)
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let session = try await fixture.host.sessions.create(.worktree(ref), agentID: "gemini", caller: .app)
        let core = fixture.core
        try await eventually { @MainActor in core.sessionManagers[.worktree(worktree.id)]?.runners.isEmpty == false }

        let busy = try await fixture.restorePreview(manifest.id, in: ref)
        #expect(busy.blocker == .activeSession)
        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .restoreCheckpoint(
            id: manifest.id, groupIDs: busy.selectedGroupIDs, fingerprint: busy.currentFingerprint
        ))) == .failure(error: .failed(message: "Stop active terminal and agent sessions before restoring.")))
        #expect(try String(contentsOf: file, encoding: .utf8) == "two\n")

        try await fixture.host.sessions.archive(session.id, caller: .app)
        try await eventually { @MainActor in core.sessionManagers[.worktree(worktree.id)]?.runners.isEmpty != false }
        // Resolve all with agent's agent writes until it exits, as a session's does.
        let resolving = Task<String, Error> { try await Task.sleep(for: .seconds(3600))
        return "" }
        core.bulkConflictResolves[worktree.id] = resolving
        #expect(try await fixture.restorePreview(manifest.id, in: ref).blocker == .otherGitMutation)
        resolving.cancel()
        core.bulkConflictResolves[worktree.id] = nil
        let preview = try await fixture.restorePreview(manifest.id, in: ref)
        #expect(preview.blocker == nil)
        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .restoreCheckpoint(
            id: manifest.id, groupIDs: preview.selectedGroupIDs, fingerprint: "stale"
        ))) == .failure(error: .failed(message: "Refresh the restore preview before trying again.")))
        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .restoreCheckpoint(
            id: manifest.id, groupIDs: preview.selectedGroupIDs, fingerprint: preview.currentFingerprint
        ))) == .done)
        #expect(try String(contentsOf: file, encoding: .utf8) == "one\n")
        guard case .checkpoints(let catalog, _) = try await fixture.request(.listCheckpoints(worktree: ref)) else {
            Issue.record("expected checkpoints")
            return
        }
        #expect(catalog.summaries.contains { $0.kind == .recovery && $0.label == "Before checkpoint restore" })
    }

    /// A restore that died midway, its rollback too, blocks git and saves on
    /// the host until a Mac recovers it, back to the state before the restore.
    @Test(arguments: [
        CheckpointRestoreFaultPoint.afterFileMove(path: "a.txt"), .beforeIndexInstall, .afterIndexInstall,
    ])
    func aMacRecoversAnInterruptedHostRestore(at fault: CheckpointRestoreFaultPoint) async throws {
        let interrupting = Mutex(true)
        let fixture = try await RepoFixture(restoreFaults: CheckpointRestoreFaultInjector { point in
            guard interrupting.withLock({ $0 }) else { return }
            if point == fault { throw HostError.failed(message: "interrupted") }
            if case .duringRollback = point { throw HostError.failed(message: "interrupted") }
        })
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let files = ["a.txt", "b.txt"].map { repo.appendingPathComponent($0) }
        for file in files { try "one\n".write(to: file, atomically: true, encoding: .utf8) }
        let manifest = try await fixture.checkpoint("Before", in: ref)
        for file in files { try "two\n".write(to: file, atomically: true, encoding: .utf8) }
        let preview = try await fixture.restorePreview(manifest.id, in: ref)
        guard case .failure = try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .restoreCheckpoint(
            id: manifest.id, groupIDs: preview.selectedGroupIDs, fingerprint: preview.currentFingerprint
        ))) else {
            Issue.record("expected the restore to fail")
            return
        }
        interrupting.withLock { $0 = false }
        let journals = try FileManager.default.subpathsOfDirectory(atPath: fixture.root.appendingPathComponent("checkpoints").path)
            .filter { $0.contains("journals/") && $0.hasSuffix(".json") }
        #expect(journals.count == 1)
        let stage = HostRequest.mutateWorktree(worktree: ref, branch: "main", change: .stage(paths: ["a.txt"]))
        let interruptedMessage = "A checkpoint restore was interrupted on the host; recover it from Checkpoints first."

        guard case .checkpoints(_, let interrupted) = try await fixture.request(.listCheckpoints(worktree: ref)) else {
            Issue.record("expected checkpoints")
            return
        }
        #expect(interrupted == true)
        #expect(try await fixture.request(stage) == .failure(error: .failed(message: interruptedMessage)))
        #expect(try await fixture.request(.writeFile(worktree: ref, path: "a.txt", text: "three\n", expected: nil))
            == .failure(error: .failed(message: interruptedMessage)))

        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .recoverCheckpointRestore)) == .done)
        for file in files { #expect(try String(contentsOf: file, encoding: .utf8) == "two\n") }
        let checkpoints = fixture.root.appendingPathComponent("checkpoints")
        for journal in journals {
            #expect(!FileManager.default.fileExists(atPath: checkpoints.appendingPathComponent(journal).path))
        }
        guard case .checkpoints(_, let after) = try await fixture.request(.listCheckpoints(worktree: ref)) else {
            Issue.record("expected checkpoints")
            return
        }
        #expect(after == false)
        #expect(try await fixture.request(stage) == .done)
    }

    /// A restore keeps new sessions out of its worktree from the moment it
    /// counts the writers until it ends, so none starts after the count.
    @Test func aRestoreHoldsNewSessionsOffItsWorktreeUntilItEnds() async throws {
        let pause = CheckpointGitPause()
        let fixture = try await RepoFixture(checkpointGit: PausingCheckpointGit(pause: pause))
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let manifest = try await fixture.checkpoint("Before", in: ref)
        try "two\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let preview = try await fixture.restorePreview(manifest.id, in: ref)

        pause.armed = true
        let restore = Task { @MainActor in
            try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .restoreCheckpoint(
                id: manifest.id, groupIDs: preview.selectedGroupIDs, fingerprint: preview.currentFingerprint
            )))
        }
        try await eventually { await pause.isHolding }
        await #expect(throws: SessionRefusal.ownerUnavailable(reason: SessionsAPI.checkpointRestoreReason)) {
            try await fixture.host.sessions.create(.worktree(ref), agentID: "gemini", caller: .app)
        }

        pause.release()
        #expect(try await restore.value == .done)
        _ = try await fixture.host.sessions.create(.worktree(ref), agentID: "gemini", caller: .app)
    }

    enum RestoreWriter: CaseIterable {
        case worktreeSession, memberCheckoutSession, otherCheckoutSession, checkoutSessionWithUnreadableState, run, console
    }

    /// A restore counts the writers of the worktree and of each Workspace
    /// checkout that has it as a member, as the app does; another checkout's
    /// session does not hold it back, and unreadable Workspace state counts them all.
    @Test(arguments: RestoreWriter.allCases)
    func checkpointRestoreCountsTheWorktreesWriters(_ writer: RestoreWriter) {
        let worktree = Worktree(
            id: "wt", projectId: "p", name: "wt", branch: "b",
            path: URL(fileURLWithPath: "/srv/repo/wt"), status: .clean, lastActivity: .distantPast
        )
        func checkout(memberPath: String) -> WorkspaceCheckout {
            WorkspaceCheckout(
                workspaceID: UUID(), fallbackWorkspaceName: "w", executionLocation: .local, branch: "b", rootPath: "/srv/w",
                members: [WorkspaceCheckoutMember(
                    workspaceMemberID: UUID(), projectID: "p", fallbackProjectName: "repo",
                    fallbackRepositoryRoot: "/srv/repo", worktreePath: memberPath
                )]
            )
        }
        let member = checkout(memberPath: "/srv/repo/wt")
        let other = checkout(memberPath: "/srv/repo/other")
        let memberOwner = SessionOwnerID.workspaceCheckout(member.id, .local)
        let otherOwner = SessionOwnerID.workspaceCheckout(other.id, .local)
        let sessions: [SessionOwnerID: Int] = switch writer {
        case .worktreeSession: [.worktree("wt"): 1, .worktree("elsewhere"): 1]
        case .memberCheckoutSession, .checkoutSessionWithUnreadableState: [memberOwner: 2]
        case .otherCheckoutSession: [otherOwner: 1]
        case .run, .console: [:]
        }
        let counts = AlasCoreContext.checkpointWriterCounts(
            for: worktree, checkouts: writer == .checkoutSessionWithUnreadableState ? nil : [member, other],
            sessions: sessions, runOwnerKeys: writer == .run ? ["wt", "elsewhere"] : ["elsewhere"],
            hasConsoles: { writer == .console && $0.contains("wt") }
        )
        let expected: (sessions: Int, terminals: Int) = switch writer {
        case .worktreeSession: (1, 0)
        case .memberCheckoutSession, .checkoutSessionWithUnreadableState: (2, 0)
        case .otherCheckoutSession: (0, 0)
        case .run, .console: (0, 1)
        }
        #expect(counts == expected)
    }

    /// As the app does, the host checkpoints a worktree before each prompt and
    /// the user row carries its id; a failed capture still sends the prompt.
    @Test(arguments: [false, true])
    func aHostPromptTakesAnAutomaticCheckpointFirst(captureFails: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let sessions = fixture.host.sessions
        let session = try await sessions.create(.worktree(ref), agentID: "gemini", caller: .app)
        let id = session.id
        try await eventually { await sessions.list().first { $0.id == id }?.isWriter == true }
        if captureFails {
            // A file where the checkpoint store's directory belongs, once the session is past the recovery gate.
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("checkpoints"))
            try Data().write(to: fixture.root.appendingPathComponent("checkpoints"))
        }
        try await sessions.send(id, prompt: "fix it", caller: .app)

        let agent = fixture.agent
        // The prompt waits for the capture: two full snapshots, about two dozen git processes in turn,
        // which take well over the default 10 s on a loaded 3-vCPU runner.
        try await eventually(within: .seconds(60)) { agent.sent.contains { $0.method == "session/prompt" } }
        let manager = try #require(fixture.core.sessionManagers[.worktree(worktree.id)])
        let user = try #require(manager.liveSession(for: id)?.transcript.messages.first {
            if case .user = $0 { return true }
            return false
        })
        guard case .user(_, _, _, let attachments, _, _) = user else {
            Issue.record("expected a user row")
            return
        }
        let carried = attachments.compactMap(\.checkpointID)
        #expect(RemoteSessionGateway.toWire(user, index: 0).checkpointId == carried.first?.uuidString)
        if captureFails {
            #expect(carried.isEmpty)
            return
        }
        let target = try #require(fixture.core.checkpointTarget(for: worktree))
        let automatic = try await fixture.core.checkpoints.summaries(target: target).summaries.filter { $0.kind == .automatic }
        #expect(automatic.map(\.label) == ["Before: fix it"])
        #expect(carried == automatic.map(\.id))
    }

    /// A Mac names only checkpoints of the worktree it asks about, and paths inside it.
    @Test func checkpointRequestsNameOnlyThisWorktreesCheckpoints() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let mine = try await fixture.checkpoint("Mine", in: ref)
        let otherRepo = fixture.root.appendingPathComponent("other")
        try await GitTemplate.repository(at: otherRepo)
        try "one\n".write(to: otherRepo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let otherID = try await fixture.host.projects.add(path: otherRepo, displayName: "other", icon: .default(), caller: .app).id
        let otherWorktree = try #require(fixture.core.projects.worktrees(projectId: otherID).first)
        let otherRef = WorktreeRef(projectID: otherID, path: otherWorktree.path.path)
        let other = try await fixture.checkpoint("Other", in: otherRef)

        let unknown = HostResponse.failure(error: .notFound(what: "checkpoint \(other.id)"))
        #expect(try await fixture.request(.checkpointManifest(worktree: ref, id: other.id)) == unknown)
        #expect(try await fixture.request(.checkpointDiff(worktree: ref, id: other.id, path: "a.txt")) == unknown)
        #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .deleteCheckpoint(id: other.id)))
            == unknown)
        guard case .checkpoints(let catalog, _) = try await fixture.request(.listCheckpoints(worktree: otherRef)) else {
            Issue.record("expected checkpoints")
            return
        }
        #expect(catalog.summaries.map(\.id) == [other.id])
        #expect(try await fixture.request(.checkpointDiff(worktree: ref, id: mine.id, path: "../x"))
            == .failure(error: .invalidRequest(reason: "The path ../x is outside the worktree.")))
    }

    /// A repository re-created at a listed path takes checkpoints without a
    /// host restart: the host relists the project's worktrees for its new identity.
    @Test func aRepositoryRecreatedAtTheListedPathTakesCheckpoints() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await fixture.checkpoint("Old", in: ref)
        let listed = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)

        try FileManager.default.removeItem(at: repo)
        try await GitTemplate.repository(at: repo)
        #expect(await fixture.core.captureAutomaticCheckpoint(listed, prompt: "p", hasAttachments: false) != nil)
        guard case .checkpoints(let catalog, _) = try await fixture.request(.listCheckpoints(worktree: ref)) else {
            Issue.record("expected checkpoints")
            return
        }
        #expect(catalog.summaries.map(\.kind) == [.automatic])
        #expect(try await fixture.checkpoint("New", in: ref).label == "New")
    }

    @Test func aMacRewordsAHostCommit() async throws {
        let fixture = try await RepoFixture(aheadOfOrigin: true)
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let shas = fixture.aheadSHAs

        guard case .commitDetails(let details) = try await fixture.request(.commitDetails(worktree: ref, sha: shas[1])) else {
            Issue.record("expected the commit's details")
            return
        }
        #expect(details.info.rawSubject == "entry 2")
        guard case .commitEdited(let result) = try await fixture.request(.mutateWorktree(
            worktree: ref, branch: "main", change: .editCommit(sha: shas[1], edit: .message(subject: "Reworded", body: ""), comparisonMode: nil)
        )) else {
            Issue.record("expected the commit edited")
            return
        }
        #expect(result.currentSha != shas[1])
        #expect(try await Process.git(["log", "--format=%s", "origin/main..HEAD"], cwd: repo).stdout == "entry 3\nReworded\nentry 1\n")
    }

    /// The host drops the file, or the hunk at the index the Mac saw, and
    /// replays the commit above it.
    @Test(arguments: [true, false])
    func aMacDropsAFileOrAHunkFromAHostCommit(_ dropsHunk: Bool) async throws {
        let fixture = try await RepoFixture(aheadOfOrigin: true)
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let notes = repo.appendingPathComponent("notes.txt")
        let lines = (1...20).map { "line \($0)" }
        for (contents, subject) in [
            (lines, "Add notes"), (["first"] + lines.dropFirst().dropLast() + ["last"], "Edit notes"),
        ] {
            try (contents.joined(separator: "\n") + "\n").write(to: notes, atomically: true, encoding: .utf8)
            // Dropping notes.txt must leave the edit something to commit.
            try subject.write(to: repo.appendingPathComponent("other.txt"), atomically: true, encoding: .utf8)
            #expect(try await Process.git(["add", "notes.txt", "other.txt"], cwd: repo).exitCode == 0)
            #expect(try await Process.git(["commit", "-q", "-m", subject], cwd: repo).exitCode == 0)
        }
        let target = try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try await Process.git(["commit", "-q", "--allow-empty", "-m", "Above"], cwd: repo).exitCode == 0)
        let hunks = try await GitService().diff(worktreePath: repo, sha: target, file: "notes.txt").hunks
        try #require(hunks.count == 2)
        let edit: HostCommitEdit = dropsHunk ? .dropHunk(path: "notes.txt", index: 1, header: hunks[1].header) : .dropFile(path: "notes.txt")

        guard case .commitEdited = try await fixture.request(.mutateWorktree(
            worktree: ref, branch: "main", change: .editCommit(sha: target, edit: edit, comparisonMode: nil)
        )) else {
            Issue.record("expected the commit edited")
            return
        }
        let kept = dropsHunk ? ["first"] + lines.dropFirst() : lines
        #expect(try String(contentsOf: notes, encoding: .utf8) == kept.joined(separator: "\n") + "\n")
        #expect(try await Process.git(["log", "--format=%s", "-2"], cwd: repo).stdout == "Above\nEdit notes\n")
    }

    /// The host stages, unstages or discards only the hunk the Mac was shown,
    /// rebuilt from its own diff of that side.
    @Test func aMacStagesUnstagesAndDiscardsAHunk() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let notes = repo.appendingPathComponent("notes.txt")
        let lines = (1...20).map { "line \($0)" }
        try (lines.joined(separator: "\n") + "\n").write(to: notes, atomically: true, encoding: .utf8)
        for name in ["gone.txt", "removed.txt"] {
            try "gone\n".write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        #expect(try await Process.git(["add", "notes.txt", "gone.txt", "removed.txt"], cwd: repo).exitCode == 0)
        #expect(try await Process.git(["commit", "-q", "-m", "Add notes"], cwd: repo).exitCode == 0)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("gone.txt"))
        #expect(try await Process.git(["rm", "-q", "removed.txt"], cwd: repo).exitCode == 0)
        // One line over the cap: the Mac is sent it clamped.
        let longLine = String(repeating: "x", count: RemoteWorktreeFileAccess.maxDiffLineBytes + 1)
        try (longLine + "\n").write(to: repo.appendingPathComponent("long.txt"), atomically: true, encoding: .utf8)
        let edited = ["first"] + lines.dropFirst().dropLast() + ["last"]
        try (edited.joined(separator: "\n") + "\n").write(to: notes, atomically: true, encoding: .utf8)
        let script = repo.appendingPathComponent("new.sh")
        try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        func shown(_ path: String, _ stage: ChangeStage) async throws -> [RemoteDiffHunk] {
            guard case .worktreeRead(.fileDiffResult(_, _, _, let hunks, _, _)) = try await fixture.request(
                .readWorktree(worktree: ref, read: .fileDiff(path: path, stage: stage.rawValue, comparisonMode: nil))
            ) else { throw HostError.failed(message: "expected \(path)'s diff") }
            return hunks
        }
        func act(
            _ action: HostHunkAction, _ path: String, _ stage: ChangeStage, _ index: Int,
            header: String? = nil, linesHash: String? = nil
        ) async throws -> HostResponse {
            let hunks = try await shown(path, stage)
            let hunk = hunks[min(index, hunks.count - 1)]
            return try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .hunk(
                path: path, stage: stage, index: index, header: header ?? hunk.header,
                linesHash: linesHash ?? hunk.linesHash, action: action
            )))
        }
        let unstaged = try await shown("notes.txt", .unstaged)
        try #require(unstaged.count == 2)
        let stale = HostResponse.failure(error: .failed(message: "The file changed since it was shown. Refresh and try again."))

        #expect(try await act(.stage, "notes.txt", .unstaged, 1, linesHash: unstaged[0].linesHash) == stale)
        #expect(try await act(.stage, "notes.txt", .unstaged, 1, header: unstaged[0].header) == stale)
        #expect(try await act(.discard, "notes.txt", .unstaged, 2) == stale)
        guard case .failure(.invalidRequest) = try await act(.unstage, "notes.txt", .unstaged, 0) else {
            Issue.record("expected unstage of an unstaged hunk refused")
            return
        }
        #expect(try await shown("notes.txt", .unstaged) == unstaged)
        #expect(try await act(.discard, "new.sh", .unstaged, 0)
            == .failure(error: .failed(message: "Discard new.sh as a whole file instead.")))
        // A deletion is left to whole-file staging. Named by hand: the test's
        // temporary root resolves through a symlink, so its diff read rejects a missing path.
        for (path, stage, actions) in [
            ("gone.txt", ChangeStage.unstaged, [HostHunkAction.stage, .discard]), ("removed.txt", .staged, [.unstage]),
        ] {
            let deletion = try #require(await GitService().diff(worktreePath: repo, file: path, staged: stage == .staged).hunks.first)
            for action in actions {
                #expect(try await fixture.request(.mutateWorktree(worktree: ref, branch: "main", change: .hunk(
                    path: path, stage: stage, index: 0, header: deletion.header, linesHash: RemoteDiffHunk(deletion).linesHash,
                    action: action
                ))) == .failure(error: .failed(message: "Stage or unstage the whole file instead.")))
            }
        }
        #expect(try await act(.stage, "long.txt", .unstaged, 0)
            == .failure(error: .failed(message: "This hunk is too large to change from here.")))

        #expect(try await act(.stage, "new.sh", .unstaged, 0) == .done)
        #expect(try await Process.git(["ls-files", "-s", "new.sh"], cwd: repo).stdout.hasPrefix("100755 "))
        // Unstaging a new file's only hunk takes it out of the index, not to an empty file.
        #expect(try await act(.unstage, "new.sh", .staged, 0) == .done)
        #expect(try await Process.git(["ls-files", "new.sh"], cwd: repo).stdout.isEmpty)
        #expect(FileManager.default.fileExists(atPath: script.path))
        #expect(try await act(.stage, "notes.txt", .unstaged, 1) == .done)
        #expect(try await shown("notes.txt", .unstaged) == [unstaged[0]])
        #expect(try await shown("notes.txt", .staged).map(\.linesHash) == [unstaged[1].linesHash])
        #expect(try await act(.unstage, "notes.txt", .staged, 0) == .done)
        #expect(try await shown("notes.txt", .unstaged) == unstaged)
        #expect(try await act(.discard, "notes.txt", .unstaged, 0) == .done)
        #expect(try String(contentsOf: notes, encoding: .utf8) == (lines.dropLast() + ["last"]).joined(separator: "\n") + "\n")
    }

    enum StaleEdit: CaseIterable { case notASHA, belowTheFold, otherHunk, unseenHunk, outsidePath, dirtyTree, renamedFile }

    /// The host edits only a commit above its own fold, named by SHA, and
    /// drops only a hunk its own parse of that commit still has and the Mac was sent whole.
    @Test(arguments: StaleEdit.allCases)
    func commitEditsTakeOnlyWhatTheMacSaw(_ stale: StaleEdit) async throws {
        let fixture = try await RepoFixture(aheadOfOrigin: true)
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let script = ".alas/scripts/hello.sh"
        if stale == .otherHunk {
            try "#!/bin/sh\necho hello from run\necho more\n".write(to: repo.appendingPathComponent(script), atomically: true, encoding: .utf8)
            #expect(try await Process.git(["commit", "-q", "-am", "entry 4"], cwd: repo).exitCode == 0)
        }
        // A first hunk over the diff cap: the Mac never saw the hunk after it.
        var unseenHeader = ""
        if stale == .unseenHunk {
            let cap = RemoteWorktreeFileAccess.maxDiffLines
            let lines = (1...cap + 20).map { "line \($0)" }
            for (index, contents) in [lines, lines.prefix(cap).map { $0 + " edited" } + lines.dropFirst(cap).dropLast() + ["last"]].enumerated() {
                try (contents.joined(separator: "\n") + "\n").write(to: repo.appendingPathComponent("big.txt"), atomically: true, encoding: .utf8)
                #expect(try await Process.git(["add", "big.txt"], cwd: repo).exitCode == 0)
                #expect(try await Process.git(["commit", "-q", "-m", "entry \(index + 4)"], cwd: repo).exitCode == 0)
            }
            let hunks = try await GitService().diff(worktreePath: repo, sha: "HEAD", file: "big.txt").hunks
            try #require(hunks.count == 2)
            unseenHeader = hunks[1].header
        }
        if stale == .renamedFile {
            #expect(try await Process.git(["mv", script, "renamed.sh"], cwd: repo).exitCode == 0)
            #expect(try await Process.git(["commit", "-q", "-m", "entry 4"], cwd: repo).exitCode == 0)
        }
        if stale == .dirtyTree {
            try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        }
        let head = try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try await Process.git(["rev-parse", "origin/main"], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let shas = fixture.aheadSHAs
        let notAboveFold = try #require(CommitEditError.targetNotAboveFold.errorDescription)
        let dirty = try #require(CommitEditError.dirtyWorktree.errorDescription)
        let unsupported = try #require(CommitEditError.unsupportedAction.errorDescription)
        let (sha, edit, expected): (String, HostCommitEdit, HostError) = switch stale {
        case .notASHA: ("HEAD~1", .message(subject: "x", body: ""), .invalidRequest(reason: "A commit is named by its SHA."))
        case .belowTheFold: (base, .message(subject: "x", body: ""), .failed(message: notAboveFold))
        case .otherHunk:
            (head, .dropHunk(path: script, index: 0, header: "@@ -9 +9 @@"),
             .failed(message: "This commit changed since it was shown. Refresh and try again."))
        case .unseenHunk:
            (head, .dropHunk(path: "big.txt", index: 1, header: unseenHeader),
             .failed(message: "This commit changed since it was shown. Refresh and try again."))
        case .outsidePath: (shas[1], .dropFile(path: "../x"), .invalidRequest(reason: "The path ../x is outside the worktree."))
        case .dirtyTree: (shas[1], .message(subject: "Reworded", body: ""), .failed(message: dirty))
        // As locally, a rename is not dropped: it would delete the file.
        case .renamedFile: (head, .dropFile(path: "renamed.sh"), .failed(message: unsupported))
        }

        #expect(try await fixture.request(.mutateWorktree(
            worktree: ref, branch: "main", change: .editCommit(sha: sha, edit: edit, comparisonMode: nil)
        )) == .failure(error: expected))
        #expect(try await Process.git(["rev-parse", "HEAD"], cwd: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines) == head)
    }

    /// Paired Macs of other versions decode this, so its shape must not drift.
    @Test func repoHookConsentKeepsItsWireShape() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func json(_ consent: RepoHookConsent) throws -> String {
            try String(decoding: encoder.encode(consent), as: UTF8.self)
        }
        #expect(try json(.approve(hash: "h")) == #"{"approve":{"hash":"h"}}"#)
        #expect(try json(.ask) == #"{"ask":{}}"#)
    }

    /// A peer is never the person at this Mac: its creation must not reach the
    /// app's approval sheet, even when the host has one. A peer that can't
    /// ask its own user hears the hook was skipped, unless the project
    /// doesn't use the repository's hook at all.
    /// A delegated child on a real repository: the unapproved hook does not
    /// run, nobody here is asked, the parent hears why, and the child is no
    /// one's session here.
    @Test(.timeLimit(.minutes(5))) func aPeerChildSkipsTheUnapprovedHookAndSaysSo() async throws {
        let environment = AskingEnvironment()
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        _ = try await fixture.commitHook(.worktreeCreate, "touch hook-ran\n")
        fixture.core.worktreeDestinationPreparer = { [root = fixture.root] _, destination in
            root.appendingPathComponent(destination.lastPathComponent)
        }
        let persistence = fixture.core.orchestrationPersistence

        let result = await fixture.core.orchestration.startForPeer(ACPPeerChildStart(
            childID: "child", peerServerId: "s1", projectID: fixture.projectID,
            target: .newWorktree(branch: "feature", base: "main", expectedBaseSHA: nil),
            agentID: "gemini", modelSelection: nil, role: nil, autoRun: false, prompt: "Go"
        ))

        #expect(result == .started(sessionId: "child", state: "creating_worktree"))
        try await eventually {
            (try? await persistence.delegation(childSessionId: "child"))??.phase == .ready
        }
        let record = try await persistence.delegation(childSessionId: "child")
        let entries = try await persistence.outbox(peerServerId: "s1", after: 0, maxBytes: 1 << 20).entries
        let created = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first { $0.branch == "feature" })
        #expect(record?.childWorktreeId == created.id)
        #expect(environment.asks == 0)
        #expect(!FileManager.default.fileExists(atPath: created.path.appendingPathComponent("hook-ran").path))
        #expect(entries.first?.kind == .notice)
        #expect(entries.first?.prompt.contains("hook") == true)
        #expect(fixture.core.delegatedSessionParents["child"] == nil)
    }

    @Test(arguments: [(nil, .useGlobal, true), (.skip, .useGlobal, false), (nil, .disabled, false)]
        as [(RepoHookConsent?, ProjectStartupScriptMode, Bool)])
    func aPeerThatCantAskSkipsTheHookWithoutAskingTheHost(
        consent: RepoHookConsent?, mode: ProjectStartupScriptMode, notices: Bool
    ) async throws {
        let environment = AskingEnvironment()
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        _ = try await fixture.commitHook(.worktreeCreate, "touch hook-ran\n")
        var scripts = ProjectStartupScripts.defaults
        scripts.worktreeCreateMode = mode
        fixture.core.projects.updateProject(id: fixture.projectID, update: ProjectUpdate(name: "repo", icon: .default(), startupScripts: scripts))
        let subscription = fixture.host.subscribe()

        let result = await fixture.createForPeer(consent)

        guard case .success = result else {
            Issue.record("\(result)")
            return
        }
        let created = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first { $0.branch == "feature/topic" })
        #expect(environment.asks == 0)
        #expect(!FileManager.default.fileExists(atPath: created.path.appendingPathComponent("hook-ran").path))
        let worktreeNotices = await fixture.worktreeNotices(of: subscription)
        #expect(worktreeNotices.map { [$0.worktreeID, $0.title, $0.body] }
            == (notices ? [[created.id, "Setup hook not run", "It needs approval in Alas."]] : []))
    }

    @Test func aPeerThatMayAskIsSentTheHookAndNothingIsCreated() async throws {
        let fixture = try await RepoFixture(environment: AskingEnvironment())
        defer { fixture.tearDown() }
        let hash = try await fixture.commitHook(.worktreeCreate, "touch hook-ran\n")

        #expect(await fixture.createForPeer(.ask)
            == .needsRepoHookApproval(PeerRepoHook(event: .worktreeCreate, text: "touch hook-ran\n", hash: hash)))
        #expect(!fixture.core.projects.worktrees(projectId: fixture.projectID).contains { $0.branch == "feature/topic" })
    }

    /// Only the script now on disk can be approved; a stale hash is asked again.
    @Test(arguments: [true, false])
    func approvingRunsTheHookOnlyForTheScriptOnDisk(hashMatches: Bool) async throws {
        let fixture = try await RepoFixture(environment: AskingEnvironment())
        defer { fixture.tearDown() }
        let hash = try await fixture.commitHook(.worktreeCreate, "touch hook-ran\n")

        let result = await fixture.createForPeer(.approve(hash: hashMatches ? hash : "stale"))

        #expect(fixture.core.projects.isRepoHookApproved(projectId: fixture.projectID, hash: hash) == hashMatches)
        if hashMatches {
            guard case .success = result else {
                Issue.record("\(result)")
                return
            }
            let created = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first { $0.branch == "feature/topic" })
            #expect(FileManager.default.fileExists(atPath: created.path.appendingPathComponent("hook-ran").path))
            #expect(try String(contentsOf: fixture.projectsFile, encoding: .utf8).contains(hash))
        } else {
            guard case .needsRepoHookApproval(let hook) = result else {
                Issue.record("\(result)")
                return
            }
            #expect(hook.hash == hash)
        }
    }

    /// A requested branch that only exists as a remote-tracking name is not
    /// what the worktree checks out: it is created from base, so the peer
    /// is shown base's hook.
    @Test func aRemoteTrackingBranchNameIsShownTheBasesHook() async throws {
        let environment = AskingEnvironment()
        environment.config.worktrees.branchPrefix = ""
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        let hash = try await fixture.commitHook(.worktreeCreate, "touch main-ran\n")
        let (repo, _) = try await fixture.mainWorktree()
        _ = try await fixture.commitHook(.worktreeCreate, "touch topic-ran\n")
        _ = try await Process.git(["update-ref", "refs/remotes/origin/topic", "HEAD"], cwd: repo)
        _ = try await Process.git(["reset", "-q", "--hard", "HEAD~1"], cwd: repo)

        #expect(await fixture.createForPeer(.ask, branch: "origin/topic")
            == .needsRepoHookApproval(PeerRepoHook(event: .worktreeCreate, text: "touch main-ran\n", hash: hash)))
    }

    /// A peer sends the typed name; the branch follows this host's naming
    /// settings, as its own New Worktree dialog does.
    @Test(arguments: [
        (nil, nil, "feature/topic"),
        ("team/{name}", nil, "team/topic"),
        ("team/{name}", "repo/{name}", "repo/topic"),
    ] as [(String?, String?, String)])
    func aPeersBranchFollowsTheHostsNaming(globalTemplate: String?, projectTemplate: String?, expected: String) async throws {
        let environment = AskingEnvironment()
        environment.config.worktrees.branchTemplate = globalTemplate
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        if let projectTemplate {
            fixture.core.projects.updateProject(id: fixture.projectID, update: ProjectUpdate(
                name: "repo", icon: .default(), startupScripts: .defaults, worktreeBranchTemplate: projectTemplate
            ))
        }

        let result = await fixture.createForPeer(nil)

        guard case .success = result else {
            Issue.record("\(result)")
            return
        }
        #expect(fixture.core.projects.worktrees(projectId: fixture.projectID).contains { $0.branch == expected })
    }

    /// With fetch-before-create, the hook is read after the base is fetched:
    /// the peer approves the script the checkout will get.
    @Test func aFetchedBaseIsShownItsFetchedHook() async throws {
        let environment = AskingEnvironment()
        environment.config.worktrees.fetchRemoteBeforeCreate = true
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        let (repo, _) = try await fixture.mainWorktree()
        let origin = fixture.root.appendingPathComponent("origin")
        try await GitTemplate.repository(at: origin)
        _ = try await Process.git(["remote", "add", "origin", origin.path], cwd: repo)
        _ = try await Process.git(["fetch", "-q", "origin", "main"], cwd: repo)
        let hook = origin.appendingPathComponent(RepoHookEvent.worktreeCreate.relativePath)
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("touch fetched-ran\n".utf8).write(to: hook)
        _ = try await Process.git(["add", "-A"], cwd: origin)
        _ = try await Process.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "Add hook"], cwd: origin)

        #expect(await fixture.createForPeer(.ask, base: "origin/main") == .needsRepoHookApproval(PeerRepoHook(
            event: .worktreeCreate, text: "touch fetched-ran\n",
            hash: RepoHookTrust.hash(event: .worktreeCreate, bytes: Data("touch fetched-ran\n".utf8))
        )))
    }

    /// An approval covers the script the peer was shown: if the worktree's
    /// script differs by the time it would run, it does not run.
    @Test func anApprovedHookThatChangedBeforeItRunsIsNotRun() async throws {
        let environment = AskingEnvironment()
        environment.scriptOnDisk = "touch other-ran\n"
        let fixture = try await RepoFixture(environment: environment)
        defer { fixture.tearDown() }
        let hash = try await fixture.commitHook(.worktreeCreate, "touch hook-ran\n")

        let result = await fixture.createForPeer(.approve(hash: hash))

        guard case .success = result else {
            Issue.record("\(result)")
            return
        }
        let created = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first { $0.branch == "feature/topic" })
        #expect(environment.asks == 0)
        for file in ["hook-ran", "other-ran"] {
            #expect(!FileManager.default.fileExists(atPath: created.path.appendingPathComponent(file).path))
        }
    }

    @Test func reviewRequestsAreServedOnlyByAHeadlessHost() async throws {
        let fixture = try await RepoFixture(environment: RecordingRunEnvironment())
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()

        #expect(try await fixture.request(.listReviews(worktree: ref))
            == .failure(error: .invalidRequest(reason: "This host does not serve reviews.")))
        let refused = HostResponse.failure(error: .invalidRequest(reason: "This host does not serve pull request reviews."))
        #expect(try await fixture.request(.readProviderReview(worktree: ref, sessionID: "x", withDiff: false)) == refused)

        // The user's own phone reads, answers and submits a pull request review past the gate.
        let server = HostProtocolServer(host: fixture.host)
        server.delegationPairing = RemotePairingService(store: MemoryDeviceStore(devices: [RemoteDevice(
            id: "d1", name: "d1", tokenHash: "d1", createdAt: .distantPast, lastSeenAt: nil, kind: .phone
        )]))
        let client = Client()
        let connection = server.connect(caller: .remotePeer(deviceID: "d1"), send: client.receive)
        let publish = HostReviewPublish(decision: .comment, body: "", draftIDs: nil, headSHA: nil)
        let requests: [(HostRequest, HostResponse)] = [
            (.readProviderReview(worktree: ref, sessionID: "x", withDiff: false), .failure(error: .notFound(what: "review x"))),
            (.mutateReviewThread(worktree: ref, sessionID: "x", threadID: "t", kind: .resolve, body: nil),
             .failure(error: .notFound(what: "review x"))),
            (.publishReview(worktree: ref, sessionID: "x", publish: publish), .failure(error: .notFound(what: "review x"))),
        ]
        for (id, (request, expected)) in zip(1..., requests) {
            await connection.receive(HostClientMessage(id: id, request: request))
            guard case .response(id, let result) = client.messages.last else {
                Issue.record("no response to \(request)")
                continue
            }
            #expect(result == expected)
        }
    }

    /// An app host serves draft reviews to the user's own clients, the phone
    /// and a full-scope browser, and to nothing else.
    @Test(arguments: [
        (RemoteDeviceKind.phone, RemoteDeviceScope.full, true),
        (.browser, .full, true),
        (.browser, .delegation, false),
        (.alasInstance, .full, false),
    ])
    func anAppHostServesReviewsAndPullRequestsToTheUsersOwnClients(
        kind: RemoteDeviceKind, scope: RemoteDeviceScope, served: Bool
    ) async throws {
        let fixture = try await RepoFixture(environment: RecordingRunEnvironment())
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        fixture.core.reviewStatusRefresh = { _ in }
        let server = HostProtocolServer(host: fixture.host)
        server.delegationPairing = RemotePairingService(store: MemoryDeviceStore(devices: [RemoteDevice(
            id: "d1", name: "d1", tokenHash: "d1", createdAt: .distantPast, lastSeenAt: nil, kind: kind, scope: scope
        )]))
        let client = Client()
        let connection = server.connect(caller: .remotePeer(deviceID: "d1"), send: client.receive)

        await connection.receive(HostClientMessage(id: 1, request: .listReviews(worktree: ref)))

        guard case .response(1, let result) = client.messages.last else {
            Issue.record("no response")
            return
        }
        if served {
            guard case .reviews = result else {
                Issue.record("\(result)")
                return
            }
        } else {
            #expect(result == .failure(error: .invalidRequest(reason: "This host does not serve reviews.")))
        }

        await connection.receive(HostClientMessage(id: 2, request: .reviewStatus(worktree: ref)))
        guard case .response(2, let status) = client.messages.last else {
            Issue.record("no status response")
            return
        }
        let refused = HostResponse.failure(error: .invalidRequest(reason: "This host does not serve git actions."))
        #expect((status != refused) == served)

        // Past the gate, an unknown pull request review is not found.
        await connection.receive(HostClientMessage(id: 3, request: .readProviderReview(worktree: ref, sessionID: "none", withDiff: false)))
        guard case .response(3, let provider) = client.messages.last else {
            Issue.record("no provider review response")
            return
        }
        #expect(provider == (served ? .failure(error: .notFound(what: "review none"))
                : .failure(error: .invalidRequest(reason: "This host does not serve pull request reviews."))))
    }

    /// The phone lists where a review can go and sends it through the app's
    /// seam; a host without one refuses both.
    @Test func thePhoneSendsAReviewToAnAgentThroughTheApp() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let sessionID = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all).rawValue
        let server = HostProtocolServer(host: fixture.host)
        server.delegationPairing = RemotePairingService(store: MemoryDeviceStore(devices: [RemoteDevice(
            id: "d1", name: "d1", tokenHash: "d1", createdAt: .distantPast, lastSeenAt: nil, kind: .phone
        )]))
        let client = Client()
        let connection = server.connect(caller: .remotePeer(deviceID: "d1"), send: client.receive)
        var nextID = 0
        func request(_ request: HostRequest) async -> HostResponse? {
            nextID += 1
            await connection.receive(HostClientMessage(id: nextID, request: request))
            guard case .response(nextID, let result) = client.messages.last else { return nil }
            return result
        }
        let target = ReviewFeedbackAgentTarget.existingSession(worktreeID: worktree.id, sessionID: "chat", title: "Codex")
        let targets = HostRequest.reviewAgentTargets(worktree: ref, sessionID: sessionID)
        let send = HostRequest.sendReviewToAgent(worktree: ref, sessionID: sessionID, target: target)

        let refused = HostResponse.failure(error: .invalidRequest(reason: "This host can't send reviews to agents."))
        #expect(await request(targets) == refused)
        #expect(await request(send) == refused)
        #expect(!fixture.host.servedCapabilities.contains(HostProtocolCapability.reviewsAgentPhoneV1))

        let sent = Mutex<[[String]]>([])
        fixture.core.reviewAgents = ReviewAgentSeam(
            targets: { [.newChat(agentID: "codex", title: "New chat \($0)")] },
            send: { worktreeID, sessionID, target in sent.withLock { $0.append([worktreeID, sessionID, target.id]) } }
        )
        #expect(await request(targets) == .reviewAgentTargets(targets: [.newChat(agentID: "codex", title: "New chat \(worktree.id)")]))
        let subscription = fixture.host.subscribe()
        #expect(await request(send) == .reviewSentToAgent)
        // Paired Macs following the worktree reload its reviews to show the sent marks.
        #expect(await fixture.events(of: subscription).contains(.reviewsChanged(worktreeID: worktree.id)))
        #expect(fixture.host.servedCapabilities.contains(HostProtocolCapability.reviewsAgentPhoneV1))
        #expect(sent.withLock { $0 } == [[worktree.id, sessionID, target.id]])
        #expect(await request(.sendReviewToAgent(worktree: ref, sessionID: "other", target: target))
            == .failure(error: .notFound(what: "review other")))
    }

    /// A peer's Artifacts tab lists a worktree's unpublished file, publishes it, and then lists it as published.
    @Test func aPeerListsAndPublishesAWorktreesArtifacts() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let folder = repo.appendingPathComponent(".alas/artifacts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("# Plan\n".utf8).write(to: folder.appendingPathComponent("plan.md"))

        guard case .artifactRail(let before) = try await fixture.request(.artifactRail(worktree: ref)) else {
            Issue.record("expected the artifact rail")
            return
        }
        #expect(before.folder == ".alas/artifacts")
        #expect(before.published.isEmpty)
        #expect(before.unpublished.map(\.path) == ["plan.md"])

        #expect(try await fixture.request(.publishArtifact(worktree: ref, path: "plan.md")) == .done)
        guard case .artifactRail(let after) = try await fixture.request(.artifactRail(worktree: ref)) else {
            Issue.record("expected the artifact rail")
            return
        }
        #expect(after.published.map(\.path) == ["plan.md"])
        #expect(after.unpublished.isEmpty)
        // Alas keeps the folder out of git; its rows still open, and only its files do.
        let exclude = repo.appendingPathComponent(".git/info/exclude")
        try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(".alas/artifacts/\nsecret.env\n".utf8).write(to: exclude)
        try Data("KEY=1\n".utf8).write(to: repo.appendingPathComponent("secret.env"))
        guard case .worktreeRead(.fileContents(_, _, "# Plan\n", _, _)) =
            try await fixture.request(.readWorktree(worktree: ref, read: .file(path: ".alas/artifacts/plan.md")))
        else {
            Issue.record("expected the ignored artifact read")
            return
        }
        // Nor through a folder inside it linked elsewhere in the worktree.
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked"), withDestinationURL: repo)
        for path in ["secret.env", ".alas/artifacts/linked/secret.env"] {
            // Refused either way: as ignored, or by git, which reads no path beyond a symlink.
            let answer = try await fixture.request(.readWorktree(worktree: ref, read: .file(path: path)))
            guard case .worktreeRead(.fileUnavailable) = answer else {
                Issue.record("expected \(path), ignored, refused: \(answer)")
                return
            }
        }
        #expect(try await fixture.request(.publishArtifact(worktree: ref, path: "../escape.md")) != .done)
        // A past Version reads back as it was published; none named is the latest.
        try Data("# Plan v2\n".utf8).write(to: folder.appendingPathComponent("plan.md"))
        #expect(try await fixture.request(.publishArtifact(worktree: ref, path: "plan.md")) == .done)
        guard case .artifactVersion(let first) =
            try await fixture.request(.artifactVersion(worktree: ref, path: "plan.md", version: 1)),
            case .artifactVersion(let latest) =
            try await fixture.request(.artifactVersion(worktree: ref, path: "plan.md", version: nil))
        else {
            Issue.record("expected the artifact's Versions")
            return
        }
        #expect(first.data == Data("# Plan\n".utf8))
        #expect(latest.number == 2)
        #expect(latest.data == Data("# Plan v2\n".utf8))
        #expect(latest.versions.map(\.number) == [1, 2])
        // A Version too large to relay comes without its bytes, still listing the others.
        try Data(count: RemoteArtifactAccess.maxBytes + 1).write(to: folder.appendingPathComponent("plan.md"))
        #expect(try await fixture.request(.publishArtifact(worktree: ref, path: "plan.md")) == .done)
        guard case .artifactVersion(let large) =
            try await fixture.request(.artifactVersion(worktree: ref, path: "plan.md", version: nil))
        else {
            Issue.record("expected the oversized Version listed")
            return
        }
        #expect(large.data == nil)
        #expect(large.versions.map(\.number) == [1, 2, 3])

        func rail() async throws -> HostArtifactRail? {
            guard case .artifactRail(let rail) = try await fixture.request(.artifactRail(worktree: ref)) else { return nil }
            return rail
        }
        // Keep and Unkeep mark the published artifact; Delete removes its Versions once its file is gone.
        #expect(try await fixture.request(.changeArtifact(worktree: ref, path: "plan.md", change: .keep)) == .done)
        #expect(try await rail()?.published.map(\.isKept) == [true])
        #expect(try await rail()?.versionCounts == ["plan.md": 3])
        #expect(try await fixture.request(.changeArtifact(worktree: ref, path: "plan.md", change: .unkeep)) == .done)
        #expect(try await rail()?.published.map(\.isKept) == [false])
        try FileManager.default.removeItem(at: folder.appendingPathComponent("plan.md"))
        #expect(try await fixture.request(.changeArtifact(worktree: ref, path: "plan.md", change: .delete)) == .done)
        #expect(try await rail()?.published.isEmpty == true)
        #expect(try await fixture.request(.changeArtifact(worktree: ref, path: "../escape.md", change: .delete)) != .done)
    }

    /// A gone worktree's Kept artifact lists in its project's other worktrees: a peer reads
    /// it and removes it, and reaches no store that list does not name.
    @Test func aPeerReadsAndRemovesAnotherOwnersKeptArtifact() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        let artifacts = fixture.host.artifacts
        let gone = SessionOwnerID.worktree("gone")
        let library = artifacts.library(forOwnerKey: gone.storageKey)
        await library.load()
        _ = try await library.publish(
            relativePath: "notes.md", bytes: Data("# Notes\n".utf8), title: nil, note: nil, sessionId: nil)
        try await artifacts.setKept(ownerKey: gone.storageKey, path: "notes.md", kept: true)
        await artifacts.removeOwner(gone, scope: .project(fixture.projectID), displayName: "Gone")

        guard case .artifactRail(let rail) = try await fixture.request(.artifactRail(worktree: ref)),
              let item = rail.kept?.first
        else {
            Issue.record("expected the gone worktree's Kept artifact")
            return
        }
        #expect(rail.kept?.count == 1)
        guard case .artifactVersion(let read) = try await fixture.request(
            .artifactVersion(worktree: ref, path: "notes.md", version: nil, kept: item.source))
        else {
            Issue.record("expected the Kept artifact's Version")
            return
        }
        #expect(read.data == Data("# Notes\n".utf8))
        // A store the list does not name is refused, even one the host has.
        let forged = ArtifactKeptItem.Source.owner(key: gone.storageKey, displayName: "Gone")
        #expect(try await fixture.request(
            .artifactVersion(worktree: ref, path: "notes.md", version: nil, kept: forged)) != .artifactVersion(read: read))
        #expect(try await fixture.request(.removeKeptArtifact(worktree: ref, kept: item.source, path: "notes.md")) == .done)
        guard case .artifactRail(let after) = try await fixture.request(.artifactRail(worktree: ref)) else {
            Issue.record("expected the artifact rail")
            return
        }
        #expect(after.kept == [])
    }

    /// The Create PR editor lists the branch's commits, and diffs it from where it forks, against
    /// the base the drawer counts them against, which can exist only as its remote branch.
    @Test func aPeersDraftListsTheCommitsAheadOfARemoteOnlyBase() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        func git(_ arguments: String...) async throws {
            let result = try await Process.git(arguments, cwd: repo)
            #expect(result.exitCode == 0, "\(arguments): \(result.stderr)")
        }
        try await git("update-ref", "refs/remotes/origin/main", "HEAD")
        let base = try await GitService().revParseHEAD(worktreePath: repo)
        try await git("checkout", "-q", "-b", "feature")
        try await git("branch", "-D", "main")
        try await git("commit", "-q", "--allow-empty", "-m", "Feature")

        guard case .reviewRequestDraft(let draft) = try await fixture.request(.reviewRequestDraft(worktree: ref)) else {
            Issue.record("expected the draft")
            return
        }
        #expect(draft.commitSubjects == ["Feature"])
        #expect(draft.mergeBaseSHA == base)
    }

    /// Review Branch Diff opens the branch's review against the base the draft counted its commits
    /// against, which can exist only as its remote branch, and only on the drafted HEAD.
    @Test func aPeersDraftOpensTheBranchReviewOfItsHead() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        func git(_ arguments: String...) async throws {
            let result = try await Process.git(arguments, cwd: repo)
            #expect(result.exitCode == 0, "\(arguments): \(result.stderr)")
        }
        try await git("update-ref", "refs/remotes/origin/main", "HEAD")
        let base = try await GitService().revParseHEAD(worktreePath: repo)
        try await git("checkout", "-q", "-b", "feature")
        try await git("branch", "-D", "main")
        try await git("commit", "-q", "--allow-empty", "-m", "Feature")

        guard case .reviewRequestDraft(let draft) = try await fixture.request(.reviewRequestDraft(worktree: ref)),
              let head = draft.headSHA,
              case .review(let review) = try await fixture.request(
                  .openReviewRequestDiff(worktree: ref, headSHA: head, baseBranch: draft.baseBranch))
        else {
            Issue.record("expected the draft's branch review")
            return
        }
        #expect(review.summary.record.target.payload == .branch(base: base, head: head))
        #expect(try await fixture.request(.openReviewRequestDiff(worktree: ref, headSHA: base, baseBranch: draft.baseBranch))
            == .failure(error: .failed(message: AlasCoreContext.reviewDraftMoved)))
    }

    /// A peer's Commit & push commits nothing the local editor would refuse to
    /// publish: a HEAD the peer didn't see, or a branch with no code host.
    @Test(arguments: [true, false])
    func aPeersCommitAndPushCommitsNothingItCannotPublish(staleHead: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let branch = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first?.branch)
        try Data("new\n".utf8).write(to: repo.appendingPathComponent("new.txt"))
        _ = try await Process.git(["add", "new.txt"], cwd: repo)
        let head = try await GitService().revParseHEAD(worktreePath: repo)

        let reply = try await fixture.request(.publishCommit(
            worktree: ref, branch: branch, subject: "Add new", body: "", amend: false, isDraft: false,
            headSHA: staleHead ? String(repeating: "0", count: 40) : head
        ))
        #expect(reply == .failure(error: .failed(
            message: staleHead ? AlasCoreContext.publishHeadMoved : "No supported review host."
        )))
        #expect(try await GitService().revParseHEAD(worktreePath: repo) == head)
    }

    /// The host opens the request a peer drafted only on the head and base it drafted on, and never a second one.
    @Test(arguments: [
        (existing: false, draftedHead: ShepherdFixtures.head, draftedBase: "main", blocker: String?.none),
        (existing: false, draftedHead: ShepherdFixtures.newHead, draftedBase: "main", blocker: AlasCoreContext.reviewDraftMoved),
        (existing: false, draftedHead: ShepherdFixtures.head, draftedBase: "develop", blocker: AlasCoreContext.reviewDraftRebased),
        (existing: true, draftedHead: ShepherdFixtures.head, draftedBase: "main", blocker: "A PR already exists for this branch."),
    ])
    func aPeersDraftedRequestIsCreatedOnlyOnTheHeadAndBaseItWasDraftedOn(
        existing: Bool, draftedHead: String, draftedBase: String, blocker: String?
    ) {
        let snapshot = ShepherdFixtures.snapshot(existing ? ShepherdFixtures.request() : nil)
        #expect(AlasCoreContext.reviewCreationBlocker(
            snapshot, title: "Fix login", body: "Why", headSHA: draftedHead, baseBranch: draftedBase
        ) == blocker)
    }

    /// A peer's Retry Create creates a failed worktree again from the base it failed with; a worktree
    /// whose creation did not fail is refused.
    @Test func aPeerRetriesAFailedWorktreeCreation() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, _) = try await fixture.mainWorktree()
        let destination = repo.deletingLastPathComponent().appendingPathComponent("retry")

        let first = try await fixture.request(
            .createWorktree(projectID: fixture.projectID, base: "later", branch: "feature", destination: destination.path)
        )
        guard case .failure = first else {
            Issue.record("expected the creation from a missing base to fail: \(first)")
            return
        }
        _ = try await Process.git(["branch", "later"], cwd: repo)
        // As a peer names it: by the path the host lists the failed row at.
        let failed = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first { $0.branch == "feature" })
        let ref = WorktreeRef(projectID: fixture.projectID, path: failed.path.path)

        let retried = try await fixture.request(.retryCreateWorktree(worktree: ref))
        guard case .worktree(let created) = retried else {
            Issue.record("expected the retry to create the worktree: \(retried)")
            return
        }
        #expect(created.branch == "feature")
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".git").path))
        #expect(try await fixture.request(.retryCreateWorktree(worktree: ref))
            == .failure(error: .invalidRequest(reason: "This worktree's creation did not fail.")))
    }

    /// A retry asks for what the local Retry Create does: no startup scripts, and the host's fetch policy,
    /// from the fetched origin for a Machine checkout.
    @Test(arguments: [(machine: false, fetches: false), (machine: true, fetches: true)])
    func aRetriedCreationFollowsTheLocalRetrysPolicy(machine: Bool, fetches: Bool) throws {
        let worktree = Worktree(id: "w", projectId: "p", name: "feature", branch: "feature",
                                path: URL(fileURLWithPath: "/srv/feature"), status: .clean, lastActivity: .distantPast)
        var project = ProjectConfig(id: "p", name: "repo", path: "/srv/repo", color: "blue", addedAt: .distantPast)
        if machine {
            project.host = "mini"
            project.linkedProjectId = "local"
        }
        let failed = WorktreeOperationState.createFailed(
            projectId: "p", message: "x", base: "main", ggWorktreeMode: .on, launchSurface: .none, issueAttachment: nil
        )
        let request = try #require(AlasCoreContext.retryCreateRequest(
            for: worktree, state: failed, project: project, fetchesBaseFirst: fetches))
        #expect(request.base == "main" && request.branch == "feature" && request.ggWorktreeMode == .on)
        #expect(!request.runsStartupScripts)
        #expect(request.fetchesBaseFirst == fetches)
        #expect(request.createsFromFetchedOrigin == machine)
        #expect(AlasCoreContext.retryCreateRequest(for: worktree, state: nil, project: project, fetchesBaseFirst: fetches) == nil)
    }

    /// A peer's merge editor reads a conflicted file's sides, writes its result and stages it; a file
    /// no longer conflicted reads as nil and is not written again.
    @Test func aPeerResolvesAConflictInTheMergeEditor() async throws {
        // No agents, so nothing Resolve all reaches can launch one.
        let fixture = try await RepoFixture(environment: RecordingRunEnvironment(servesWorktreeGit: true, offersAgents: false))
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        func git(_ arguments: String...) async throws {
            _ = try await Process.git(arguments, cwd: repo)
        }
        let file = repo.appendingPathComponent("song.txt")
        try Data("la\n".utf8).write(to: file)
        try await git("add", "song.txt")
        try await git("commit", "-q", "-m", "Base")
        try await git("checkout", "-q", "-b", "other")
        try Data("do\n".utf8).write(to: file)
        try await git("commit", "-q", "-am", "Other")
        try await git("checkout", "-q", "-")
        try Data("re\n".utf8).write(to: file)
        try await git("commit", "-q", "-am", "Ours")
        try await git("merge", "-q", "other")

        guard case .conflictedFile(let conflicted?) = try await fixture.request(.conflictedFile(worktree: ref, path: "song.txt")) else {
            Issue.record("expected the conflicted file")
            return
        }
        // Resolve all trusts git over the listing: HEAD moved to another branch, conflicts and all.
        let branch = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first?.branch)
        try await git("symbolic-ref", "HEAD", "refs/heads/other")
        #expect(try await fixture.request(.resolveAllConflicts(worktree: ref, branch: branch))
            == .failure(error: .failed(message: "The worktree changed since it was listed.")))
        try await git("symbolic-ref", "HEAD", "refs/heads/\(branch)")
        // Cancel stops a run still waiting on the project's gate, before any agent starts.
        let (acquired, gateAcquired) = AsyncStream<Void>.makeStream()
        let (released, releaseGate) = AsyncStream<Void>.makeStream()
        let gate = Task {
            await ProjectMutationGate.shared.withMutation(projectID: fixture.projectID) {
                gateAcquired.yield()
                for await _ in released {}
            }
        }
        for await _ in acquired { break }
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let core = fixture.core
        let run = Task { try await core.resolveAllConflicts(in: worktree, branch: branch) }
        try await eventually { @MainActor in core.bulkConflictResolves[worktree.id] != nil }
        core.cancelResolveAllConflicts(in: worktree)
        releaseGate.finish()
        await gate.value
        await #expect(throws: HostError.failed(message: "Stopped.")) { try await run.value }
        #expect(conflicted.local == "re\n")
        #expect(conflicted.remote == "do\n")
        #expect(conflicted.merged.contains("<<<<<<<"))

        #expect(try await fixture.request(.resolveConflict(worktree: ref, path: "song.txt", content: "mi\n")) == .done)
        #expect(try String(contentsOf: file, encoding: .utf8) == "mi\n")
        #expect(try await fixture.request(.conflictedFile(worktree: ref, path: "song.txt")) == .conflictedFile(file: nil))
        #expect(try await fixture.request(.resolveConflict(worktree: ref, path: "song.txt", content: "fa\n")) != .done)
        // Resolve all runs no agent once nothing is left to resolve.
        #expect(try await fixture.request(.resolveAllConflicts(worktree: ref, branch: branch))
            == .failure(error: .failed(message: "There are no conflicts to resolve.")))
        #expect(try String(contentsOf: file, encoding: .utf8) == "mi\n")
        guard case .failure(.invalidRequest) = try await fixture.request(.conflictedFile(worktree: ref, path: "../song.txt")) else {
            Issue.record("expected a path outside the worktree refused")
            return
        }
        // An SSH project's files are not on this disk: the editor would read nothing and stage markers.
        var remote = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        remote.path = URL(fileURLWithPath: RemotePath.virtual(host: "mini", realPath: "/home/me/wt"))
        await #expect(throws: HostError.invalidRequest(reason: AlasCoreContext.mergeEditorRemoteRefusal)) {
            try await fixture.core.resolveConflict("song.txt", content: "x\n", in: remote)
        }
    }

    /// The merge editor refuses a conflicted symlink, which would read wherever it points, and stages
    /// only the file it resolves, whatever its name holds.
    @Test func theMergeEditorReadsNoSymlinkAndStagesOnlyItsFile() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        func git(_ arguments: String...) async throws -> String {
            try await Process.git(arguments, cwd: repo).stdout
        }
        let file = repo.appendingPathComponent("[x].txt"), link = repo.appendingPathComponent("link")
        func commit(_ text: String, linkTo target: String, _ message: String) async throws {
            try Data(text.utf8).write(to: file)
            try? FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            _ = try await git("add", "--", "[x].txt", "link")
            _ = try await git("commit", "-q", "-m", message)
        }
        try Data("x\n".utf8).write(to: repo.appendingPathComponent("x.txt"))
        _ = try await git("add", "x.txt")
        try await commit("base\n", linkTo: "a", "Base")
        _ = try await git("checkout", "-q", "-b", "other")
        try await commit("theirs\n", linkTo: "/etc/hosts", "Other")
        _ = try await git("checkout", "-q", "-")
        try await commit("ours\n", linkTo: "b", "Ours")
        _ = try await git("merge", "-q", "other")
        try Data("edited\n".utf8).write(to: repo.appendingPathComponent("x.txt"))

        #expect(try await fixture.request(.conflictedFile(worktree: ref, path: "link"))
            == .failure(error: .invalidRequest(reason: AlasCoreContext.mergeEditorSymlinkRefusal)))
        #expect(try await fixture.request(.resolveConflict(worktree: ref, path: "[x].txt", content: "mine\n")) == .done)
        let staged = try await git("diff", "--cached", "--name-only")
        #expect(staged.contains("[x].txt"))
        #expect(!staged.split(separator: "\n").contains("x.txt"))
    }

    /// A Mac opens a worktree's pull request review, reusing the open one,
    /// and reads it from the provider as the host's user.
    @Test func aMacOpensAndReadsAPullRequestReview() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let provider = FakeReviewProvider(kind: .github)
        provider.threads = [ReviewThread(
            id: "t1", path: "a.txt", line: 1, startLine: nil, originalLine: nil, diffHunk: nil, isResolved: false,
            isOutdated: false, isFileLevel: false, comments: [], viewerCanResolve: true, viewerCanReply: true, url: nil
        )]
        provider.diff = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n"
        let sessionID = try await fixture.openPullRequestReview(provider)

        for _ in 0..<2 {
            guard case .review(let review) = try await fixture.request(.openProviderReview(worktree: ref, number: 7)) else {
                Issue.record("expected the review")
                return
            }
            #expect(review.summary.sessionID == sessionID)
            #expect(review.summary.record.target.kind == .reviewRequest)
        }
        #expect(try fixture.core.reviewSessions.list(worktreeID: worktree.id).count == 1)

        for withDiff in [true, false] {
            guard case .providerReview(let review) = try await fixture.request(
                .readProviderReview(worktree: ref, sessionID: sessionID, withDiff: withDiff)
            ) else {
                Issue.record("expected the provider review")
                return
            }
            #expect(review.request.number == 7)
            #expect(review.request.threads.map(\.id) == ["t1"])
            #expect(review.account == "octocat")
            #expect(review.diff == (withDiff ? provider.diff : nil))
            #expect(!review.diffTruncated)
        }

        fixture.host.reviews.openLocalChanges(in: worktree)
        let localChanges = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all)
        #expect(try await fixture.request(.readProviderReview(worktree: ref, sessionID: localChanges.rawValue, withDiff: false))
            == .failure(error: .invalidRequest(reason: "This review has no pull or merge request.")))
        provider.readError = CodeHostProviderError.unauthenticated("github.com")
        #expect(try await fixture.request(.readProviderReview(worktree: ref, sessionID: sessionID, withDiff: false))
            == .failure(error: .failed(message: "Authentication is required for github.com.")))
    }

    /// A Mac's Review Commit… opens one review of the commit, named by its
    /// subject, and reuses it; a ref or an unknown commit opens none.
    @Test func aMacOpensACommitsReviewOnce() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let head = try await GitService().revParseHEAD(worktreePath: repo)

        var sessionIDs: Set<String> = []
        for _ in 0..<2 {
            guard case .review(let review) = try await fixture.request(
                .openCommitReview(worktree: ref, sha: head, subject: " Add a ")
            ) else {
                Issue.record("expected the review")
                return
            }
            sessionIDs.insert(review.summary.sessionID)
            #expect(review.summary.record.target.payload == .commit(sha: head))
            #expect(review.summary.record.target.title == "Review Add a")
        }
        #expect(sessionIDs.count == 1)
        #expect(try fixture.core.reviewSessions.list(worktreeID: worktree.id).count == 1)

        #expect(try await fixture.request(.openCommitReview(worktree: ref, sha: "HEAD", subject: ""))
            == .failure(error: .invalidRequest(reason: "The commit must be a commit SHA.")))
        let unknown = String(repeating: "0", count: 40)
        #expect(try await fixture.request(.openCommitReview(worktree: ref, sha: unknown, subject: ""))
            == .failure(error: .notFound(what: "commit \(unknown)")))
    }

    /// A Mac acts only on the threads of the review's own pull request, and
    /// the host tells subscribers the reviews changed.
    @Test func threadActionsActOnlyOnTheirPullRequestsThreads() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let provider = FakeReviewProvider(kind: .github)
        provider.threads = [ReviewThread(
            id: "t1", path: "a.txt", line: 1, startLine: nil, originalLine: nil, diffHunk: nil, isResolved: false,
            isOutdated: false, isFileLevel: false, comments: [], viewerCanResolve: true, viewerCanReply: true, url: nil
        )]
        let sessionID = try await fixture.openPullRequestReview(provider)
        let subscription = fixture.host.subscribe()

        guard case .reviewThreadMutated = try await fixture.request(
            .mutateReviewThread(worktree: ref, sessionID: sessionID, threadID: "t1", kind: .resolve, body: nil)
        ) else {
            Issue.record("expected the mutated thread")
            return
        }
        #expect(provider.threadMutations.map { [$0.thread.providerThreadID, $0.kind.rawValue, $0.cwd.path] }
            == [["t1", "resolve", worktree.path.path]])
        #expect(await fixture.events(of: subscription).contains(.reviewsChanged(worktreeID: worktree.id)))

        #expect(try await fixture.request(.mutateReviewThread(
            worktree: ref, sessionID: sessionID, threadID: "t9", kind: .reply, body: "Hi"
        )) == .failure(error: .notFound(what: "review thread t9")))
        guard case .success(let commit) = await fixture.host.reviews.open("HEAD", in: worktree, caller: .app) else {
            Issue.record("expected the commit review")
            return
        }
        #expect(try await fixture.request(.mutateReviewThread(
            worktree: ref, sessionID: commit.record.target.draftSessionID.rawValue, threadID: "t1", kind: .resolve, body: nil
        )) == .failure(error: .invalidRequest(reason: "This review has no pull or merge request.")))
        let foreign = ReviewDraftSessionID.localChanges(worktreeID: "other", worktreePath: repo, scope: .all).rawValue
        #expect(try await fixture.request(.mutateReviewThread(
            worktree: ref, sessionID: foreign, threadID: "t1", kind: .resolve, body: nil
        )) == .failure(error: .notFound(what: "review \(foreign)")))
        #expect(provider.threadMutations.count == 1)
    }

    /// A client builds the local-changes id from the worktree path it was
    /// shown, which can reach the stored one through a symlink: it still
    /// names the host's own review.
    @Test func aLocalChangesIdBuiltFromAnotherPathToTheWorktreeNamesTheHostsReview() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, _) = try await fixture.mainWorktree()
        try "changed\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        // Not "/private": Linux Foundation's standardizedFileURL strips that prefix back off.
        let shown = URL(fileURLWithPath: "/mnt/link" + worktree.path.path)
        let clients = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: shown, scope: .all).rawValue
        let hosts = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all).rawValue
        #expect(clients != hosts)

        try await fixture.host.reviews.mutate(.add(
            fileID: DiffReviewFileID(namespace: "unstaged", path: "a.txt"), path: "a.txt", originalPath: nil, anchor: .file, body: "Why?"
        ), sessionID: clients, in: worktree, caller: .app)

        #expect(try fixture.host.reviews.read(clients, in: worktree).comments.map(\.bodyMarkdown) == ["Why?"])
        #expect(try fixture.host.reviews.read(hosts, in: worktree).comments.map(\.bodyMarkdown) == ["Why?"])
    }

    /// Saves draft `id` on line `line` of a.txt in review `session`.
    private static func saveDraft(_ id: String, line: Int, in session: ReviewDraftSessionID, to fixture: RepoFixture) throws {
        try fixture.core.reviewDrafts.save(ReviewDraftComment(
            id: id, sessionID: session, fileID: DiffReviewFileID(namespace: "github-pr", path: "a.txt"), path: "a.txt",
            side: .new, startLine: line, bodyMarkdown: "Why \(id)?", state: .active, createdAt: .distantPast, updatedAt: .distantPast
        ))
    }

    /// A worktree's commit review, with draft "theirs" on it.
    private static func commitReviewWithADraft(_ fixture: RepoFixture, worktree: Worktree) async throws -> ReviewDraftSessionID {
        guard case .success(let commit) = await fixture.host.reviews.open("HEAD", in: worktree, caller: .app) else {
            throw HostError.failed(message: "expected the commit review")
        }
        try saveDraft("theirs", line: 1, in: commit.record.target.draftSessionID, to: fixture)
        return commit.record.target.draftSessionID
    }

    /// A Mac publishes only its review's own drafts, at the head it showed,
    /// and each draft keeps what became of it.
    @Test func publishPostsTheSessionsDraftsAtTheHeadTheMacShowed() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let provider = FakeReviewProvider(kind: .github)
        let rawSession = try await fixture.openPullRequestReview(provider)
        let session = try #require(ReviewDraftSessionID(rawValue: rawSession))
        try Self.saveDraft("a", line: 1, in: session, to: fixture)
        try Self.saveDraft("b", line: 2, in: session, to: fixture)
        let commit = try await Self.commitReviewWithADraft(fixture, worktree: worktree)
        let theirs = try fixture.core.reviewDrafts.load(sessionID: commit)
        let result = ProviderReviewPublishResult(
            published: [ProviderReviewPublishedComment(localDraftID: "a", providerThreadID: "t1", providerCommentID: "c1", providerURL: nil)],
            failed: [ProviderReviewFailedComment(localDraftID: "b", message: "outdated")],
            refreshedRequest: ShepherdFixtures.request(), warnings: ["GitHub dropped the approval."]
        )
        provider.publishResult = result
        let subscription = fixture.host.subscribe()

        #expect(try await fixture.request(.publishReview(
            worktree: ref, sessionID: rawSession,
            publish: HostReviewPublish(decision: .comment, body: "", draftIDs: nil, headSHA: "aaaaaaa")
        )) == .reviewPublished(result: result))
        #expect(provider.publishes.count == 1)
        #expect(provider.publishes.first?.reviewRequest.headSHA == "aaaaaaa")
        #expect(provider.publishes.first?.comments.map(\.localDraftID) == ["a", "b"])
        let stored = try fixture.core.reviewDrafts.load(sessionID: session)
        #expect(stored.first { $0.id == "a" }?.providerPublish?.threadID == "t1")
        let b = try #require(stored.first { $0.id == "b" })
        #expect(b.providerError?.message == "outdated")
        #expect(b.state == .active)
        #expect(try fixture.core.reviewDrafts.load(sessionID: commit) == theirs)
        #expect(await fixture.events(of: subscription).contains(.reviewsChanged(worktreeID: worktree.id)))
    }

    /// A publish with nothing of its own review to post never reaches the provider.
    @Test(arguments: [
        (["theirs"], "aaaaaaa", "The selected draft is no longer publishable."),
        (nil, "aaaaaaa", "There are no publishable draft comments for a comment review."),
        (nil, "HEAD; rm", "The head commit must be a commit SHA."),
    ] as [([String]?, String, String)])
    func publishRefusalsReachNoProvider(draftIDs: [String]?, headSHA: String, reason: String) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let provider = FakeReviewProvider(kind: .github)
        let rawSession = try await fixture.openPullRequestReview(provider)
        _ = try await Self.commitReviewWithADraft(fixture, worktree: worktree)

        #expect(try await fixture.request(.publishReview(
            worktree: ref, sessionID: rawSession,
            publish: HostReviewPublish(decision: .comment, body: "", draftIDs: draftIDs, headSHA: headSHA)
        )) == .failure(error: .invalidRequest(reason: reason)))
        #expect(provider.publishes.isEmpty)
    }

    /// A second publish of a review is refused while the first runs, so no
    /// draft posts twice.
    @Test func aReviewPublishesOnceWhileAPublishIsInFlight() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        _ = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let provider = FakeReviewProvider(kind: .github)
        provider.holdsPublish = true
        let rawSession = try await fixture.openPullRequestReview(provider)
        try Self.saveDraft("a", line: 1, in: try #require(ReviewDraftSessionID(rawValue: rawSession)), to: fixture)
        func publish(_ draftIDs: [String]?) async throws -> ProviderReviewPublishResult {
            try await fixture.host.reviews.publish(
                HostReviewPublish(decision: .comment, body: "", draftIDs: draftIDs, headSHA: "aaaaaaa"),
                sessionID: rawSession, in: worktree, caller: .app
            )
        }

        let first = Task { try await publish(nil) }
        try await eventually { await MainActor.run { provider.releasePublish != nil } }
        await #expect(throws: HostError.invalidRequest(reason: "This review is already being published.")) {
            try await publish(["a"])
        }
        // An edit would be marked published with the body the provider never got.
        for mutation in [HostReviewMutation.edit(commentID: "a", body: "later"), .delete(commentID: "a")] {
            await #expect(throws: HostError.invalidRequest(reason: "This review is being published. Try again when it finishes.")) {
                try await fixture.host.reviews.mutate(mutation, sessionID: rawSession, in: worktree, caller: .app)
            }
        }
        provider.releasePublish?.resume()
        #expect(try await first.value.published.map(\.localDraftID) == ["a"])
        await #expect(throws: HostError.invalidRequest(reason: "The selected draft is no longer publishable.")) {
            try await publish(["a"])
        }
        #expect(provider.publishes.count == 1)
    }

    /// Comments on a renamed file of a pull or merge request keep the path it
    /// had before where the provider publishes against it, and a Mac files
    /// them on the review's own files.
    @Test(arguments: [CodeHostKind.github, .gitlab])
    func commentsOnAPullRequestReviewKeepTheirOriginalPath(_ kind: CodeHostKind) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        try "b\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let provider = FakeReviewProvider(kind: kind)
        provider.diff = "diff --git a/old.txt b/a.txt\nsimilarity index 50%\nrename from old.txt\nrename to a.txt\n"
            + "--- a/old.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n"
        let rawSession = try await fixture.openPullRequestReview(provider)
        let session = try #require(ReviewDraftSessionID(rawValue: rawSession))

        _ = await fixture.host.reviews.addComment(
            origin: worktree, path: "a.txt", startLine: 1, endLine: nil, side: nil, body: "Why?",
            sessionID: rawSession, projectWorktrees: [worktree]
        )
        #expect(try fixture.core.reviewDrafts.load(sessionID: session).map(\.originalPath)
            == [kind == .gitlab ? "old.txt" : nil])

        let namespace = kind == .github ? "github-pr" : "gitlab-mr"
        func add(_ namespace: String) async throws -> HostResponse {
            try await fixture.request(.mutateReview(worktree: ref, sessionID: rawSession, mutation: .add(
                fileID: DiffReviewFileID(namespace: namespace, path: "a.txt"), path: "a.txt", originalPath: "old.txt",
                anchor: .line(side: .new, startLine: 1, endLine: nil, selectedText: nil), body: "From the Mac"
            )))
        }
        #expect(try await add(namespace) == .done)
        #expect(try await add("commit") == .failure(error: .invalidRequest(reason: "this review has no commit files")))
        let mac = try fixture.core.reviewDrafts.load(sessionID: session).filter { $0.bodyMarkdown == "From the Mac" }
        #expect(mac.map(\.fileID.namespace) == [namespace])
        #expect(mac.map(\.effectiveAuthor) == [.user])
    }

    /// Local changes are listed, never saved, once an agent comments on them;
    /// finishing them saves the one record the list then shows instead.
    @Test func theListSynthesizesLocalChangesOnceItHasComments() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        try "changed\n".write(to: repo.appendingPathComponent(".alas/scripts/hello.sh"), atomically: true, encoding: .utf8)
        func reviews() async throws -> [HostReviewSummary] {
            guard case .reviews(let reviews) = try await fixture.request(.listReviews(worktree: ref)) else {
                Issue.record("expected reviews")
                return []
            }
            return reviews
        }

        #expect(try await reviews() == [])
        _ = await fixture.host.reviews.addComment(
            origin: worktree, path: ".alas/scripts/hello.sh", startLine: 1, endLine: nil, side: nil, body: "Why?",
            sessionID: nil, projectWorktrees: [worktree]
        )
        let listed = try await reviews()
        #expect(listed.map(\.record.target.kind) == [.localChanges])
        #expect(listed.first?.openCommentCount == 1)
        #expect(listed.first?.sessionID
            == ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all).rawValue)
        #expect(try fixture.core.reviewSessions.list(worktreeID: worktree.id) == [])

        _ = fixture.host.reviews.finish(origin: worktree, sessionID: nil, verdict: .approve, summary: "ok", projectWorktrees: [worktree])
        #expect(try await reviews().map(\.record.verdict?.verdict) == [.approve])
        guard case .success = await fixture.host.reviews.open("HEAD", in: worktree, caller: .app) else {
            Issue.record("expected the commit review opened")
            return
        }
        #expect(try await reviews().map(\.record.target.kind) == [.commit, .localChanges])
    }

    enum ReplyPath: CaseIterable {
        case reply, resolveWithReply, bareResolve
    }

    /// An agent's answer to a review comment notices the Mac with its
    /// review; resolving without a word does not.
    @Test(arguments: ReplyPath.allCases)
    func agentRepliesNoticeTheMacWithTheirReview(_ path: ReplyPath) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, _) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        try "changed\n".write(to: repo.appendingPathComponent(".alas/scripts/hello.sh"), atomically: true, encoding: .utf8)
        _ = await fixture.host.reviews.addComment(
            origin: worktree, path: ".alas/scripts/hello.sh", startLine: 1, endLine: nil, side: nil, body: "Why?",
            sessionID: nil, projectWorktrees: [worktree]
        )
        let comment = try #require(try fixture.core.reviewDrafts.loadAll().first)
        let subscription = fixture.host.subscribe()

        switch path {
        case .reply:
            _ = fixture.host.reviews.reply(origin: worktree, commentID: comment.id, body: "Because.", projectWorktrees: [worktree])
        case .resolveWithReply:
            _ = fixture.host.reviews.resolve(
                origin: worktree, commentID: comment.id, reply: "Because.", reopen: false, projectWorktrees: [worktree]
            )
        case .bareResolve:
            _ = fixture.host.reviews.resolve(origin: worktree, commentID: comment.id, reply: nil, reopen: false, projectWorktrees: [worktree])
        }

        let notices = await fixture.worktreeNotices(of: subscription)
        #expect(notices.map { [$0.worktreeID, $0.title, $0.body, $0.reviewSessionID] } == (path == .bareResolve ? [] : [
            [worktree.id, "Agent replied to review feedback", "Because.", comment.sessionID.rawValue],
        ]))
    }

    /// Only opening a review that wasn't open notices the Mac.
    @Test func anAgentOpeningAReviewNoticesTheMac() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        _ = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let subscription = fixture.host.subscribe()

        var opened: OpenedReview?
        for _ in 0..<2 {
            guard case .success(let review) = await fixture.host.reviews.open("HEAD", in: worktree, caller: .app) else {
                Issue.record("expected the commit review opened")
                return
            }
            opened = review
            fixture.host.reviews.openLocalChanges(in: worktree)
        }

        let commit = try #require(opened)
        let localChanges = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all)
        let notices = await fixture.worktreeNotices(of: subscription)
        #expect(notices.map { [$0.worktreeID, $0.title, $0.body, $0.reviewSessionID] } == [
            [worktree.id, "Agent opened a review", commit.label, commit.record.target.draftSessionID.rawValue],
            [worktree.id, "Agent opened a review", "local changes", localChanges.rawValue],
        ])
    }

    /// A comment whose file no longer differs still belongs to its review.
    @Test func aReviewReadsEveryCommentOfItsSession() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        try "changed\n".write(to: repo.appendingPathComponent(".alas/scripts/hello.sh"), atomically: true, encoding: .utf8)
        _ = await fixture.host.reviews.addComment(
            origin: worktree, path: ".alas/scripts/hello.sh", startLine: 1, endLine: nil, side: nil, body: "Why?",
            sessionID: nil, projectWorktrees: [worktree]
        )
        #expect(try await Process.git(["checkout", "--", ".alas/scripts/hello.sh"], cwd: repo).exitCode == 0)
        let target = ReviewSessionTarget.localChanges(worktreeID: worktree.id, repositoryPath: worktree.path, scope: .all)
        let sessionID = target.draftSessionID.rawValue
        // The latest delivered send of a comment marks it; a failed one doesn't.
        let commentID = try #require(fixture.core.reviewDrafts.load(sessionID: target.draftSessionID).first?.id)
        let handoffs = [(2, "Codex", ReviewFeedbackHandoffStatus.addressed), (3, "Gemini", .failed), (1, "Claude", .sent)].map {
            ReviewFeedbackHandoff(id: "h\($0.0)", sessionID: target.id, commentIDs: [commentID],
                                  target: .newChat(agentID: $0.1, title: $0.1), createdAt: Date(timeIntervalSince1970: Double($0.0)),
                                  promptRevision: "", status: $0.2)
        }
        try fixture.core.reviewSessions.save(ReviewSessionRecord(id: target.id, target: target, handoffs: handoffs,
                                                                 createdAt: Date(), updatedAt: Date()))

        guard case .review(let review) = try await fixture.request(.readReview(worktree: ref, sessionID: sessionID)) else {
            Issue.record("expected the review")
            return
        }
        #expect(review.comments.map(\.bodyMarkdown) == ["Why?"])
        #expect(review.summary.openCommentCount == 1)
        #expect(review.sent == [commentID: HostReviewSent(title: "Codex", at: Date(timeIntervalSince1970: 2))])
        let foreign = ReviewDraftSessionID.localChanges(worktreeID: "other", worktreePath: repo, scope: .all).rawValue
        for unknown in ["nope", foreign] {
            #expect(try await fixture.request(.readReview(worktree: ref, sessionID: unknown))
                == .failure(error: .notFound(what: "review \(unknown)")))
        }
    }

    /// A Mac may start a local-changes review, of any scope, before it is
    /// listed: it reads with no comments, and reading saves nothing.
    @Test(arguments: [ReviewDraftLocalChangesScope.all, .staged, .unstaged])
    func theUnlistedLocalChangesReviewReadsEmpty(scope: ReviewDraftLocalChangesScope) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (_, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let sessionID = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: scope).rawValue

        guard case .review(let review) = try await fixture.request(.readReview(worktree: ref, sessionID: sessionID)) else {
            Issue.record("expected the review")
            return
        }
        #expect(review.summary.sessionID == sessionID)
        #expect(review.comments.isEmpty)
        #expect(try fixture.core.reviewSessions.list(worktreeID: worktree.id).isEmpty)
        #expect(try fixture.host.reviews.list(in: worktree).isEmpty)
    }

    /// With a path both staged and unstaged, an agent's comment goes to the
    /// unstaged side; a Mac's stays on the side it was filed on, and only on
    /// a side its review has: not a commit's, nor a stage the file lacks.
    @Test(arguments: [
        (false, "staged", true, true), (false, "unstaged", true, true), (false, "commit", true, false),
        (true, "unstaged", true, false), (false, "staged", false, false),
    ])
    func aMacCommentKeepsTheStageItWasFiledOn(commitReview: Bool, namespace: String, alsoStaged: Bool, accepted: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        let file = repo.appendingPathComponent("a.txt")
        if alsoStaged {
            try "one\n".write(to: file, atomically: true, encoding: .utf8)
            _ = try await Process.git(["add", "a.txt"], cwd: repo)
        }
        try "two\n".write(to: file, atomically: true, encoding: .utf8)
        var session = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all)
        if commitReview {
            guard case .success(let opened) = await fixture.host.reviews.open("HEAD", in: worktree, caller: .app) else {
                Issue.record("expected the commit review opened")
                return
            }
            session = opened.record.target.draftSessionID
        }

        let response = try await fixture.request(.mutateReview(worktree: ref, sessionID: session.rawValue, mutation: .add(
            fileID: DiffReviewFileID(namespace: namespace, path: "a.txt"), path: "a.txt", originalPath: nil,
            anchor: .line(side: .new, startLine: 1, endLine: nil, selectedText: nil), body: "Why?"
        )))

        let stored = try fixture.core.reviewDrafts.load(sessionID: session)
        if accepted {
            #expect(response == .done)
            #expect(stored.map(\.fileID) == [DiffReviewFileID(namespace: namespace, path: "a.txt")])
            #expect(stored.map(\.effectiveAuthor) == [.user])
        } else {
            guard case .failure(.invalidRequest) = response else {
                Issue.record("expected a refusal, got \(response)")
                return
            }
            #expect(stored.isEmpty)
        }
    }

    /// A Mac names the review it acts in; a comment of another review, or of
    /// another worktree's, is not found, and only line and file comments of
    /// bounded size are filed.
    @Test func macMutationsStayInsideTheirReview() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        try "changed\n".write(to: repo.appendingPathComponent(".alas/scripts/hello.sh"), atomically: true, encoding: .utf8)
        let local = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all)
        func add(_ anchor: ReviewDraftCommentAnchor, body: String = "Why?") async throws -> HostResponse {
            try await fixture.request(.mutateReview(worktree: ref, sessionID: local.rawValue, mutation: .add(
                fileID: DiffReviewFileID(namespace: "unstaged", path: ".alas/scripts/hello.sh"),
                path: ".alas/scripts/hello.sh", originalPath: nil, anchor: anchor, body: body
            )))
        }
        #expect(try await add(.file) == .done)
        let comment = try #require(try fixture.core.reviewDrafts.load(sessionID: local).first)
        guard case .success(let opened) = await fixture.host.reviews.open("HEAD", in: worktree, caller: .app) else {
            Issue.record("expected the commit review opened")
            return
        }
        let foreign = ReviewDraftSessionID.localChanges(worktreeID: "other", worktreePath: repo, scope: .all)
        var theirs = comment
        theirs.id = "theirs"
        theirs.sessionID = foreign
        try fixture.core.reviewDrafts.save(theirs)

        for (sessionID, commentID, missing) in [
            (opened.record.target.draftSessionID.rawValue, comment.id, "review comment \(comment.id)"),
            (local.rawValue, "nope", "review comment nope"),
            (local.rawValue, "theirs", "review comment theirs"),
            (foreign.rawValue, "theirs", "review \(foreign.rawValue)"),
        ] {
            #expect(try await fixture.request(.mutateReview(
                worktree: ref, sessionID: sessionID, mutation: .edit(commentID: commentID, body: "Edited")
            )) == .failure(error: .notFound(what: missing)))
        }
        #expect(try await add(.image(side: .new, normalizedX: 0, normalizedY: 0))
            == .failure(error: .invalidRequest(reason: "Only file and line comments can be added from a paired Mac.")))
        guard case .failure(.invalidRequest) = try await add(.file, body: String(repeating: "x", count: 1 << 20)) else {
            Issue.record("expected an oversized comment refused")
            return
        }
        #expect(try fixture.core.reviewDrafts.load(sessionID: local).map(\.bodyMarkdown) == ["Why?"])
        #expect(try fixture.core.reviewDrafts.find(commentID: "theirs")?.bodyMarkdown == "Why?")
    }

    @Test func macMutationsActAsTheUser() async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (repo, ref) = try await fixture.mainWorktree()
        let worktree = try #require(fixture.core.projects.worktrees(projectId: fixture.projectID).first)
        try "changed\n".write(to: repo.appendingPathComponent(".alas/scripts/hello.sh"), atomically: true, encoding: .utf8)
        let session = ReviewDraftSessionID.localChanges(worktreeID: worktree.id, worktreePath: worktree.path, scope: .all)
        func mutate(_ mutation: HostReviewMutation) async throws -> HostResponse {
            try await fixture.request(.mutateReview(worktree: ref, sessionID: session.rawValue, mutation: mutation))
        }
        for line in [1, 2] {
            #expect(try await mutate(.add(
                fileID: DiffReviewFileID(namespace: "unstaged", path: ".alas/scripts/hello.sh"),
                path: ".alas/scripts/hello.sh", originalPath: nil,
                anchor: .line(side: .new, startLine: line, endLine: nil, selectedText: nil), body: "Line \(line)"
            )) == .done)
        }
        let ids = try fixture.core.reviewDrafts.load(sessionID: session).sorted { $0.startLine < $1.startLine }.map(\.id)
        func comment(_ id: String) throws -> ReviewDraftComment? { try fixture.core.reviewDrafts.find(commentID: id) }

        #expect(try await mutate(.edit(commentID: ids[0], body: "Edited")) == .done)
        #expect(try comment(ids[0])?.bodyMarkdown == "Edited")
        #expect(try await mutate(.resolve(commentID: ids[0])) == .done)
        #expect(try comment(ids[0])?.state == .resolved)
        #expect(try comment(ids[0])?.resolvedBy == .user)
        guard case .failure(.invalidRequest) = try await mutate(.edit(commentID: ids[0], body: "Again")) else {
            Issue.record("expected editing a resolved comment refused")
            return
        }
        #expect(try await mutate(.dismiss(commentID: ids[1])) == .done)
        #expect(try comment(ids[1])?.state == .dismissed)
        #expect(try await mutate(.delete(commentID: ids[1])) == .done)
        guard case .review(let review) = try await fixture.request(.readReview(worktree: ref, sessionID: session.rawValue)) else {
            Issue.record("expected the review")
            return
        }
        #expect(review.comments.map(\.id) == [ids[0]])
    }

    /// A host over a real repository, persisting to a scratch directory,
    /// whose sessions talk to a scripted agent.
    @MainActor
    private struct RepoFixture {
        let root: URL
        let projectsFile: URL
        let core: AlasCoreContext
        let host: AlasHost
        let connection: HostProtocolConnection
        let client = Client()
        let agent = ACPMockClient()
        let projectID: String
        /// With `aheadOfOrigin`, `main`'s three commits `origin/main` lacks, bottom-up.
        let aheadSHAs: [String]

        init(
            environment: (any AlasHostEnvironment)? = nil, aheadOfOrigin: Bool = false,
            checkpointGit: any CheckpointGitRunning = WorktreeStateSnapshotter.live.git,
            restoreFaults: CheckpointRestoreFaultInjector = .none
        ) async throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-remove-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let repo = root.appendingPathComponent("repo")
            if aheadOfOrigin {
                aheadSHAs = try await GitTemplate.repositoryAheadOfOrigin(at: repo)
            } else {
                try await GitTemplate.repository(at: repo)
                aheadSHAs = []
            }
            projectsFile = root.appendingPathComponent("projects.json")
            let agent = self.agent
            agent.script(method: "initialize") { _ in Data(#"{"protocolVersion":1,"sessionCapabilities":{}}"#.utf8) }
            agent.script(method: "session/new") { _ in Data(#"{"sessionId":"agent-1"}"#.utf8) }
            agent.script(method: "session/prompt") { _ in Data("null".utf8) }
            let database = root.appendingPathComponent("sessions.sqlite")
            // The checkpoint store refuses a root reached through a symlink, as `/var` is.
            let realRoot = try #require(realpath(root.path, nil))
            defer { free(realRoot) }
            let checkpointsRoot = URL(fileURLWithPath: String(cString: realRoot)).appendingPathComponent("checkpoints")
            core = AlasCoreContext(
                projects: ProjectsManager(persistedProjects: []),
                projectsFile: projectsFile,
                runHistoryStore: nil,
                workspaceStore: WorkspaceStore(url: root.appendingPathComponent("workspaces.json")),
                attentionStore: .scratch(),
                makeSessionManager: { owner, worktree in
                    ACPSessionManager(
                        worktreeId: worktree.id,
                        worktreePath: worktree.path.path,
                        owner: owner,
                        persistence: ACPSessionPersistence(path: database.path),
                        setupEvaluator: { _ in .ready },
                        connectionFactory: { _, _, _ in ACPConnection(client: agent) }
                    )
                },
                environment: environment ?? HeadlessHostEnvironment(),
                orchestrationPersistence: ACPOrchestrationPersistence(path: root.appendingPathComponent("orchestration.sqlite").path),
                reviewDrafts: ReviewDraftCommentStore(url: root.appendingPathComponent("review-drafts.json")),
                reviewSessions: ReviewSessionStore(url: root.appendingPathComponent("review-sessions.json")),
                checkpoints: WorktreeCheckpointService(
                    store: .init(root: checkpointsRoot), snapshotter: .init(git: checkpointGit), restoreFaultInjector: restoreFaults
                )
            )
            host = AlasHost(core: core)
            connection = HostProtocolServer(host: host).connect(caller: .localUser(uid: 501), send: client.receive)
            projectID = try await host.projects.add(path: repo, displayName: "repo", icon: .default(), caller: .app).id
        }

        /// A connection for a paired Mac with `access`.
        func delegationPeer(access: RemoteDeviceAgentAccess) throws -> (connection: HostProtocolConnection, client: Client) {
            let server = HostProtocolServer(host: host)
            server.delegationPairing = RemotePairingService(store: MemoryDeviceStore(devices: [RemoteDevice(
                id: "s1", name: "s1", tokenHash: "s1", createdAt: .distantPast, lastSeenAt: nil, kind: .alasInstance,
                peerServerId: "s1", agentAccess: access, peerPublicKey: "key-s1"
            )]))
            let client = Client()
            return (server.connect(caller: .remotePeer(deviceID: "s1"), send: client.receive), client)
        }

        /// The project's main checkout, on `main`, with a committer set.
        func mainWorktree() async throws -> (URL, WorktreeRef) {
            let worktree = try #require(core.projects.worktrees(projectId: projectID).first)
            for (key, value) in [("user.name", "Test"), ("user.email", "test@example.com")] {
                _ = try await Process.git(["config", key, value], cwd: worktree.path)
            }
            return (worktree.path, WorktreeRef(projectID: projectID, path: worktree.path.path))
        }

        /// The main checkout stopped mid-rebase by a pull whose upstream
        /// changed hello.sh to "theirs" against a local "ours". The worktree
        /// stays listed on `main`; nothing relists it.
        func stopPullOnConflicts() async throws -> (URL, WorktreeRef) {
            let (repo, ref) = try await mainWorktree()
            let origin = root.appendingPathComponent("origin")
            try await GitTemplate.repository(at: origin)
            for (directory, contents) in [(origin, "theirs\n"), (repo, "ours\n")] {
                try contents.write(to: directory.appendingPathComponent(".alas/scripts/hello.sh"), atomically: true, encoding: .utf8)
                let commit = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-am", contents]
                #expect(try await Process.git(commit, cwd: directory).exitCode == 0)
            }
            for arguments in [["remote", "add", "origin", origin.path], ["fetch", "-q", "origin"], ["branch", "-q", "--set-upstream-to=origin/main"]] {
                #expect(try await Process.git(arguments, cwd: repo).exitCode == 0)
            }
            #expect(try await request(.mutateWorktree(worktree: ref, branch: "main", change: .pull))
                == .failure(error: .failed(message: "Pull stopped on conflicts; resolve them, then continue.")))
            return (repo, ref)
        }

        /// Commits `.alas/hooks/<event>.sh` to the main checkout; returns its trust hash.
        func commitHook(_ event: RepoHookEvent, _ script: String) async throws -> String {
            let (repo, _) = try await mainWorktree()
            let file = repo.appendingPathComponent(event.relativePath)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(script.utf8).write(to: file)
            _ = try await Process.git(["add", event.relativePath], cwd: repo)
            _ = try await Process.git(["commit", "-q", "-m", "Add hook"], cwd: repo)
            return RepoHookTrust.hash(event: event, bytes: Data(script.utf8))
        }

        /// Creates `topic` from `main` for a paired Mac, inside the fixture
        /// rather than under the real home, with a stub session. The branch
        /// gets the host's naming, `feature/topic` by default.
        func createForPeer(
            _ consent: RepoHookConsent?, base: String = "main", branch: String = "topic"
        ) async -> RemoteCreateWorktreeSessionResult {
            core.worktreeDestinationPreparer = { [root] _, destination in
                root.appendingPathComponent(destination.lastPathComponent)
            }
            host.remoteSessionCreator = { _ in .success(RemoteSessionSummary(id: "s", title: "", agentId: "a", status: "idle", canDrive: true)) }
            return await host.remoteCreateWorktreeSession(
                RemoteWorktreeSessionCreation(projectID: projectID, base: base, branch: branch, agentID: "a", repoHook: consent),
                caller: .remotePeer(deviceID: "d"))
        }

        /// The events `subscription` has received so far.
        func events(of subscription: HostSubscription) async -> [HostEvent] {
            let marker = HostEvent.worktreeNotice(HostWorktreeNotice(id: UUID(), worktreeID: "", title: nil, body: ""))
            host.noteAttention([marker])
            var events: [HostEvent] = []
            while let batch = await subscription.next() {
                events += batch
                if events.contains(marker) { break }
            }
            return events.filter { $0 != marker }
        }

        /// The worktree notices `subscription` has received so far.
        func worktreeNotices(of subscription: HostSubscription) async -> [HostWorktreeNotice] {
            await events(of: subscription).compactMap { if case .worktreeNotice(let notice) = $0 { notice } else { nil } }
        }

        /// Adds an `origin` of `provider`'s kind, installs `provider` for it,
        /// and opens PR/MR 7 as an agent would; returns the session id.
        func openPullRequestReview(_ provider: FakeReviewProvider) async throws -> String {
            let (repo, _) = try await mainWorktree()
            let host = provider.kind == .github ? "github.com" : "gitlab.com"
            _ = try await Process.git(["remote", "add", "origin", "https://\(host)/acme/app.git"], cwd: repo)
            core.codeHostProviders = CodeHostProviderRegistry(providers: [provider.kind: provider])
            let worktree = try #require(core.projects.worktrees(projectId: projectID).first)
            switch await self.host.reviews.open("7", in: worktree, caller: .app) {
            case .success(let opened): return opened.record.target.draftSessionID.rawValue
            case .failure(let failure): throw HostError.failed(message: failure.message)
            }
        }

        /// The version a Mac reads `path` at.
        func fileVersion(_ path: String, in ref: WorktreeRef) async throws -> WorktreeFileVersion {
            let response = try await request(.readWorktree(worktree: ref, read: .file(path: path)))
            guard case .worktreeRead(.fileContents(_, _, _, _, let version?)) = response else {
                throw HostError.failed(message: "\(response)")
            }
            return version
        }

        func request(_ request: HostRequest) async throws -> HostResponse {
            let id = client.messages.count + 1
            await connection.receive(HostClientMessage(id: id, request: request))
            guard case .response(id, let result) = client.messages.last else {
                throw HostError.invalidRequest(reason: "no response to \(id)")
            }
            return result
        }

        /// A manual checkpoint of the listed worktree at `ref`, taken as a Mac takes it.
        func checkpoint(_ label: String, in ref: WorktreeRef) async throws -> WorktreeCheckpointManifest {
            let branch = try #require(core.projects.worktrees(projectId: ref.projectID).first { $0.path.path == ref.path }).branch
            let response = try await request(.mutateWorktree(worktree: ref, branch: branch, change: .createCheckpoint(label: label)))
            guard case .checkpointManifest(let manifest) = response else { throw HostError.failed(message: "\(response)") }
            return manifest
        }

        func restorePreview(_ id: CheckpointID, in ref: WorktreeRef) async throws -> CheckpointRestorePreview {
            let response = try await request(.checkpointRestorePreview(worktree: ref, id: id, groupIDs: nil))
            guard case .checkpointRestorePreview(let preview) = response else { throw HostError.failed(message: "\(response)") }
            return preview
        }

        /// Another Mac on this host, subscribed to `fileChanged`.
        func fileFollower() async throws -> Mac {
            let client = Client()
            let mac = Mac(connection: HostProtocolServer(host: host).connect(caller: .localUser(uid: 501), send: client.receive), client: client)
            #expect(await mac.request(.subscribeAccepting(after: try await host.snapshot().cursor, events: ["fileChanged"])) == .subscribed)
            return mac
        }

        func tearDown() {
            connection.close()
            core.sessionManagers.values.forEach { $0.shutdownBackgroundTasks() }
            // Off the main actor: deleting a repository takes long enough
            // that, across this suite, it starves other main-actor suites
            // past their `eventually` deadlines.
            BlockingWork.detach { [root] in try? FileManager.default.removeItem(at: root) }
        }
    }

    /// Forgetting a Mac revokes the token it uses here, so only the local user
    /// may: never a paired device, which a stolen one could use to keep a peer.
    /// Access is the target's consent, so only the local user sets it, and it
    /// acts on the inbound device the peer record names.
    @Test(arguments: [true, false])
    func settingPeerAgentAccessActsOnItsDeviceOnlyForTheLocalUser(isLocalUser: Bool) async throws {
        let fixture = try Fixture()
        let peer = RemotePeer(
            id: "peer-1", serverId: "mac-1", name: "Laptop", origins: [], token: "t", localDeviceId: "device-1", addedAt: .distantPast
        )
        let unpaired = RemotePeer(
            id: "peer-2", serverId: "mac-2", name: "Desk", origins: [], token: "t", addedAt: .distantPast
        )
        let device = RemoteDevice(
            id: "device-1", name: "Laptop", tokenHash: "h", createdAt: .distantPast, lastSeenAt: nil,
            kind: .alasInstance, peerServerId: "mac-1", peerPublicKey: "key-mac-1"
        )
        let pairing = RemotePairingService(store: MemoryDeviceStore(devices: [device]))
        fixture.server.remotePeers = RemotePeerManager(
            store: MemoryPeerStore(peers: [peer, unpaired]), pairing: pairing, localIdentity: { .init(serverId: "", name: "", origins: []) }
        )
        let client = Client()
        let caller: HostCaller = isLocalUser ? .localUser(uid: 501) : .remotePeer(deviceID: "device-1")
        let connection = fixture.server.connect(caller: caller, send: client.receive)

        await connection.receive(HostClientMessage(id: 1, request: .setPeerAgentAccess(peerID: "peer-1", access: .ask)))
        await connection.receive(HostClientMessage(id: 2, request: .setPeerAgentAccess(peerID: "peer-2", access: .ask)))
        await connection.receive(HostClientMessage(id: 3, request: .listPeers))

        if isLocalUser {
            #expect(pairing.device(id: "device-1")?.agentAccess == .ask)
            guard case .response(_, .failure(let refusal))? = client.messages.dropFirst().first else {
                Issue.record("expected a refusal for a peer with no device, got \(client.messages)")
                return
            }
            #expect("\(refusal)".contains("Pair"))
            guard case .response(_, .peers(let listed))? = client.messages.last else {
                Issue.record("expected peers, got \(client.messages)")
                return
            }
            #expect(listed.map(\.agentAccess) == [.ask, nil])
        } else {
            #expect(pairing.device(id: "device-1")?.agentAccess == .off)
            #expect(client.messages.count == 3)
            #expect(client.messages.allSatisfy { if case .response(_, .failure) = $0 { true } else { false } })
        }
    }

    /// Terminals give a shell, so only the local user lets a browser open
    /// them: never a paired device, which a stolen browser token could use.
    @Test(arguments: [true, false])
    func lettingABrowserOpenTerminalsIsOnlyForTheLocalUser(isLocalUser: Bool) async throws {
        let fixture = try Fixture()
        let browser = RemoteDevice(id: "browser-1", name: "Firefox", tokenHash: "h", createdAt: .distantPast, lastSeenAt: nil)
        let pairing = RemotePairingService(store: MemoryDeviceStore(devices: [browser]))
        fixture.server.remotePairing = pairing
        let client = Client()
        let caller: HostCaller = isLocalUser ? .localUser(uid: 501) : .remotePeer(deviceID: "browser-1")
        let connection = fixture.server.connect(caller: caller, send: client.receive)

        await connection.receive(HostClientMessage(id: 1, request: .setBrowserTerminals(deviceID: "browser-1", allowed: true)))
        await connection.receive(HostClientMessage(id: 2, request: .listBrowsers))

        #expect(pairing.device(id: "browser-1")?.allowsTerminals == isLocalUser)
        if isLocalUser {
            guard case .response(_, .browsers(let listed))? = client.messages.last else {
                Issue.record("expected browsers, got \(client.messages)")
                return
            }
            #expect(listed.map(\.allowsTerminals) == [true])
        } else {
            #expect(client.messages.allSatisfy { if case .response(_, .failure) = $0 { true } else { false } })
        }
    }

    @Test(arguments: [true, false])
    func forgettingAPeerRevokesItsDeviceOnlyForTheLocalUser(isLocalUser: Bool) async throws {
        let fixture = try Fixture()
        let peer = RemotePeer(
            id: "peer-1", serverId: "mac-1", name: "Laptop", origins: ["http://laptop:1"], token: "t", addedAt: .distantPast
        )
        let device = RemoteDevice(
            id: "device-1", name: "Laptop", tokenHash: "h", createdAt: .distantPast, lastSeenAt: nil,
            kind: .alasInstance, peerServerId: "mac-1"
        )
        let peerStore = MemoryPeerStore(peers: [peer])
        let pairing = RemotePairingService(store: MemoryDeviceStore(devices: [device]))
        fixture.server.remotePeers = RemotePeerManager(
            store: peerStore, pairing: pairing, localIdentity: { .init(serverId: "", name: "", origins: []) }
        )
        let client = Client()
        let caller: HostCaller = isLocalUser ? .localUser(uid: 501) : .remotePeer(deviceID: "device-1")
        let connection = fixture.server.connect(caller: caller, send: client.receive)

        await connection.receive(HostClientMessage(id: 1, request: .forgetPeer(peerID: "peer-1")))

        if isLocalUser {
            #expect(client.messages == [.response(id: 1, result: .done)])
            #expect(peerStore.peers.isEmpty)
            #expect(pairing.devices.isEmpty)
        } else {
            guard case .response(_, .failure)? = client.messages.first else {
                Issue.record("expected a failure, got \(client.messages)")
                return
            }
            #expect(peerStore.peers == [peer])
            #expect(pairing.devices == [device])
        }
    }

    /// Pairing here redeems a code and hands that Mac a token for this host,
    /// so only someone at this host may start it. With Remote off or no address
    /// to advertise, the Mac could not pair back, and the refusal says why.
    @Test(arguments: [
        (HostCaller.remotePeer(deviceID: "d"), true, ["http://host:1"], "This host does not serve Mac peers."),
        (.localUser(uid: 501), false, ["http://host:1"], HostProtocolConnection.remoteOffRefusal),
        (.localUser(uid: 501), true, [], HostProtocolConnection.noAddressRefusal),
    ])
    func addPeerRefusesARemoteCallerAndAHostThatCantBePairedBack(caller: HostCaller, servesRemote: Bool, origins: [String], refusal: String) async throws {
        let fixture = try Fixture()
        let pairing = RemotePairingService(store: MemoryDeviceStore(devices: []))
        let peerStore = MemoryPeerStore(peers: [])
        fixture.server.remotePairing = servesRemote ? pairing : nil
        fixture.server.remotePeers = RemotePeerManager(
            store: peerStore, pairing: pairing, localIdentity: { .init(serverId: "host", name: "Host", origins: origins) }
        )
        let client = Client()
        let connection = fixture.server.connect(caller: caller, send: client.receive)

        await connection.receive(HostClientMessage(id: 1, request: .addPeer(link: "http://mac:1/?code=ABC&hosts=http%3A%2F%2Fmac%3A1")))

        #expect(client.messages == [.response(id: 1, result: .failure(error: .failed(message: refusal)))])
        #expect(peerStore.peers.isEmpty)
    }

    // MARK: Delegation

    @Test(arguments: [
        ("git@github.com:o/r.git", "github.com/o/r"),
        ("https://user:token@github.com/o/r.git", "github.com/o/r"),
        ("ssh://git@github.com:22/o/r", "github.com/o/r"),
        ("user:token@github.com:o/r.git", "github.com/o/r"),
        ("https://GitHub.com/group/sub/r/", "github.com/group/sub/r"),
        ("/local/path", nil as String?),
        ("../relative/path", nil),
        ("file:///srv/o/r.git", nil),
        ("https://github.com", nil),
    ])
    func normalizesRemotes(url: String, expected: String?) {
        #expect(GitRemoteIdentity.normalized(url) == expected)
    }

    /// A device that never proved its identity is refused in a type the source
    /// can act on, even for a child its claimed identity owns.
    @Test(arguments: [
        (HostCaller.app, HostError.failed(message: DelegationAPI.notAPeerRefusal)),
        (.cli, .failed(message: DelegationAPI.notAPeerRefusal)),
        (.session(id: "child"), .failed(message: DelegationAPI.notAPeerRefusal)),
        (.localUser(uid: 501), .failed(message: DelegationAPI.notAPeerRefusal)),
        (.remotePeer(deviceID: "browser"), .failed(message: DelegationAPI.notAPeerRefusal)),
        (.remotePeer(deviceID: "unknown"), .failed(message: DelegationAPI.notAPeerRefusal)),
        (.remotePeer(deviceID: "no-server-id"), .peerIdentityUnproven),
        (.remotePeer(deviceID: "s1-unproven"), .peerIdentityUnproven),
    ])
    func delegationIsRefusedForEveryCallerExceptAProvenPeerInstance(caller: HostCaller, refusal: HostError) async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "child", peer: "s1"))
        try fixture.seedSessions(["child"])

        for request in [
            HostDelegationRequest.discover(repository: nil), .start(fixture.start(child: "new")), .send(sessionID: "child", prompt: "Go"),
            .read(sessionID: "child", offset: nil, limit: nil, maxChars: nil), .status(sessionIDs: ["child"]),
            .interrupt(sessionID: "child"), .outbox(after: 0),
        ] {
            #expect(await fixture.ask(request, as: caller) == .failure(error: refusal), "\(request)")
        }
        #expect(try await fixture.persistence.delegation(childSessionId: "new") == nil)
        #expect(try await fixture.persistence.pendingMessages(targetSessionId: "child").isEmpty)
    }

    /// The gate reads the device that authenticated, so a token from before a
    /// re-pair must follow the access `peers list` shows for that Mac.
    @Test func turningAPeerOffRefusesItsOlderTokenToo() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        let peers = RemotePeerManager(
            store: MemoryPeerStore(peers: [RemotePeer(
                id: "p", serverId: "s1", name: "s1", origins: [], token: "t", localDeviceId: "s1-repaired", addedAt: .distantPast
            )]),
            pairing: fixture.pairing, localIdentity: { .init(serverId: "", name: "", origins: []) }
        )

        #expect(peers.setAgentAccess(.off, peerId: "p"))

        #expect(fixture.pairing.device(id: "s1")?.agentAccess == .off)
        #expect(fixture.pairing.device(id: "s2")?.agentAccess == .ask)
        let response = await fixture.ask(.start(fixture.start(child: "child")), as: .remotePeer(deviceID: "s1"))
        #expect(response == .failure(error: .failed(message: DelegationAPI.accessOffRefusal)))
    }

    /// A host that paired with this Mac inbound-only has no device here, so
    /// its consent lives on the record, which `peers list` and Settings read.
    /// Only a record pinned to a key can be allowed anything.
    @Test(arguments: [true, false])
    func consentForAPeerWithNoDeviceHereLivesOnItsRecord(pinned: Bool) {
        let store = MemoryPeerStore(peers: [RemotePeer(
            id: "p", serverId: "host", name: "Host", origins: [], token: "t", publicKey: pinned ? "key" : nil, addedAt: .distantPast
        )])
        let peers = RemotePeerManager(
            store: store, pairing: RemotePairingService(store: MemoryDeviceStore()),
            localIdentity: { .init(serverId: "", name: "", origins: []) }
        )

        #expect(peers.setAgentAccess(.ask, peerId: "p") == pinned)
        #expect(peers.summaries.first?.agentAccess == (pinned ? .ask : nil))
        #expect(store.peers.first?.agentAccess == (pinned ? .ask : nil))
        #expect(peers.setAgentAccess(.off, peerId: "p") == pinned)
        #expect(peers.summaries.first?.agentAccess == (pinned ? .off : nil))
    }

    @Test func startIsRefusedWhileOffAndNoSessionIsCreated() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }

        let response = await fixture.ask(.start(fixture.start(child: "child")), as: fixture.offPeer)

        #expect(response == .failure(error: .failed(message: DelegationAPI.accessOffRefusal)))
        #expect(try await fixture.persistence.delegation(childSessionId: "child") == nil)
    }

    /// Status needs no consent, so its cost is bounded for any paired Mac.
    @Test func statusRefusesMoreSessionsThanOneWaitMayName() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        let ids = (0...DelegationAPI.maxStatusSessions).map { "id-\($0)" }

        guard case .failure(.invalidRequest) = await fixture.ask(.status(sessionIDs: ids), as: fixture.offPeer) else {
            Issue.record("An oversized status was not refused")
            return
        }
        guard case .delegation(.status) = await fixture.ask(.status(sessionIDs: Array(ids.dropLast())), as: fixture.offPeer) else {
            Issue.record("A status of the most sessions allowed was refused")
            return
        }
    }

    /// The id comes from the peer, a sentinel is what marks a peer's parent,
    /// and a long id would stop its outbox entries fitting a frame.
    @Test(arguments: ["", "peer:s2", "a/b", "a b", "a\n", "caf\u{E9}", String(repeating: "x", count: DelegationAPI.maxChildIDLength + 1)])
    func startRefusesAChildIDThatCouldNotBeAChild(childID: String) async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }

        let response = await fixture.ask(.start(fixture.start(child: childID)), as: fixture.peer1)

        guard case .failure(.invalidRequest) = response else {
            Issue.record("\(response)")
            return
        }
        #expect(try await fixture.persistence.delegation(childSessionId: childID) == nil)
    }

    /// The target names the project and the worktree `startForPeer` looks up.
    @Test func startLooksUpTheWorktreeItsTargetNames() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        func refusal(_ ref: WorktreeRef, child: String = UUID().uuidString) async -> String? {
            var start = fixture.start(child: child)
            start.target = .worktree(ref)
            if case .failure(.failed(let message)) = await fixture.ask(.start(start), as: fixture.peer1) { return message }
            return nil
        }
        let listed = fixture.worktree.path.path
        let notListed = "The worktree is not listed, or is archived."

        #expect(await refusal(WorktreeRef(projectID: "other", path: listed)) == "The project is no longer available.")
        #expect(await refusal(WorktreeRef(projectID: "p", path: "/not/listed")) == notListed)
        let longest = String(repeating: "x", count: DelegationAPI.maxChildIDLength)
        #expect(await refusal(WorktreeRef(projectID: "p", path: "/not/listed"), child: longest) == notListed)
        #expect(await refusal(WorktreeRef(projectID: "p", path: listed)) != notListed)
    }

    /// Neither a child of another peer nor a local one can be told from a
    /// missing one.
    @Test func childOfAnotherPeerIsNotFound() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "theirs", peer: "s1"))
        try await fixture.persistence.insert(fixture.record(child: "local", parent: "local-parent"))
        try fixture.seedSessions(["theirs", "local"])

        for id in ["theirs", "local", "missing"] {
            for request in [
                HostDelegationRequest.send(sessionID: id, prompt: "Go"),
                .read(sessionID: id, offset: nil, limit: nil, maxChars: nil),
                .interrupt(sessionID: id),
            ] {
                #expect(await fixture.ask(request, as: fixture.peer2) == .failure(error: .session(refusal: .notFound)))
            }
        }
        #expect(try await fixture.persistence.pendingMessages(targetSessionId: "theirs").isEmpty)
    }

    /// One lost child does not cost a source the state of the others.
    @Test func statusReportsAnIDThisPeerDoesNotOwnAsGone() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "mine", peer: "s2"))
        try await fixture.persistence.insert(fixture.record(child: "theirs", peer: "s1"))
        try await fixture.persistence.insert(fixture.record(child: "local", parent: "local-parent"))
        try fixture.seedSessions(["mine"])

        let response = await fixture.ask(.status(sessionIDs: ["mine", "theirs", "local", "missing", "mine"]), as: fixture.peer2)

        guard case .delegation(.status(let data)) = response else {
            Issue.record("\(response)")
            return
        }
        let status = try JSONDecoder().decode(ACPOrchestrationWaitResponse.self, from: data)
        #expect(status.sessions.map(\.sessionId) == ["mine", "theirs", "local", "missing"])
        #expect(status.sessions[0].state != ACPOrchestrationWaitResponse.Session.goneState)
        for gone in status.sessions.dropFirst() {
            #expect(gone == .init(
                sessionId: gone.sessionId, state: ACPOrchestrationWaitResponse.Session.goneState, settled: true,
                lastAgentText: nil, failure: nil
            ))
        }
    }

    /// Ownership follows the server id, consent the device: a re-paired Mac
    /// keeps its running children but asks for nothing new until allowed.
    @Test func rePairedPeerReachesItsChildButCannotSendUntilAllowed() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "child", peer: "s1"))
        try fixture.seedSessions(["child"])
        let rePaired = fixture.offPeer

        guard case .delegation(.status(let data)) = await fixture.ask(.status(sessionIDs: ["child"]), as: rePaired) else {
            Issue.record("status was refused")
            return
        }
        #expect(try JSONDecoder().decode(ACPOrchestrationWaitResponse.self, from: data).sessions.first?.state != "gone")
        let read = await fixture.ask(.read(sessionID: "child", offset: nil, limit: nil, maxChars: nil), as: rePaired)
        guard case .delegation(.read(let page)) = read else {
            Issue.record("\(read)")
            return
        }
        #expect(try JSONDecoder().decode(ACPOrchestrationReadResponse.self, from: page).sessionId == "child")
        #expect(await fixture.ask(.interrupt(sessionID: "child"), as: rePaired) == .delegation(.interrupted(cancelRequested: false)))
        let own = try await fixture.persistence.storeIdentity()
        #expect(await fixture.ask(.outbox(after: 0), as: rePaired) == .delegation(.outbox(entries: [], hasMore: false, store: own)))

        let send = HostDelegationRequest.send(sessionID: "child", prompt: "Go")
        #expect(await fixture.ask(send, as: rePaired) == .failure(error: .failed(message: DelegationAPI.accessOffRefusal)))
        #expect(try await fixture.persistence.pendingMessages(targetSessionId: "child").isEmpty)

        #expect(fixture.pairing.setAgentAccess(.ask, deviceId: "s1-repaired"))
        guard case .delegation(.sent) = await fixture.ask(send, as: rePaired) else {
            Issue.record("Consent again lets the re-paired Mac send")
            return
        }
    }

    @Test(.timeLimit(.minutes(5))) func aPeerPromptReachesItsChild() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "child", peer: "s1"))
        try fixture.seedSessions(["child"])

        let before = Int64(Date().timeIntervalSince1970 * 1000)
        guard case .delegation(.sent(let acceptedAt)) = await fixture.ask(.send(sessionID: "child", prompt: "Go on"), as: fixture.peer1) else {
            Issue.record("A send answers when it was accepted")
            return
        }
        #expect(acceptedAt >= before)

        try await eventually {
            guard case .delegation(.read(let page)) = await fixture.ask(
                .read(sessionID: "child", offset: nil, limit: nil, maxChars: nil), as: fixture.peer1
            ) else { return false }
            return String(decoding: page, as: UTF8.self).contains("Go on")
        }
    }

    /// Prompts of quotes, whose encoding is twice their size: counting the
    /// stored text alone would overrun the frame.
    @Test func outboxPageStaysUnderFrameLimitAndPages() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        let prompt = String(repeating: "\"", count: 3_000_000)
        for index in 1...3 { try await fixture.enqueueOutcome(id: "m\(index)", peer: "s1", prompt: prompt) }

        let first = await fixture.ask(.outbox(after: 0), as: fixture.peer1)
        guard case .delegation(.outbox(let page, let hasMore, _)) = first else {
            Issue.record("expected a page")
            return
        }
        #expect(page.map(\.messageId) == ["m1", "m2"])
        #expect(hasMore)
        #expect(page.allSatisfy { $0.prompt == prompt })
        #expect(try JSONEncoder().encode(RemoteServerMessage.host(.response(id: 1, result: first))).count <= RemoteServerMessage.sendBudget)

        let next = await fixture.ask(.outbox(after: try #require(page.last?.seq)), as: fixture.peer1)
        guard case .delegation(.outbox(let rest, let more, _)) = next else {
            Issue.record("expected a page")
            return
        }
        #expect(rest.map(\.messageId) == ["m3"])
        #expect(!more)
    }

    /// An entry no frame could carry still gets through, as far as one can.
    @Test func anOversizedOutboxEntryIsTruncatedWithANote() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.enqueueOutcome(id: "big", peer: "s1", prompt: String(repeating: "\u{1}", count: 3_000_000))
        try await fixture.enqueueOutcome(id: "after", peer: "s1", prompt: "Small")

        let response = await fixture.ask(.outbox(after: 0), as: fixture.peer1)

        guard case .delegation(.outbox(let page, let hasMore, _)) = response else {
            Issue.record("expected a page")
            return
        }
        #expect(page.map(\.messageId) == ["big"])
        #expect(page.first?.prompt.contains("session_read") == true)
        #expect(hasMore)
        #expect(try JSONEncoder().encode(RemoteServerMessage.host(.response(id: 1, result: response))).count <= RemoteServerMessage.sendBudget)
    }

    enum AskedStore: CaseIterable, Sendable { case none, this, another }

    /// Asking acknowledges through `after`, unless the cursor counts in a
    /// store this host no longer has: its database was made afresh, so that
    /// `after` would delete entries nobody read.
    @Test(arguments: AskedStore.allCases)
    func outboxAcknowledgesEntriesThroughAfterInThisStoreOnly(_ asked: AskedStore) async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        for index in 1...3 { try await fixture.enqueueOutcome(id: "m\(index)", peer: "s1", prompt: "Done") }
        try await fixture.enqueueOutcome(id: "other", peer: "s2", prompt: "Done")
        let own = try await fixture.persistence.storeIdentity()
        let store: String? = switch asked {
        case .none: nil
        case .this: own
        case .another: "a-store-since-deleted"
        }

        let response = await fixture.ask(.outbox(after: 2, store: store), as: fixture.peer1)

        guard case .delegation(.outbox(let page, false, own)) = response else {
            Issue.record("\(response)")
            return
        }
        let kept = asked == .another ? ["m1", "m2", "m3"] : ["m3"]
        #expect(page.map(\.messageId) == kept)
        #expect(try await fixture.persistence.outbox(peerServerId: "s1", after: 0, maxBytes: 1 << 20).entries.map(\.messageId) == kept)
        #expect(try await fixture.persistence.outbox(peerServerId: "s2", after: 0, maxBytes: 1 << 20).entries.map(\.messageId) == ["other"])
    }

    /// A failed child's outcome is written with its failure, away from the
    /// path every other outcome takes; both tell the owning peer, and only it.
    @Test(arguments: [true, false])
    func outboxEventReachesOnlyTheOwningPeer(childFails: Bool) async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "child", peer: "s1"))
        let owner = try await fixture.subscribed(as: fixture.peer1, accepting: ["delegationOutboxChanged"])
        let otherPeer = try await fixture.subscribed(as: fixture.peer2, accepting: ["delegationOutboxChanged"])
        let notAccepting = try await fixture.subscribed(as: fixture.peer1, accepting: [])
        let local = try await fixture.subscribed(as: .localUser(uid: 501), accepting: ["delegationOutboxChanged"])
        defer { [owner, otherPeer, notAccepting, local].forEach { $0.connection.close() } }

        if childFails {
            await fixture.core.orchestration.markChildFailed(childSessionId: "child", message: "No such agent")
        } else {
            await fixture.core.orchestration.childBlocked(ACPChildBlocker(
                sessionId: "child", requestKey: "r1", kind: .permission, summary: "Run ls"
            ))
        }

        try await owner.client.waitFor { Self.events(in: $0).contains(.delegationOutboxChanged) }
        #expect(!(try await fixture.persistence.outbox(peerServerId: "s1", after: 0, maxBytes: 1 << 20).entries.isEmpty))
        // Every subscriber hears this, after any earlier event.
        fixture.projects.setOperationState(for: fixture.worktree, state: .archiving(projectId: "p"))
        for subscriber in [otherPeer, notAccepting, local] {
            try await subscriber.client.waitFor { Self.events(in: $0).contains { if case .worktreeChanged = $0 { true } else { false } } }
            #expect(!Self.events(in: subscriber.client.messages).contains(.delegationOutboxChanged))
        }
    }

    /// A peer link's connection is opened by its gateway, which is where it
    /// learns who the device is.
    @Test func aPeerLinkGatewayServesDelegation() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        let replies = AsyncStream<RemoteServerMessage>.makeStream()
        let gateway = RemoteSessionGateway(host: fixture.host, caller: fixture.peer1) { replies.continuation.yield($0) }
        gateway.delegationPairing = fixture.pairing
        defer {
            gateway.close()
            replies.continuation.finish()
        }

        await gateway.handle(.host(HostClientMessage(id: 9, request: .delegation(.discover(repository: nil)))))

        for await reply in replies.stream {
            guard case .host(.response(9, let result)) = reply else { continue }
            guard case .delegation(.discovered(let discovery)) = result else {
                Issue.record("\(result)")
                return
            }
            #expect(discovery.access == .ask)
            return
        }
        Issue.record("No answer")
    }

    /// A host's token is limited to delegation: anything else is refused,
    /// including what a later change adds to the protocol.
    @Test(arguments: [HostRequest.listSessions, .capabilities, .listWorkspaceCheckouts, .remotePairingCode, .listPeers])
    func aDelegationOnlyClientIsRefusedEverythingButDelegation(request: HostRequest) async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }

        let response = await fixture.respond(request, as: fixture.peer1, delegationOnly: true)

        #expect(response == .failure(error: .invalidRequest(reason: HostProtocolConnection.delegationOnlyRefusal)))
    }

    /// It still delegates, and subscribes from a snapshot that shows nothing.
    @Test func aDelegationOnlyClientDelegatesFromASnapshotThatShowsNothing() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }

        guard case .snapshot(let snapshot) = await fixture.respond(.snapshot, as: fixture.peer1, delegationOnly: true),
              case .delegation(.discovered) = await fixture.respond(.delegation(.discover(repository: nil)), as: fixture.peer1,
                                                                    delegationOnly: true)
        else {
            Issue.record("A delegation-only client was refused a snapshot or delegation")
            return
        }
        #expect(snapshot.projects.isEmpty && snapshot.worktrees.isEmpty && snapshot.sessions.isEmpty)
    }

    /// Its subscription carries only the news that outcomes wait there.
    @Test func aDelegationOnlySubscriptionHearsOnlyOfItsOutbox() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "child", peer: "s1"))
        let owner = try await fixture.subscribed(as: fixture.peer1, accepting: ["delegationOutboxChanged"], delegationOnly: true)
        defer { owner.connection.close() }

        // Earlier in the log than the outbox change, so it would arrive first.
        fixture.projects.setOperationState(for: fixture.worktree, state: .archiving(projectId: "p"))
        await fixture.core.orchestration.markChildFailed(childSessionId: "child", message: "No such agent")

        try await owner.client.waitFor { Self.events(in: $0).contains(.delegationOutboxChanged) }
        #expect(Self.events(in: owner.client.messages) == [.delegationOutboxChanged])
    }

    /// Whatever a delegation-only socket sends, it hears back host replies
    /// only: no lists, sessions or consoles.
    @Test func aDelegationOnlyGatewayAnswersOnlyTheHostProtocol() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        let replies = AsyncStream<RemoteServerMessage>.makeStream()
        let gateway = RemoteSessionGateway(host: fixture.host, caller: fixture.peer1, scope: .delegation) {
            replies.continuation.yield($0)
        }
        gateway.delegationPairing = fixture.pairing
        defer {
            gateway.close()
            replies.continuation.finish()
        }

        for message in [RemoteClientMessage.listSessions, .listAgents, .listWorktrees, .listProjects, .subscribe(sessionId: "child")] {
            await gateway.handle(message)
        }
        await gateway.handle(.host(HostClientMessage(id: 9, request: .delegation(.discover(repository: nil)))))

        for await reply in replies.stream {
            guard case .host(.response(9, .delegation(.discovered))) = reply else {
                Issue.record("A delegation-only socket was sent \(reply)")
                return
            }
            return
        }
        Issue.record("No answer")
    }

    enum RouteRequest: CaseIterable {
        /// Asks with consent, from a host with no device here.
        case allowed
        /// Asks before the record holds any consent.
        case consentOff
        /// Asks for more than delegation.
        case beyondDelegation
        /// Asks from a peer that has a device here, so it is no inbound-only host.
        case twoWay
    }

    /// A host that paired with this Mac inbound-only sends requests back over
    /// this Mac's link to it. They are served as a delegation-only token is,
    /// under the consent on that host's record, and only for such a link;
    /// any other gets a refusal rather than silence.
    @Test(arguments: RouteRequest.allCases)
    func aRequestBackOverAHostsLinkIsServedOnlyAsDelegationUnderItsRecordsConsent(_ route: RouteRequest) async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        let (link, links, routeHost) = Self.routeLink(RemotePeer(
            id: "host", serverId: "s1", name: "Host", origins: ["http://host:1"], token: "t", publicKey: "key-s1",
            localDeviceId: route == .twoWay ? "s1" : nil, addedAt: .distantPast,
            agentAccess: route == .consentOff ? nil : .ask
        ), fixture: fixture)
        defer { routeHost.stop() }

        #expect(link.acknowledged.contains(HostProtocolCapability.delegationReverseV1) == (route != .twoWay))
        let request: HostRequest = route == .beyondDelegation ? .listSessions : .delegation(.discover(repository: nil))
        link.emit(.message(.peerHost(HostClientMessage(id: 4, request: request))))
        try await eventually { await MainActor.run { !link.sent.isEmpty } }
        guard case .peerHost(.response(4, let result)) = link.sent.first else {
            Issue.record("\(link.sent)")
            return
        }
        switch route {
        case .allowed:
            guard case .delegation(.discovered(let discovery)) = result else {
                Issue.record("\(result)")
                return
            }
            #expect(discovery.access == .ask)
        case .consentOff: #expect(result == .failure(error: .failed(message: DelegationAPI.accessOffRefusal)))
        case .beyondDelegation:
            #expect(result == .failure(error: .invalidRequest(reason: HostProtocolConnection.delegationOnlyRefusal)))
        case .twoWay: #expect(result == .failure(error: .invalidRequest(reason: PeerRouteHost.refusal)))
        }
        withExtendedLifetime(links) {}
    }

    /// The host's subscription back over the link hears of the outcomes this
    /// Mac holds for that host's server id, as a paired device's does.
    @Test func aHostSubscribedBackOverItsLinkHearsOfItsOutbox() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        try await fixture.persistence.insert(fixture.record(child: "child", peer: "s1"))
        let (link, links, routeHost) = Self.routeLink(RemotePeer(
            id: "host", serverId: "s1", name: "Host", origins: ["http://host:1"], token: "t", publicKey: "key-s1",
            addedAt: .distantPast, agentAccess: .ask
        ), fixture: fixture)
        defer { routeHost.stop() }
        link.emit(.message(.peerHost(HostClientMessage(id: 1, request: .subscribeAccepting(
            after: fixture.host.cursorOnlySnapshot().cursor, events: ["delegationOutboxChanged"]
        )))))
        try await eventually { await MainActor.run { link.sent.contains(.peerHost(.response(id: 1, result: .subscribed))) } }

        await fixture.core.orchestration.markChildFailed(childSessionId: "child", message: "No such agent")

        try await eventually {
            await MainActor.run {
                link.sent.contains { if case .peerHost(.events(let events, _)) = $0 { events == [.delegationOutboxChanged] } else { false } }
            }
        }
        withExtendedLifetime(links) {}
    }

    /// A request still being served when its link drops is not answered over
    /// the link that comes back, where the host numbers its requests afresh.
    @Test func aRequestFromALinkThatDroppedIsNotAnsweredOverTheNextOne() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        let (link, links, routeHost) = Self.routeLink(RemotePeer(
            id: "host", serverId: "s1", name: "Host", origins: ["http://host:1"], token: "t", publicKey: "key-s1",
            addedAt: .distantPast, agentAccess: .ask
        ), fixture: fixture)
        defer { routeHost.stop() }

        // In one turn of the main actor, so the first is served only after the
        // link came back; answers then leave in the order requests arrived.
        link.emit(.message(.peerHost(HostClientMessage(id: 1, request: .listSessions))))
        link.emit(.stateChanged(.offline))
        link.emit(.stateChanged(.online))
        link.emit(.message(.peerHost(HostClientMessage(id: 2, request: .listSessions))))
        try await eventually { await MainActor.run { !link.sent.isEmpty } }

        guard case .peerHost(.response(let id, _)) = link.sent.first else {
            Issue.record("\(link.sent)")
            return
        }
        #expect(id == 2)
        withExtendedLifetime(links) {}
    }

    private final class RouteLink: RemotePeerConnecting {
        var state: RemotePeerConnection.State = .idle
        private(set) var sent: [RemoteClientMessage] = []
        private(set) var acknowledged: [String] = []
        let emit: @MainActor (RemotePeerConnection.Event) -> Void
        init(emit: @escaping @MainActor (RemotePeerConnection.Event) -> Void) { self.emit = emit }
        func connect() {}
        func disconnect() {}
        func send(_ message: RemoteClientMessage) { sent.append(message) }
        func acknowledge(_ capabilities: [String]) { acknowledged = capabilities }
    }

    /// A Mac's online link to `record`, with a route host serving it from `fixture`.
    private static func routeLink(
        _ record: RemotePeer, fixture: DelegationFixture
    ) -> (link: RouteLink, links: RemotePeerManager, routeHost: PeerRouteHost) {
        var made: RouteLink?
        let links = RemotePeerManager(
            store: MemoryPeerStore(peers: [record]), pairing: fixture.pairing,
            localIdentity: { .init(serverId: "", name: "", origins: []) },
            makeConnection: { _, onEvent in
                let link = RouteLink(emit: onEvent)
                made = link
                return link
            }
        )
        let routeHost = PeerRouteHost(links: links, server: fixture.server)
        links.connectAll()
        let link = made!
        link.state = .online
        link.emit(.stateChanged(.online))
        return (link, links, routeHost)
    }

    @Test func capabilityIsAdvertised() async throws {
        let fixture = try DelegationFixture()
        defer { fixture.tearDown() }
        guard case .capabilities(let capabilities) = await fixture.respond(.capabilities, as: .localUser(uid: 501)) else {
            Issue.record("expected capabilities")
            return
        }
        #expect(capabilities.contains("host.delegation.v1"))
    }

    /// Only what `start` could use: SSH and folder projects are refused there.
    @Test func discoverListsLocalGitProjectsWhenNoRepositoryIsNamed() async throws {
        let fixture = try DelegationFixture(extraProjects: [
            ProjectConfig(id: "ssh", name: "ssh", path: "/srv/ssh", color: "blue", addedAt: .distantPast, host: "mini"),
            ProjectConfig(id: "folder", name: "folder", path: "/srv/folder", color: "blue", addedAt: .distantPast, kind: .folder),
        ])
        defer { fixture.tearDown() }

        let response = await fixture.ask(.discover(repository: nil), as: fixture.peer1)

        guard case .delegation(.discovered(let discovery)) = response else {
            Issue.record("\(response)")
            return
        }
        #expect(discovery.access == .ask)
        #expect(discovery.projects.map(\.id) == ["p"])
        #expect(discovery.worktrees.map(\.worktree.id) == [fixture.worktree.id])
    }

    @Test(arguments: [
        ("github.com/o/r", true),
        ("https://user:token@github.com/o/r.git", true),
        ("github.com/o/other", false),
    ])
    func discoverMatchesTheOriginRemote(repository: String, matches: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        let (path, _) = try await fixture.mainWorktree()
        _ = try await Process.git(["remote", "add", "origin", "git@github.com:o/r.git"], cwd: path)
        let peer = try fixture.delegationPeer(access: .ask)

        await peer.connection.receive(HostClientMessage(id: 1, request: .delegation(.discover(repository: repository))))

        guard case .response(1, .delegation(.discovered(let discovery))) = peer.client.messages.first else {
            Issue.record("\(peer.client.messages)")
            return
        }
        #expect(discovery.projects.map(\.id) == (matches ? [fixture.projectID] : []))
        #expect(discovery.worktrees.isEmpty == !matches)
    }

    /// The parent's state, as the source reports it, only ever lowered here.
    @Test(.timeLimit(.minutes(5)), arguments: [
        (RemoteDeviceAgentAccess.ask, true, false),
        (.autoRun, true, true),
    ])
    func startLowersAutoRunToWhatThePeerIsAllowed(access: RemoteDeviceAgentAccess, parent: Bool, expected: Bool) async throws {
        let fixture = try await RepoFixture()
        defer { fixture.tearDown() }
        fixture.core.worktreeDestinationPreparer = { [root = fixture.root] _, destination in
            root.appendingPathComponent(destination.lastPathComponent)
        }
        let peer = try fixture.delegationPeer(access: access)
        let persistence = fixture.core.orchestrationPersistence

        await peer.connection.receive(HostClientMessage(id: 1, request: .delegation(.start(HostDelegationStart(
            childID: "child",
            target: .newWorktree(projectID: fixture.projectID, branch: "feature", base: "main", expectedBaseSHA: nil),
            agentID: "gemini", modelID: nil, reasoning: nil, role: nil, autoRun: parent, prompt: "Go"
        )))))

        #expect(peer.client.messages.first == .response(id: 1, result: .delegation(.started(sessionID: "child", state: "creating_worktree"))))
        try await eventually { (try? await persistence.delegation(childSessionId: "child"))??.phase == .ready }
        let session = fixture.core.sessionManagers.values.compactMap { $0.liveSession(for: "child") }.first
        #expect(session?.autoRunEnabled == expected)
    }

    private static func events(in messages: [HostServerMessage]) -> [HostEvent] {
        messages.flatMap { message -> [HostEvent] in
            if case .events(let events, _) = message { events } else { [] }
        }
    }

    /// A host with one local project and worktree, and these devices paired:
    /// `s1` and `s2` allowed to ask, a re-paired `s1` that is off, and three
    /// that may never delegate. Sessions run on a scripted agent.
    @MainActor
    private struct DelegationFixture {
        let peer1 = HostCaller.remotePeer(deviceID: "s1")
        let peer2 = HostCaller.remotePeer(deviceID: "s2")
        let offPeer = HostCaller.remotePeer(deviceID: "s1-repaired")
        let root: URL
        let agent = ACPMockClient()
        let persistence: ACPOrchestrationPersistence
        let projects: ProjectsManager
        let worktree: Worktree
        let core: AlasCoreContext
        let host: AlasHost
        let pairing: RemotePairingService
        let server: HostProtocolServer

        init(extraProjects: [ProjectConfig] = []) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("alas-delegation-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.root = root
            let path = root.appendingPathComponent("feature")
            let worktree = Worktree(
                id: Worktree.makeId(path: path), projectId: "p", name: "feature", branch: "feature",
                path: path, status: .clean, lastActivity: .distantPast
            )
            self.worktree = worktree
            let projects = ProjectsManager(persistedProjects: [
                ProjectConfig(id: "p", name: "p", path: root.path, color: "blue", addedAt: .distantPast),
            ] + extraProjects)
            projects.insertOptimisticWorktree(worktree)
            self.projects = projects
            let agent = agent
            agent.script(method: "initialize") { _ in Data(#"{"protocolVersion":1,"sessionCapabilities":{}}"#.utf8) }
            agent.script(method: "session/new") { _ in Data(#"{"sessionId":"agent-1"}"#.utf8) }
            agent.script(method: "session/load") { _ in Data("null".utf8) }
            agent.script(method: "session/prompt") { _ in Data(#"{"stopReason":"end_turn"}"#.utf8) }
            let persistence = ACPOrchestrationPersistence(path: root.appendingPathComponent("orchestration.sqlite").path)
            self.persistence = persistence
            let database = root.appendingPathComponent("sessions.sqlite")
            // A blocked child's escalation check must not outlive the test.
            var configuration = AppConfig.defaults
            configuration.harness.acpDelegatedBlockerEscalationSeconds = 0
            core = AlasCoreContext(
                projects: projects, runHistoryStore: nil, attentionStore: .scratch(),
                makeSessionManager: AlasCoreContext.sessionManagerFactory(
                    config: { configuration },
                    onChildBlocked: { _ in },
                    sessionsDB: { _ in database },
                    setupEvaluator: { _ in .ready },
                    connectionFactory: { _, _, _ in ACPConnection(client: agent) }
                ),
                environment: HeadlessHostEnvironment(configuration: configuration),
                orchestrationPersistence: persistence
            )
            core.delegatedSessionsDB = { _ in database }
            host = AlasHost(core: core)
            func device(_ id: String, _ server: String?, _ access: RemoteDeviceAgentAccess, _ kind: RemoteDeviceKind = .alasInstance,
                        proven: Bool = true) -> RemoteDevice {
                RemoteDevice(id: id, name: id, tokenHash: id, createdAt: .distantPast, lastSeenAt: nil, kind: kind, peerServerId: server,
                             agentAccess: access, peerPublicKey: proven ? server.map { "key-\($0)" } : nil)
            }
            pairing = RemotePairingService(store: MemoryDeviceStore(devices: [
                device("s1", "s1", .ask), device("s2", "s2", .ask), device("s1-repaired", "s1", .off),
                device("browser", nil, .autoRun, .browser), device("no-server-id", nil, .autoRun),
                device("s1-unproven", "s1", .autoRun, proven: false),
            ]))
            server = HostProtocolServer(host: host)
            server.delegationPairing = pairing
        }

        func record(child: String, peer: String) -> ACPDelegationRecord {
            record(child: child, parent: ACPPeerParent.sentinel(serverId: peer))
        }

        func record(child: String, parent: String) -> ACPDelegationRecord {
            ACPDelegationRecord(
                childSessionId: child, parentSessionId: parent, projectId: "p",
                parentWorktreeId: worktree.id, childWorktreeId: worktree.id, agentId: "gemini",
                worktreeRequest: .existing(worktreeId: worktree.id),
                pendingInitialPrompt: nil, phase: .ready, failureMessage: nil, createdAt: 1, updatedAt: 1
            )
        }

        func start(child: String) -> HostDelegationStart {
            HostDelegationStart(
                childID: child, target: .worktree(WorktreeRef(projectID: "p", path: worktree.path.path)), agentID: "gemini",
                modelID: nil, reasoning: nil, role: nil, autoRun: false, prompt: "Go"
            )
        }

        /// Stores sessions, for a child to be read or hydrated from.
        func seedSessions(_ ids: [String]) throws {
            guard let manager = core.orchestrationManager(for: worktree) else { throw CancellationError() }
            for id in ids { _ = manager.createSession(id: id, agentId: "gemini") }
        }

        func enqueueOutcome(id: String, peer: String, prompt: String) async throws {
            try await persistence.enqueue(ACPDelegatedMessage(
                id: id, sourceSessionId: "child", targetSessionId: ACPPeerParent.sentinel(serverId: peer),
                prompt: prompt, createdAt: 1, kind: .prompt
            ))
        }

        func ask(_ request: HostDelegationRequest, as caller: HostCaller) async -> HostResponse {
            await respond(.delegation(request), as: caller)
        }

        func respond(_ request: HostRequest, as caller: HostCaller, delegationOnly: Bool = false) async -> HostResponse {
            let client = Client()
            let connection = server.connect(caller: caller, delegationOnly: delegationOnly, send: client.receive)
            defer { connection.close() }
            await connection.receive(HostClientMessage(id: 1, request: request))
            guard case .response(1, let result) = client.messages.first else {
                // A refusal test must not take silence for a refusal.
                Issue.record("\(request) was not answered")
                return .failure(error: .failed(message: "No answer"))
            }
            return result
        }

        func subscribed(as caller: HostCaller, accepting: [String],
                        delegationOnly: Bool = false) async throws -> (connection: HostProtocolConnection, client: Client) {
            let client = Client()
            let connection = server.connect(caller: caller, delegationOnly: delegationOnly, send: client.receive)
            guard case .snapshot(let snapshot) = await respond(.snapshot, as: caller, delegationOnly: delegationOnly)
            else { throw CancellationError() }
            await connection.receive(HostClientMessage(id: 1, request: .subscribeAccepting(after: snapshot.cursor, events: accepting)))
            return (connection, client)
        }

        func tearDown() {
            core.sessionManagers.values.forEach { $0.shutdownBackgroundTasks() }
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private struct Fixture {
        let projects: ProjectsManager
        let host: AlasHost
        let server: HostProtocolServer
        let worktree: Worktree

        init(environment: (any AlasHostEnvironment)? = nil) throws {
            let project = ProjectConfig(id: "p", name: "p", path: "/srv/repo", color: "blue", addedAt: .distantPast)
            projects = ProjectsManager(persistedProjects: [project])
            let path = URL(fileURLWithPath: "/srv/feature")
            worktree = Worktree(
                id: Worktree.makeId(path: path), projectId: "p", name: "feature", branch: "feature",
                path: path, status: .clean, lastActivity: .distantPast, lineageID: "listed"
            )
            projects.insertOptimisticWorktree(worktree)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            host = AlasHost(core: AlasCoreContext(
                projects: projects,
                runHistoryStore: nil,
                workspaceStore: WorkspaceStore(url: directory.appendingPathComponent("workspaces.json")),
                attentionStore: .scratch(),
                environment: environment ?? HeadlessHostEnvironment(),
                reviewDrafts: ReviewDraftCommentStore(url: directory.appendingPathComponent("review-drafts.json")),
                reviewSessions: ReviewSessionStore(url: directory.appendingPathComponent("review-sessions.json"))
            ))
            server = HostProtocolServer(host: host)
        }
    }

    /// A code host serving PR/MR `number` with `threads` and `diff`, as
    /// `login`. Its mutating methods run on the main actor, where the tests read them.
    final class FakeReviewProvider: CodeHostProvider, @unchecked Sendable {
        let kind: CodeHostKind
        var headSHA = "bbb"
        var threads: [ReviewThread] = []
        var diff = ""
        var login: String? = "octocat"
        /// Thrown by `reviewRequest`.
        var readError: (any Error)?
        var threadMutations: [ProviderThreadMutation] = []
        /// What `publishReview` answers; nil publishes every comment.
        var publishResult: ProviderReviewPublishResult?
        /// The next `publishReview` waits for `releasePublish` to be resumed.
        var holdsPublish = false
        var releasePublish: CheckedContinuation<Void, Never>?
        var publishes: [ProviderReviewPublishRequest] = []

        init(kind: CodeHostKind) { self.kind = kind }

        var capabilities: CodeHostProviderCapabilities { .githubCLI }
        func reviewRequest(remote: CodeHostRemote, number: Int, cwd: URL) async throws -> ReviewRequest {
            if let readError { throw readError }
            return ReviewRequest(
                remote: remote, number: number, title: "Fix", url: remote.reviewRequestURL(number: number), state: .open,
                isDraft: false, headRefName: "feature", baseRefName: "main", headSHA: headSHA,
                headRepositoryOwner: headRepositoryOwner, headRepositoryName: headRepositoryOwner.map { _ in "app" },
                reviewDecision: .unknown, mergeState: .unknown, checks: [], threads: threads
            )
        }
        func reviewDiff(remote: CodeHostRemote, request: ReviewRequest, cwd: URL) async throws -> String { diff }
        var headRepositoryOwner: String?
        var fileData = Data([0x89, 0x50, 0x06])
        /// Thrown by `reviewFileData`.
        var fileError: (any Error)?
        var fileReads: [String] = []
        @MainActor func reviewFileData(
            remote: CodeHostRemote, repository: String, revision: String, path: String, maxBytes: Int, cwd: URL
        ) async throws -> Data {
            fileReads.append("\(repository)@\(revision):\(path)")
            if let fileError { throw fileError }
            return fileData
        }
        var imageRevisions = CodeHostReviewImageRevisions(beforeSHA: "aaa", afterSHA: "bbb")
        var revisionCalls = 0
        /// The next `reviewImageRevisions` waits for `releaseRevisions` to be resumed.
        var holdsRevisions = false
        var releaseRevisions: CheckedContinuation<Void, Never>?
        @MainActor func reviewImageRevisions(
            remote: CodeHostRemote, request: ReviewRequest, cwd: URL
        ) async throws -> CodeHostReviewImageRevisions {
            revisionCalls += 1
            if holdsRevisions {
                holdsRevisions = false
                await withCheckedContinuation { releaseRevisions = $0 }
            }
            return imageRevisions
        }
        @MainActor func mutateReviewThread(_ mutation: ProviderThreadMutation) async throws -> ProviderThreadMutationResult {
            threadMutations.append(mutation)
            return ProviderThreadMutationResult(refreshedRequest: mutation.reviewRequest, providerURL: nil)
        }
        @MainActor func publishReview(_ request: ProviderReviewPublishRequest) async throws -> ProviderReviewPublishResult {
            publishes.append(request)
            if holdsPublish {
                holdsPublish = false
                await withCheckedContinuation { releasePublish = $0 }
            }
            return publishResult ?? ProviderReviewPublishResult(
                published: request.comments.map {
                    ProviderReviewPublishedComment(localDraftID: $0.localDraftID, providerThreadID: nil, providerCommentID: nil, providerURL: nil)
                },
                failed: [], refreshedRequest: request.reviewRequest, warnings: []
            )
        }
        func viewerLogin(remote: CodeHostRemote, cwd: URL) async -> String? { login }
        func isAvailable(cwd: URL) async -> Bool { true }
        func isAuthenticated(remote: CodeHostRemote, cwd: URL) async -> Bool { true }
        func currentReviewRequest(
            remote: CodeHostRemote, branch: String, headOwner: String?, baseBranch: String, cwd: URL
        ) async throws -> ReviewRequest? {
            nil
        }
        func createReviewRequest(
            remote: CodeHostRemote, branch: String, headOwner: String?, baseBranch: String,
            title: String, body: String, isDraft: Bool, cwd: URL
        ) async throws -> URL {
            throw CodeHostProviderError.unsupportedProvider(kind)
        }
        func checks(remote: CodeHostRemote, request: ReviewRequest, cwd: URL) async throws -> [ReviewCheck] { [] }
        func rerunFailedChecks(
            remote: CodeHostRemote, branch: String, headSHA: String, request: ReviewRequest?, cwd: URL
        ) async throws {}
    }

    @MainActor
    private struct Mac {
        let connection: HostProtocolConnection
        let client: Client

        func request(_ request: HostRequest) async -> HostResponse? {
            let id = client.messages.count + 1
            await connection.receive(HostClientMessage(id: id, request: request))
            for case .response(id, let result) in client.messages {
                return result
            }
            return nil
        }
    }

    /// What a transport would write, in order. Can hold the first event batch
    /// to play a client that reads slowly.
    @MainActor
    private final class Client {
        var messages: [HostServerMessage] = []
        var holdsEvents = false
        private(set) var heldEvents: HostServerMessage?
        /// The response to this request id waits for `release()`, while
        /// later messages go through.
        var heldResponseID: Int?
        var isHolding: Bool { gate != nil }
        private var gate: CheckedContinuation<Void, Never>?

        func receive(_ message: HostServerMessage) async {
            if holdsEvents, case .events = message {
                holdsEvents = false
                heldEvents = message
                await withCheckedContinuation { gate = $0 }
            }
            if let held = heldResponseID, case .response(held, _) = message {
                heldResponseID = nil
                await withCheckedContinuation { gate = $0 }
            }
            messages.append(message)
        }

        func release() {
            gate?.resume()
            gate = nil
        }

        func waitFor(
            within timeout: Duration = .seconds(60), _ condition: @escaping @MainActor @Sendable ([HostServerMessage]) -> Bool
        ) async throws {
            try await eventually(within: timeout) { await condition(self.messages) }
        }
    }
}

/// Once armed, holds the next checkpoint git call until `release()`.
@MainActor private final class CheckpointGitPause {
    var armed = false
    var isHolding: Bool { gate != nil }
    private var gate: CheckedContinuation<Void, Never>?

    func pass() async {
        guard armed else { return }
        armed = false
        await withCheckedContinuation { gate = $0 }
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

/// Real git, held by `pause` before a call.
private struct PausingCheckpointGit: CheckpointGitRunning {
    let pause: CheckpointGitPause
    let git = WorktreeStateSnapshotter.live.git

    func run(_ args: [String], cwd: URL, environment: [String: String]) async throws -> ProcessResult {
        await pause.pass()
        return try await git.run(args, cwd: cwd, environment: environment)
    }

    func runData(_ args: [String], cwd: URL, environment: [String: String]) async throws -> ProcessResultData {
        await pause.pass()
        return try await git.runData(args, cwd: cwd, environment: environment)
    }

    func blobContents(oids: [String], cwd: URL,
                      checkingSizes: @escaping @Sendable ([String: Int64]) throws -> Void) async throws -> [String: Data] {
        try await git.blobContents(oids: oids, cwd: cwd, checkingSizes: checkingSizes)
    }
    func blobReferences(oids: [String], cwd: URL) async throws -> [String: CheckpointBlobReference] {
        try await git.blobReferences(oids: oids, cwd: cwd)
    }
    func writeBlobs(relativePaths: [String], cwd: URL) async throws -> [String] {
        try await git.writeBlobs(relativePaths: relativePaths, cwd: cwd)
    }
}

@MainActor private final class RecordingRunEnvironment: AlasHostEnvironment {
    final class Launcher: RunLauncher {
        var requests: [RunLaunchRequest] = []
        var hostsActiveConsole = false
        func hostsRun(scriptKey: String, worktreeID: String) -> Bool { hostsActiveConsole }
        func runHostIsActive(scriptKey: String, worktreeID: String) -> Bool { hostsActiveConsole }
        func endRunHost(scriptKey: String, worktreeID: String) { hostsActiveConsole = false }
        func launch(_ request: RunLaunchRequest, in core: AlasCoreContext) async throws -> RunLaunch {
            requests.append(request)
            return .unobservable
        }
    }

    let launcher = Launcher()
    var openConsoleIsHidden: Bool?
    var servesWorktreeGit = false
    var blocksForCheckpoint = false
    var offersAgents = true
    var runLauncher: any RunLauncher { launcher }
    init(servesWorktreeGit: Bool = false, blocksForCheckpoint: Bool = false, offersAgents: Bool = true) {
        self.servesWorktreeGit = servesWorktreeGit
        self.blocksForCheckpoint = blocksForCheckpoint
        self.offersAgents = offersAgents
    }
    func agentAvailability(in worktree: Worktree, core: AlasCoreContext) async -> AgentAvailabilityState {
        .available(offersAgents ? enabledAgents() : [])
    }
    func runConsoleIsHidden(scriptKey: String, worktreeID: String) -> Bool? { openConsoleIsHidden }
    func checkpointRecoveryBlocksRemoval(_ worktree: Worktree, in core: AlasCoreContext) async -> Bool { blocksForCheckpoint }
}

/// A host with an approval sheet that approves whatever it is asked.
@MainActor private final class AskingEnvironment: AlasHostEnvironment {
    var asks = 0
    /// What a new worktree's hook reads as, when not its committed script.
    var scriptOnDisk: String?
    var config = AppConfig.defaults
    func configuration() -> AppConfig { config }
    var repoHookLoader: RepoHookLoader {
        guard let scriptOnDisk else { return RepoHookLoader() }
        return RepoHookLoader { _, _, _ in .data(Data(scriptOnDisk.utf8)) }
    }
    var repoHookPrompter: RepoHookPrompter {
        RepoHookPrompter(
            decide: { [self] _, _, _ in
                asks += 1
                return .approve
            },
            decideFailure: { [self] _, _ in
                asks += 1
                return .skip
            }
        )
    }
    func admitsAgent(_ agentID: String, remoteHost: String?) -> Bool { true }
}
