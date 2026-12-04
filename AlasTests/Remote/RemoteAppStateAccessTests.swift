import Foundation
import Testing
import Darwin
@_spi(Testing) import AlasCore
@testable import Alas

@MainActor
struct RemoteAppStateAccessTests {
    @Test func disabledApprovalOverlayDoesNotLoadSigner() {
        let state = AppState(store: MemoryStore())
        var signerLoads = 0
        state.remoteApprovalSignerProvider = {
            signerLoads += 1
            return RemotePairingApprovalClientTests.Signer()
        }
        #expect(state.remotePairingApprovals.entries.isEmpty)
        state.syncPairingApprovalState()
        state.refreshRemoteAccessState()
        state.syncRemotePeers()
        #expect(signerLoads == 0)
    }

    @Test(arguments: ["discovery", "remote", "shutdown"])
    func approvalConfigurationChangesCancelIncomingWork(setting: String) async throws {
        let state = AppState(store: MemoryStore())
        let signer = RemotePairingApprovalClientTests.Signer()
        state.remoteApprovalSignerProvider = { signer }
        state.config.remote.enabled = true
        state.config.remote.discoverable = true
        let port = try availableTCPPort()
        state.config.remote.port = port
        state.config.remote.allowedHosts = ["approval.test"]
        state.syncRemoteServer()
        defer { state.config.remote.enabled = false
        state.syncRemoteServer() }
        _ = try await remoteServerPort(state)
        let remote = RemotePairingApprovalClientTests.Exchange()
        let challenge = try state.remotePairingApprovals.challenge(requester: remote.requester,
            attemptNonce: RemoteIdentityCrypto.randomChallenge())
        let p = challenge.payload
        let submission = ApprovalPayload(operation: .submit, requestID: p.requestID, requester: p.requester,
            receiver: p.receiver, attemptNonce: p.attemptNonce, operationNonce: RemoteIdentityCrypto.randomChallenge(),
            challenge: p.challenge, expiresAtMilliseconds: p.expiresAtMilliseconds, phase: p.phase,
            counterCode: nil, responseDigest: nil)
        _ = try state.remotePairingApprovals.receive(.init(payload: submission,
            signature: try #require(remote.requesterSigner.signApproval(submission, reply: false))))
        state.remotePairingApprovals.decide(.allow, requestID: p.requestID)
        switch setting {
        case "discovery": state.config.remote.discoverable = false
        state.syncRemotePeers()
        case "remote": state.config.remote.enabled = false
        state.syncRemoteServer()
        default: state.stopPairingApprovals()
        }
        #expect(state.remotePairingApprovals.entries.first?.phase == .cancelled)
        #expect(state.remoteServer?.pairingApprovalVersion == nil)
    }

    @Test(arguments: ["cancel", "remote", "shutdown"])
    func outgoingApprovalCancelsWithoutPairingBeforeAllow(setting: String) async throws {
        let state = AppState(store: MemoryStore())
        let exchange = RemotePairingApprovalClientTests.Exchange()
        exchange.time = Date()
        exchange.receiverOffset = 3_600
        state.remoteApprovalSignerProvider = { exchange.requesterSigner }
        state.remoteApprovalResolver = { _ in .success(exchange.target) }
        state.remoteApprovalClientFactory = { signer in
            RemotePairingApprovalClient(fetch: { try await exchange.fetch($0) }, signer: signer,
                sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        }
        state.config.remote.enabled = true
        state.config.remote.serverId = "requester"
        state.config.remote.allowedHosts = ["approval.test"]
        let port = try availableTCPPort()
        state.config.remote.port = port
        state.syncRemoteServer()
        defer { state.config.remote.enabled = false
        state.syncRemoteServer() }
        for _ in 0..<50 where state.remotePort != port { try await Task.sleep(for: .milliseconds(20)) }
        state.startNearbyApproval(.init(id: "receiver", name: "Other Mac", protocolVersion: 1, model: nil, endpoints: []))
        for _ in 0..<50 where exchange.coordinator.entries.first?.phase != .pending {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(exchange.coordinator.entries.first?.phase == .pending)
        if case .waiting(_, let deadline) = state.nearbyApprovalState {
            #expect(deadline.timeIntervalSinceNow > 110)
            #expect(deadline.timeIntervalSinceNow <= 120)
        } else { Issue.record("Expected waiting state with a local countdown") }
        #expect(exchange.issues == 0)
        let task = try #require(state.nearbyApprovalTask)
        switch setting {
        case "remote": state.config.remote.enabled = false
        state.refreshRemoteAccessState()
        case "shutdown": state.stopPairingApprovals()
        default: state.cancelNearbyApproval()
        }
        await task.value
        #expect(state.nearbyApprovalState == .cancelled)
        #expect(exchange.coordinator.entries.first?.phase == .cancelled)
        #expect(exchange.issues == 0)
    }

    @Test(arguments: [true, false])
    func missingCapabilityOffersCodeOnlyWhenIdentityMatches(mismatch: Bool) async throws {
        let state = AppState(store: MemoryStore())
        state.config.remote.enabled = true
        state.config.remote.allowedHosts = ["approval.test"]
        let port = try availableTCPPort()
        state.config.remote.port = port
        state.remoteApprovalResolver = { _ in
            .success(.init(origins: ["http://other:8765"], serverID: mismatch ? "wrong" : "receiver",
                           pairingApprovalVersion: nil))
        }
        state.syncRemoteServer()
        defer { state.config.remote.enabled = false
        state.syncRemoteServer() }
        for _ in 0..<50 where state.remotePort != port { try await Task.sleep(for: .milliseconds(20)) }
        state.startNearbyApproval(.init(id: "receiver", name: "Other Mac", protocolVersion: 1, model: nil, endpoints: []))
        await state.nearbyApprovalTask?.value
        if mismatch {
            #expect(state.nearbyApprovalState == .failed(.resolution(.identityMismatch)))
        } else {
            #expect(state.nearbyApprovalState == .legacy(instanceID: "receiver", origins: ["http://other:8765"]))
        }
    }

    @Test func legacyCodePairingResolvesFreshOriginsBeforeRedeeming() async {
        let state = AppState(store: MemoryStore())
        let instance = RemoteDiscoveredInstance(id: "receiver", name: "Other Mac", protocolVersion: 1,
                                                model: nil, endpoints: [])
        state.nearbyApprovalState = .legacy(instanceID: "receiver", origins: ["http://stale:8765"])
        var resolvedInstances: [String] = []
        state.remoteApprovalResolver = { instance in
            resolvedInstances.append(instance.id)
            return .success(.init(origins: ["http://fresh:8765"], serverID: "receiver",
                                  pairingApprovalVersion: nil))
        }
        let origins = await state.resolveLegacyNearbyOrigins(for: instance)
        if case .origins(let value) = origins {
            #expect(value == ["http://fresh:8765"])
        } else {
            Issue.record("Expected fresh origins")
        }
        #expect(resolvedInstances == ["receiver"])
    }

    @Test func disablingRemoteDuringRedemptionRevokesCounterCodeAndCancelsReceiver() async throws {
        let state = AppState(store: MemoryStore())
        let exchange = RemotePairingApprovalClientTests.Exchange()
        exchange.time = Date()
        var redeemSuspended = false
        exchange.afterReply = { operation in
            if operation == .redeem && !redeemSuspended {
                redeemSuspended = true
                try await Task.sleep(for: .seconds(3600))
            }
        }
        state.remoteApprovalResolver = { _ in .success(exchange.target) }
        state.remoteApprovalClientFactory = { signer in
            RemotePairingApprovalClient(fetch: { try await exchange.fetch($0) }, signer: signer,
                now: { exchange.time }, sleep: { _ in
                    exchange.time += 2
                    if let entry = exchange.coordinator.entries.first {
                        exchange.coordinator.decide(.allow, requestID: entry.id)
                    }
                })
        }
        state.config.remote.enabled = true
        state.config.remote.allowedHosts = ["approval.test"]
        let port = try availableTCPPort()
        state.config.remote.port = port
        state.syncRemoteServer()
        defer { state.config.remote.enabled = false
        state.syncRemoteServer() }
        for _ in 0..<50 where state.remotePort != port { try await Task.sleep(for: .milliseconds(20)) }
        state.startNearbyApproval(.init(id: "receiver", name: "Other Mac", protocolVersion: 1, model: nil, endpoints: []))
        let task = try #require(state.nearbyApprovalTask)
        for _ in 0..<100 where !redeemSuspended { try await Task.sleep(for: .milliseconds(10)) }
        #expect(redeemSuspended)
        #expect(exchange.issues == 1)
        let request = try #require(exchange.calls.first { $0.url?.path == "/pair" })
        struct Body: Decodable { let peer: RemotePeerAdvertisement }
        let ad = try JSONDecoder().decode(Body.self, from: #require(request.httpBody)).peer
        let counterCode = try #require(ad.counterCode)
        state.config.remote.enabled = false
        state.refreshRemoteAccessState()
        await task.value
        #expect(state.nearbyApprovalState == .cancelled)
        #expect(exchange.coordinator.entries.first?.phase == .cancelled)
        #expect(throws: RemoteServerError.unauthorized) {
            try state.remotePairing.redeemPeer(code: counterCode, deviceName: "Receiver", peerServerId: "receiver")
        }
    }

    private final class MemoryStore: PersistenceStoreProtocol {
        private var files: [URL: Data] = [:]
        private let lock = NSLock()

        func write<T: Encodable>(_ value: T, to url: URL) throws {
            let data = try JSONEncoder().encode(value)
            lock.lock()
            defer { lock.unlock() }
            files[url] = data
        }

        func readIfExists<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
            lock.lock()
            let data = files[url]
            lock.unlock()
            return try data.map { try JSONDecoder().decode(type, from: $0) }
        }
    }

    private struct ProjectMemoryStore: PersistenceStoreProtocol {
        let projectsFile: ProjectsFile
        let spacesFile: SpacesFile?

        init(projectsFile: ProjectsFile, spacesFile: SpacesFile? = nil) {
            self.projectsFile = projectsFile
            self.spacesFile = spacesFile
        }

        func write<T: Encodable>(_: T, to _: URL) throws {}

        func readIfExists<T: Decodable>(_ type: T.Type, from _: URL) throws -> T? {
            if type == ProjectsFile.self {
                return projectsFile as? T
            }
            if type == SpacesFile.self {
                return spacesFile as? T
            }
            if type == AppConfig.self {
                return AppConfig.defaults as? T
            }
            return nil
        }
    }

    @Test func sshManagersPersistMachineIdentityWhileWebSocketAccessRemainsDisabled() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let store = MemoryStore()
        var config = AppConfig.defaults
        config.remote.enabled = false
        config.remote.serverId = ""
        try store.write(config, to: Paths.appConfigFile)
        let project = ProjectConfig(
            id: UUID().uuidString,
            name: "Remote",
            path: RemotePath.virtual(host: "identity.test", realPath: repository.path),
            color: "blue",
            addedAt: Date(),
            host: "identity.test"
        )
        try store.write(ProjectsFile(projects: [project]), to: Paths.projectsFile)
        let worktree = Worktree(
            id: UUID().uuidString,
            projectId: project.id,
            name: "main",
            branch: "main",
            path: URL(fileURLWithPath: project.path),
            status: .clean,
            lastActivity: Date()
        )
        let state = AppState(store: store)
        state.projectsManager.insertOptimisticWorktree(worktree)
        #expect(state.config.remote.serverId.isEmpty)
        #expect(state.remoteServer == nil)

        let manager = try #require(state.acpManager(for: worktree))
        let identity = try #require(manager.remoteServerIdProvider())
        #expect(!identity.isEmpty)
        #expect(state.config.remote.serverId == identity)
        #expect(!state.config.remote.enabled)
        #expect(state.remoteServer == nil)

        let persisted = try #require(try store.readIfExists(AppConfig.self, from: Paths.appConfigFile))
        #expect(persisted.remote.serverId == identity)
        #expect(!persisted.remote.enabled)

        let secondWorktree = Worktree(
            id: UUID().uuidString,
            projectId: project.id,
            name: "topic",
            branch: "topic",
            path: worktree.path.appendingPathComponent("topic"),
            status: .clean,
            lastActivity: Date()
        )
        state.projectsManager.insertOptimisticWorktree(secondWorktree)
        let secondManager = try #require(state.acpManager(for: secondWorktree))
        #expect(secondManager.remoteServerIdProvider() == identity)
        #expect(!state.config.remote.enabled)
        #expect(state.remoteServer == nil)

        let reloadedState = AppState(store: store)
        #expect(reloadedState.config.remote.serverId == identity)
        #expect(!reloadedState.config.remote.enabled)
        #expect(reloadedState.remoteServer == nil)
        reloadedState.projectsManager.insertOptimisticWorktree(worktree)
        let reloadedManager = try #require(reloadedState.acpManager(for: worktree))
        #expect(reloadedManager.remoteServerIdProvider() == identity)
        #expect(!reloadedState.config.remote.enabled)
        #expect(reloadedState.remoteServer == nil)
    }

    @Test func appStateRemoteServerPublishesAndRefreshesConfiguredAccessState() async throws {
        let preferredPort = try availableTCPPort()
        let state = AppState(store: MemoryStore())
        state.config.remote.enabled = true
        state.config.remote.port = preferredPort
        state.config.remote.allowedHosts = ["custom-a.example"]
        state.syncRemoteServer()
        defer {
            state.config.remote.enabled = false
            state.syncRemoteServer()
        }

        let port = try await remoteServerPort(state)
        #expect(state.remotePort == port)
        #expect(state.remoteAdvertisedAddresses.contains {
            $0.host == "custom-a.example" && $0.port == port
        })
        #expect(try await statusCode(port: port, host: "custom-a.example", path: "/health") == 200)

        state.config.remote.allowedHosts = ["custom-b.example"]
        state.syncRemoteServer()

        #expect(state.remoteAdvertisedAddresses.contains {
            $0.host == "custom-b.example" && $0.port == port
        })
        #expect(!state.remoteAdvertisedAddresses.contains { $0.host == "custom-a.example" })
        #expect(try await statusCode(port: port, host: "custom-b.example", path: "/health") == 200)
        #expect(try await statusCode(port: port, host: "custom-a.example", path: "/health") == 403)

        let infoData = try await data(port: port, host: "custom-b.example", path: "/remote-info")
        let snapshot = try JSONDecoder().decode(RemoteDiagnosticsSnapshot.self, from: infoData)
        #expect(snapshot.addresses == state.remoteAdvertisedAddresses)

        state.config.remote.enabled = false
        state.syncRemoteServer()
        #expect(state.remotePort == nil)
        #expect(state.remoteAdvertisedAddresses.isEmpty)
    }

    @Test func remoteRenameSessionUpdatesManualSessionTitleAndOpenTab() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let worktreeId: String
        do {
            let state = makeRemoteRenameState()
            worktreeId = try #require(state.selectedWorktreeId)
            cleanupWorktreeId = worktreeId

            state.openNewACPSession(agentID: "test-agent")
            let tab = try #require(acpTabs(in: state).first)
            let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
            let session = try #require(manager.placeholderSession(id: tab.sessionId))

            // What a Remote rename does: the host renames the row, then the
            // presenter retitles the tab.
            try state.host.sessions.rename(tab.sessionId, title: "  Remote Title  ", caller: .app)
            state.sessionRenamed(tab.sessionId, title: "Remote Title")

            #expect(session.title == "Remote Title")
            #expect(session.titleSource == .manual)
            #expect(state.tabs.tabs(forWorktree: worktreeId).first?.title == "Remote Title")
        }
    }

    @Test func remoteSessionSummariesCollapseRowsForSameRemoteSession() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let session = try #require(manager.placeholderSession(id: tab.sessionId))
        session.remoteSessionId = "remote-shared"
        try await seedStoredSession(
            id: tab.sessionId,
            title: "New session",
            titleSource: .placeholder,
            updatedAt: 1,
            in: manager
        )
        try await seedStoredSession(
            id: "historical-copy",
            title: "Actual Remote Title",
            titleSource: .manual,
            remoteSessionId: "remote-shared",
            updatedAt: 2,
            in: manager
        )

        let summaries = await state.sessionSummaries()

        #expect(summaries.count == 1)
        #expect(summaries.first?.id == tab.sessionId)
        #expect(summaries.first?.title == "Actual Remote Title")
        #expect(summaries.first?.isActive == true)
        #expect(summaries.first?.updatedAt == 2)
    }

    @Test func remoteSessionSummariesMarkStoredRowsWithoutTabsInactive() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        try await seedStoredSession(
            id: "historical-\(UUID().uuidString)",
            title: "Historical",
            titleSource: .manual,
            updatedAt: 42,
            in: manager
        )

        let summaries = await state.sessionSummaries()
        let historical = try #require(summaries.first { $0.title == "Historical" })
        #expect(!historical.isActive)
        #expect(historical.projectId == state.projects.first?.id)
        #expect(historical.worktreeId == worktreeId)
        #expect(historical.updatedAt == 42)
    }

    @Test func openingUncachedStoredSessionUsesPersistedTitleForTab() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let id = "uncached-\(UUID().uuidString)"
        let now = Int64(Date().timeIntervalSince1970)
        try await manager.persistence.upsertSession(.init(
            id: id,
            agentId: "test-agent",
            title: "Persisted Title",
            titleSource: .manual,
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: now,
            updatedAt: now,
            lastOpenedAt: now,
            archived: false
        ))
        #expect(!manager.sessionRows.contains { $0.id == id })

        await state.openExistingACPSession(sessionId: id)

        let tab = try #require(acpTabs(in: state).first { $0.sessionId == id })
        #expect(tab.title == "Persisted Title")
    }

    /// Session tabs and Git status are in the Remote session list but not in
    /// host events, so their changes announce a list change of their own.
    @Test func sessionTabAndStatusChangesAnnounceASessionListChange() async throws {
        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        defer { cleanupRemoteRenameFiles(worktreeId: worktreeId) }
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let id = "history-\(UUID().uuidString)"
        try await seedStoredSession(id: id, title: "History", in: manager)
        var changes = 0
        let subscription = try #require(state.sessionListChanges).observe { changes += 1 }
        defer { subscription.cancel() }

        func waitForChange(after count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while changes == count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(await state.openSessionTab(for: id) == .success)
        try await waitForChange(after: 0)
        let afterOpen = changes
        #expect(afterOpen > 0)
        // Moving another kind of tab ahead of a session tab moves its index.
        let commit = state.tabs.appendCommit(worktreeId: worktreeId, sha: "abc", title: "abc")
        let sessionTab = try #require(state.tabs.tabs(forWorktree: worktreeId).first {
            if case .acpSession(let tab) = $0 { tab.sessionId == id } else { false }
        })
        state.tabs.moveTab(worktreeId: worktreeId, fromId: commit.id, toId: sessionTab.id)
        try await waitForChange(after: afterOpen)
        let afterMove = changes
        #expect(afterMove > afterOpen)
        #expect(await state.closeSessionTab(for: id) == .success)
        try await waitForChange(after: afterMove)
        let afterClose = changes
        #expect(afterClose > afterMove)

        defer {
            let store = WorktreeStatusStore.shared
            store.prune(keepingPaths: Set(store.statuses.keys).subtracting([manager.worktreePath]))
        }
        WorktreeStatusStore.shared.apply([manager.worktreePath: .dirty(fileCount: 3, conflictCount: 0)])
        try await waitForChange(after: afterClose)
        #expect(changes > afterClose)
    }

    @Test func remoteSessionTabActionsOpenAndCloseAStoredSessionOnTheHost() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let id = "history-\(UUID().uuidString)"
        try await seedStoredSession(id: id, title: "History", in: manager)

        // A close arriving while an open is suspended in hydration waits for
        // it instead of finding no tab and letting the open add one after.
        let overlappingOpen = Task { await state.openSessionTab(for: id) }
        let overlappingClose = Task { await state.closeSessionTab(for: id) }
        #expect(await overlappingOpen.value == .success)
        #expect(await overlappingClose.value == .success)
        #expect(!acpTabs(in: state).contains { $0.sessionId == id })

        let hostActiveTab = state.tabs.activeTabId(forWorktree: worktreeId)
        #expect(hostActiveTab != nil)
        #expect(await state.openSessionTab(for: id) == .success)
        #expect(state.tabs.activeTabId(forWorktree: worktreeId) == hostActiveTab)
        // No view retains the new tab here, so its hydrated transcript is not kept.
        #expect(manager.liveSession(for: id) == nil)
        #expect(await state.openSessionTab(for: id) == .success)
        #expect(acpTabs(in: state).filter { $0.sessionId == id }.count == 1)
        #expect(await state.sessionSummaries().first { $0.id == id }?.isActive == true)

        #expect(await state.closeSessionTab(for: id) == .success)
        #expect(!acpTabs(in: state).contains { $0.sessionId == id })
        let closed = try #require(await state.sessionSummaries().first { $0.id == id })
        #expect(!closed.isActive)
        #expect(state.canReopenClosedTab)
    }

    @Test(arguments: [true, false])
    func remoteOpenSessionTabRejectsASessionArchivedOrDeletedByAnotherProcess(archived: Bool) async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let id = "archived-elsewhere-\(UUID().uuidString)"
        try await seedStoredSession(id: id, title: "Stale", in: manager)
        if archived {
            try await manager.persistence.setArchived(id: id, archived: true)
        } else {
            try await manager.persistence.deleteSession(id: id)
        }
        #expect(manager.sessionRows.contains { $0.id == id && !$0.archived })

        #expect(await state.openSessionTab(for: id) == .failure(
            archived ? "This session is archived." : "This session is no longer available."))
        #expect(!acpTabs(in: state).contains { $0.sessionId == id })
    }

    @Test func remoteOpenSessionTabUsesTheTitleRenamedByAnotherProcess() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let id = "renamed-elsewhere-\(UUID().uuidString)"
        try await seedStoredSession(id: id, title: "Old Title", in: manager)
        #expect(await manager.persistedSessionRow(id: id)?.title == "Old Title")
        var renamed = try #require(try await manager.persistence.loadSession(id: id))
        renamed.title = "New Title"
        try await manager.persistence.upsertSession(renamed)

        #expect(await state.openSessionTab(for: id) == .success)
        #expect(acpTabs(in: state).first { $0.sessionId == id }?.title == "New Title")
    }

    @Test(arguments: [true, false])
    func remoteSessionTabActionsFailForArchivedOrUnknownSessions(archived: Bool) async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let id = "gone-\(UUID().uuidString)"
        if archived {
            try await seedStoredSession(id: id, title: "Archived", archived: true, in: manager)
        }

        #expect(await state.openSessionTab(for: id) != .success)
        #expect(await state.closeSessionTab(for: id) != .success)
        #expect(!acpTabs(in: state).contains { $0.sessionId == id })
    }

    @Test func remoteSessionSummariesPreferLivePlaceholderOverStoredDuplicate() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        let session = try #require(manager.placeholderSession(id: tab.sessionId))
        session.remoteSessionId = "remote-shared"
        await manager.flushPersistence()
        let mirrorOwner = try ACPSessionManager(
            worktreeId: worktreeId,
            worktreePath: "/tmp/mirror-owner",
            store: ACPSessionStore(path: Paths.acpSessionsDB(forWorktreeId: worktreeId).path),
            instanceId: "mirror-owner",
            pid: Int64(getpid())
        )
        _ = try #require(mirrorOwner.placeholderSession(id: tab.sessionId))
        #expect(await mirrorOwner.acquireWriterLease(sessionId: tab.sessionId))
        #expect(!(await manager.acquireWriterLease(sessionId: tab.sessionId)))
        #expect(manager.isMirror(sessionId: tab.sessionId))
        try await seedStoredSession(
            id: tab.sessionId,
            title: "New session",
            titleSource: .placeholder,
            updatedAt: 1,
            lastOpenedAt: 1,
            in: manager
        )
        try await seedStoredSession(
            id: "historical-copy",
            title: "Actual Remote Title",
            titleSource: .manual,
            remoteSessionId: "remote-shared",
            updatedAt: 2,
            lastOpenedAt: 2,
            in: manager
        )

        let summaries = await state.sessionSummaries()

        #expect(summaries.count == 1)
        #expect(summaries.first?.id == tab.sessionId)
        #expect(summaries.first?.title == "Actual Remote Title")
        await mirrorOwner.releaseWriterLease(sessionId: tab.sessionId)
    }

    @Test func remoteSessionSummariesKeepDifferentAgentsWithSameRemoteSessionId() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        try await seedStoredSession(
            id: "codex-session",
            agentId: "codex",
            title: "Codex Session",
            titleSource: .manual,
            remoteSessionId: "remote-shared",
            in: manager
        )
        try await seedStoredSession(
            id: "claude-session",
            agentId: "claude",
            title: "Claude Session",
            titleSource: .manual,
            remoteSessionId: "remote-shared",
            in: manager
        )

        let summaries = await state.sessionSummaries()

        #expect(summaries.map(\.id).contains("codex-session"))
        #expect(summaries.map(\.id).contains("claude-session"))
    }

    @Test func remoteRenameSessionUpdatesNonLiveRecentSession() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let worktreeId: String
        let sessionId = "recent-\(UUID().uuidString)"
        do {
            let state = makeRemoteRenameState()
            worktreeId = try #require(state.selectedWorktreeId)
            cleanupWorktreeId = worktreeId
            state.openNewACPSession(agentID: "test-agent")
            let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
            try await seedStoredSession(id: sessionId, title: "Recent", in: manager)

            try state.host.sessions.rename(sessionId, title: "Recent Remote", caller: .app)

            let summaries = await state.sessionSummaries()
            #expect(summaries.first(where: { $0.id == sessionId })?.title == "Recent Remote")
            #expect(summaries.first(where: { $0.id == sessionId })?.isActive == false)
        }
        do {
            let store = try ACPSessionStore(path: Paths.acpSessionsDB(forWorktreeId: worktreeId).path)
            let row = try #require(try store.loadSession(id: sessionId))
            #expect(row.title == "Recent Remote")
            #expect(row.titleSource == .manual)
        }
    }

    @Test func remoteRenameSessionRejectsArchivedSession() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let worktreeId: String
        let sessionId = "archived-\(UUID().uuidString)"
        do {
            let state = makeRemoteRenameState()
            worktreeId = try #require(state.selectedWorktreeId)
            cleanupWorktreeId = worktreeId
            state.openNewACPSession(agentID: "test-agent")
            let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
            try await seedStoredSession(id: sessionId, title: "Archived", archived: true, in: manager)

            #expect(throws: SessionRefusal.self) {
                try state.host.sessions.rename(sessionId, title: "Remote Title", caller: .app)
            }
            #expect(manager.liveSession(for: sessionId) == nil)
        }
    }

    @Test func remoteRenameSessionUpdatesMirrorSessionWithoutWriterLease() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let worktreeId: String
        let sessionId: String
        do {
            let state = makeRemoteRenameState()
            worktreeId = try #require(state.selectedWorktreeId)
            cleanupWorktreeId = worktreeId
            state.openNewACPSession(agentID: "test-agent")
            let tab = try #require(acpTabs(in: state).first)
            sessionId = tab.sessionId
            let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
            let session = try #require(manager.placeholderSession(id: sessionId))
            await manager.flushPersistence()
            let mirrorOwner = try ACPSessionManager(
                worktreeId: worktreeId,
                worktreePath: "/tmp/mirror-owner",
                store: ACPSessionStore(path: Paths.acpSessionsDB(forWorktreeId: worktreeId).path),
                instanceId: "mirror-owner",
                pid: Int64(getpid())
            )
            let writerSession = try #require(mirrorOwner.placeholderSession(id: sessionId))
            #expect(await mirrorOwner.acquireWriterLease(sessionId: sessionId))
            #expect(!(await manager.acquireWriterLease(sessionId: sessionId)))
            #expect(manager.isMirror(sessionId: sessionId))

            try state.host.sessions.rename(sessionId, title: "Mirror Title", caller: .app)
            state.sessionRenamed(sessionId, title: "Mirror Title")
            await manager.flushPersistence()

            #expect(session.title == "Mirror Title")
            #expect(session.titleSource == .manual)
            #expect(state.tabs.tabs(forWorktree: worktreeId).first?.title == "Mirror Title")
            #expect(writerSession.title == "New session")
            writerSession.autoRunEnabled = true
            mirrorOwner.persist(writerSession)
            await mirrorOwner.releaseWriterLease(sessionId: sessionId)
        }

        do {
            let store = try ACPSessionStore(path: Paths.acpSessionsDB(forWorktreeId: worktreeId).path)
            let row = try #require(try store.loadSession(id: sessionId))
            #expect(row.title == "Mirror Title")
            #expect(row.titleSource == .manual)
            #expect(row.autoRun)
        }
    }

    @Test func remoteWorktreesIncludeVisibleProjectWorktrees() async throws {
        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)

        let worktrees = await RemoteGatewayHostCalls.host(state.host).worktrees()

        #expect(worktrees.contains { $0.id == worktreeId })
        #expect(worktrees.first { $0.id == worktreeId }?.projectName == "test")
    }

    @Test func remoteWorktreesFilterTransientOperationStates() async throws {
        let state = makeRemoteRenameState()
        let baseWorktree = try #require(state.selectedWorktreeId.flatMap { selected in
            state.projectsManager.visibleWorktrees(projectId: state.projects[0].id).first { $0.id == selected }
        })
        let creating = remoteWorktreeCopy(baseWorktree, id: "creating", name: "creating")
        let deleting = remoteWorktreeCopy(baseWorktree, id: "deleting", name: "deleting")
        let createFailed = remoteWorktreeCopy(baseWorktree, id: "create-failed", name: "create-failed")
        let deleteFailed = remoteWorktreeCopy(baseWorktree, id: "delete-failed", name: "delete-failed")
        state.projectsManager.insertOptimisticWorktree(creating)
        state.projectsManager.insertOptimisticWorktree(deleting)
        state.projectsManager.insertOptimisticWorktree(createFailed)
        state.projectsManager.insertOptimisticWorktree(deleteFailed)
        state.projectsManager.setOperationState(forWorktreeId: creating.id, projectId: creating.projectId, state: .creating)
        state.projectsManager.setOperationState(forWorktreeId: deleting.id, projectId: deleting.projectId, state: .deleting(projectId: deleting.projectId))
        state.projectsManager.setOperationState(
            forWorktreeId: createFailed.id,
            projectId: createFailed.projectId,
                        state: .createFailed(
                projectId: createFailed.projectId,
                message: "failed",
                base: "main",
                ggWorktreeMode: .inherit,
                launchSurface: .none,
                issueAttachment: nil
            )
        )
        state.projectsManager.setOperationState(forWorktreeId: deleteFailed.id, projectId: deleteFailed.projectId, state: .deleteFailed(message: "failed"))

        let ids = Set(await RemoteGatewayHostCalls.host(state.host).worktrees().map(\.id))

        #expect(!ids.contains(creating.id))
        #expect(!ids.contains(deleting.id))
        #expect(!ids.contains(createFailed.id))
        #expect(ids.contains(deleteFailed.id))
    }

    @Test func remoteAgentsIncludeEnabledACPCapableAgentsOnly() async throws {
        let state = makeRemoteRenameState()
        let customAgent = AgentDefinition(
            id: "custom-agent",
            displayName: "Custom Agent",
            binary: "custom-agent",
            binaryOverride: nil,
            promptModeArgs: [],
            bypassPermissionsFlag: nil,
            extraTerminalArgs: nil,
            isBuiltin: false,
            isEnabled: true,
            builtinLogoAssetName: nil
        )
        state.agentRegistry = AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: true, binaryOverride: nil, extraTerminalArgs: nil),
                "codex": BuiltinAgentState(isEnabled: false, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [customAgent],
            installedIds: ["claude", "codex", "custom-agent"]
        )
        let claudeName = try #require(state.agentRegistry.enabled().first { $0.id == "claude" }?.displayName)

        let agents = RemoteGatewayHostCalls.host(state.host).agents()

        #expect(agents == [RemoteAgentOption(id: "claude", name: claudeName, isDefault: true)])
    }

    @Test func remoteAgentsPreserveNativeACPLaunchOrder() async throws {
        let state = makeRemoteRenameState()
        state.agentRegistry = AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: false, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [],
            installedIds: ["codex", "gemini"]
        )

        let agents = RemoteGatewayHostCalls.host(state.host).agents()

        #expect(agents.map(\.id) == ["gemini", "codex"])
        #expect(agents.map(\.isDefault) == [true, false])
    }

    @Test func remoteAgentsAdvertiseRememberedModelsAndEfforts() async throws {
        let state = makeRemoteRenameState()
        state.agentRegistry = AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: false, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [],
            installedIds: ["codex", "gemini"]
        )
        state.acpModelCatalog.record(agentID: "codex", models: [.init(id: "gpt-5", name: "GPT-5")])
        state.acpModelCatalog.recordEffort(agentID: "codex", thinking: ChipSpec(
            source: .configOption(id: "reasoning_effort"),
            options: [.init(id: "high", name: "High", description: nil)],
            currentId: nil))

        let agents = RemoteGatewayHostCalls.host(state.host).agents()

        #expect(agents.first { $0.id == "codex" }?.models == [RemoteModelOption(id: "gpt-5", name: "GPT-5")])
        #expect(agents.first { $0.id == "gemini" }?.models == nil)
        #expect(agents.first { $0.id == "codex" }?.efforts == [RemoteEffortOption(id: "high", name: "High")])
        #expect(agents.first { $0.id == "gemini" }?.efforts == nil)
    }

    @Test(arguments: [true, false])
    func createRemoteSessionQueuesTheRequestedModelAndEffortForTheFirstTurn(effortRemembered: Bool) async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId { cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId) }
        }
        let state = makeRemoteRenameState()
        state.agentRegistry = AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: true, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [],
            installedIds: ["claude"]
        )
        if effortRemembered {
            state.acpModelCatalog.recordEffort(agentID: "claude", thinking: ChipSpec(
                source: .configOption(id: "effort"),
                options: [.init(id: "high", name: "High", description: nil)],
                currentId: nil))
        }
        state.core.sessionAttachScheduler = { _, _ in }
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId

        let result = await createRemoteSession(state,
            worktreeId: worktreeId, agentId: "claude", modelId: "opus", effortId: "high")

        guard case .success(let summary) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        #expect(manager.pendingModel[summary.id] == "opus")
        #expect(manager.pendingConfigOptionValues[summary.id]?["effort"]
            == (effortRemembered ? .string("high") : nil))
    }

    @Test func createRemoteSessionSelectsWorktreeAppendsTabAndReturnsSummary() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        state.agentRegistry = AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: true, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [],
            installedIds: ["claude"]
        )
        var scheduledAttach: (managerWorktreeId: String, sessionId: String)?
        state.core.sessionAttachScheduler = { (manager: ACPSessionManager, sessionId: ACPSession.ID) in
            scheduledAttach = (manager.worktreeId, sessionId)
        }
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId

        let result = await createRemoteSession(state, worktreeId: worktreeId, agentId: "claude")

        guard case .success(let summary) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(summary.agentId == "claude")
        #expect(summary.title == "New session")
        #expect(summary.worktree?.worktreeName != nil)
        #expect(summary.worktree?.metricsAvailable == false)
        #expect(state.selectedWorktreeId == worktreeId)
        let tab = try #require(firstACPTab(in: state, worktreeId: worktreeId))
        #expect(tab.sessionId == summary.id)
        #expect(state.tabs.activeTabId(forWorktree: worktreeId) == tab.id)
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        #expect(manager.liveSession(for: summary.id) != nil)
        let row = try #require(manager.sessionRows.first { $0.id == summary.id })
        #expect(summary.projectId == state.projects.first?.id)
        #expect(summary.worktreeId == worktreeId)
        #expect(summary.updatedAt == row.updatedAt)
        #expect(scheduledAttach?.managerWorktreeId == worktreeId)
        #expect(scheduledAttach?.sessionId == summary.id)
    }

    @Test func createRemoteSessionSwitchesSpaceBeforeSelectingWorktree() async throws {
        var cleanupWorktreeIds: [String] = []
        defer {
            cleanupWorktreeIds.forEach(cleanupRemoteRenameFiles)
        }

        let firstProject = ProjectConfig(
            id: UUID().uuidString,
            name: "first",
            path: "/tmp/first-\(UUID().uuidString)",
            color: "blue",
            addedAt: Date()
        )
        let secondProject = ProjectConfig(
            id: UUID().uuidString,
            name: "second",
            path: "/tmp/second-\(UUID().uuidString)",
            color: "green",
            addedAt: Date()
        )
        let firstSpaceId = "space-\(UUID().uuidString)"
        let secondSpaceId = "space-\(UUID().uuidString)"
        let spaces = SpacesFile(
            version: 1,
            activeSpaceId: firstSpaceId,
            spaces: [
                SpaceConfig(
                    id: firstSpaceId,
                    name: "First",
                    emoji: "1",
                    projectIds: [firstProject.id],
                    lastSelectedWorktreeId: nil,
                    createdAt: Date()
                ),
                SpaceConfig(
                    id: secondSpaceId,
                    name: "Second",
                    emoji: "2",
                    projectIds: [secondProject.id],
                    lastSelectedWorktreeId: nil,
                    createdAt: Date()
                ),
            ]
        )
        let state = AppState(store: ProjectMemoryStore(
            projectsFile: ProjectsFile(projects: [firstProject, secondProject]),
            spacesFile: spaces
        ))
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: firstProject.path).appendingPathComponent(".git"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: secondProject.path).appendingPathComponent(".git"),
            withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(atPath: firstProject.path)
            try? FileManager.default.removeItem(atPath: secondProject.path)
        }
        state.agentRegistry = AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: true, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [],
            installedIds: ["claude"]
        )
        var scheduledAttach: (managerWorktreeId: String, sessionId: String)?
        state.core.sessionAttachScheduler = { manager, sessionId in
            scheduledAttach = (manager.worktreeId, sessionId)
        }
        let firstWorktree = Worktree(
            id: UUID().uuidString,
            projectId: firstProject.id,
            name: "main",
            branch: "main",
            path: URL(fileURLWithPath: firstProject.path),
            status: .clean,
            lastActivity: Date(),
            lineageID: WorktreeService.localLineageID(forWorktreeAt: URL(fileURLWithPath: firstProject.path))
        )
        let secondWorktree = Worktree(
            id: UUID().uuidString,
            projectId: secondProject.id,
            name: "main",
            branch: "main",
            path: URL(fileURLWithPath: secondProject.path),
            status: .clean,
            lastActivity: Date(),
            lineageID: WorktreeService.localLineageID(forWorktreeAt: URL(fileURLWithPath: secondProject.path))
        )
        cleanupWorktreeIds = [firstWorktree.id, secondWorktree.id]
        state.projectsManager.insertOptimisticWorktree(firstWorktree)
        state.projectsManager.insertOptimisticWorktree(secondWorktree)
        state.selectedWorktreeId = firstWorktree.id

        let result = await createRemoteSession(state, worktreeId: secondWorktree.id, agentId: "claude")

        guard case .success(let summary) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(state.spacesManager.activeSpaceId == secondSpaceId)
        #expect(state.selectedWorktreeId == secondWorktree.id)
        #expect(state.spacesManager.space(id: secondSpaceId)?.lastSelectedWorktreeId == secondWorktree.id)
        #expect(summary.worktree?.metricsAvailable == false)
        let tab = try #require(firstACPTab(in: state, worktreeId: secondWorktree.id))
        #expect(tab.sessionId == summary.id)
        #expect(state.tabs.activeTabId(forWorktree: secondWorktree.id) == tab.id)
        #expect(scheduledAttach?.managerWorktreeId == secondWorktree.id)
        #expect(scheduledAttach?.sessionId == summary.id)
    }

    @Test func createRemoteSessionRejectsMissingWorktree() async throws {
        let state = makeRemoteRenameState()

        let result = await createRemoteSession(state, worktreeId: "missing", agentId: "claude")

        #expect(result == .failure("Worktree is no longer available."))
    }

    @Test func createRemoteSessionRejectsMissingAgent() async throws {
        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)

        let result = await createRemoteSession(state, worktreeId: worktreeId, agentId: "missing")

        #expect(result == .failure("Agent is no longer available."))
    }

    @Test func createRemoteSessionRejectsDisabledOrNonACPAgent() async throws {
        let state = makeRemoteRenameState()
        let customAgent = AgentDefinition(
            id: "custom-agent",
            displayName: "Custom Agent",
            binary: "custom-agent",
            binaryOverride: nil,
            promptModeArgs: [],
            bypassPermissionsFlag: nil,
            extraTerminalArgs: nil,
            isBuiltin: false,
            isEnabled: true,
            builtinLogoAssetName: nil
        )
        state.agentRegistry = AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: false, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [customAgent],
            installedIds: ["claude", "custom-agent"]
        )
        let worktreeId = try #require(state.selectedWorktreeId)

        let disabled = await createRemoteSession(state, worktreeId: worktreeId, agentId: "claude")
        let nonACP = await createRemoteSession(state, worktreeId: worktreeId, agentId: "custom-agent")

        #expect(disabled == .failure("Agent is no longer available."))
        #expect(nonACP == .failure("Agent is no longer available."))
    }

    /// The list drives worktree creation, so folder projects are left out.
    @Test func remoteProjectsPreserveConfiguredGitProjectIDsAndNaming() async {
        let firstProject = ProjectConfig(
            id: "project-first",
            name: "First Project",
            path: "/tmp/first-project",
            color: "blue",
            addedAt: Date()
        )
        let secondProject = ProjectConfig(
            id: "project-second",
            name: "Second Project",
            path: "/tmp/second-project",
            color: "green",
            addedAt: Date(),
            worktreeBranchTemplate: "project/{name}"
        )
        let folder = ProjectConfig(
            id: "project-folder", name: "Notes", path: "/tmp/notes", color: "red", addedAt: Date(), kind: .folder)
        let state = AppState(store: ProjectMemoryStore(
            projectsFile: ProjectsFile(projects: [firstProject, folder, secondProject])
        ))
        state.config.worktrees.branchPrefix = "feature/"
        state.config.worktrees.branchTemplate = "global/{name}"

        let projects = await RemoteGatewayHostCalls.host(state.host).projects()

        #expect(projects.map(\.id) == ["project-first", "project-second"])
        #expect(projects.map(\.name) == ["First Project", "Second Project"])
        #expect(projects.map { $0.branchNaming?.compose(name: "Mobile Picker") } == ["global/mobile-picker", "project/mobile-picker"])
    }

    @Test func remoteBranchesReturnsBranchesAndPrefersMain() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let project = ProjectConfig(
            id: "project-branches",
            name: "Branch Project",
            path: repository.path,
            color: "blue",
            addedAt: Date()
        )
        let state = AppState(store: ProjectMemoryStore(
            projectsFile: ProjectsFile(projects: [project])
        ))

        let result = await RemoteGatewayHostCalls.host(state.host).branches(project.id)

        guard case let .success(branches, preferredBase) = result else {
            Issue.record("expected branch list success, got \(result)")
            return
        }
        #expect(branches.contains("main"))
        #expect(branches.contains("feature/remote"))
        #expect(preferredBase == "main")
    }

    @Test func remoteBranchesRejectsMissingProject() async {
        let state = AppState(store: ProjectMemoryStore(projectsFile: ProjectsFile(projects: [])))

        let result = await RemoteGatewayHostCalls.host(state.host).branches("missing-project")

        #expect(result == .failure("Repository is no longer available."))
    }

    /// An empty `typed` asks the host for a temporary name, recorded as
    /// pending so the first prompt renames it. Like that rename, it follows
    /// the naming rule even when the client opts out.
    @Test(arguments: [(nil, "phone", "feature/phone"), (false, "phone", "phone"), (nil, "", "feature/"), (false, "", "feature/")]
          as [(Bool?, String, String)])
    func remoteSessionsProviderCreatesWorktreeSessionAndFocusesIt(useBranchNaming: Bool?, typed: String, expectedBranch: String) async throws {
        let repository = try await makeRemoteBranchesRepository()
        let worktreeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-create-root-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: worktreeRoot)
            try? FileManager.default.removeItem(at: repository)
        }
        let project = ProjectConfig(
            id: "project-remote-create",
            name: "Remote Create",
            path: repository.path,
            color: "blue",
            addedAt: Date()
        )
        let state = AppState(store: ProjectMemoryStore(
            projectsFile: ProjectsFile(projects: [project])
        ))
        state.config.worktrees.rootPath = worktreeRoot.path
        state.config.worktrees.pathTemplate = "{worktreeRoot}/{repo}-{branch}"
        state.agentRegistry = enabledClaudeRegistry()
        state.core.sessionAttachScheduler = { _, _ in }

        let result = await createRemoteWorktreeSession(
            state, projectId: project.id, base: "main", branch: typed, agentId: "claude",
            caller: .remotePeer(deviceID: "phone"), branchPrefix: "feature/", useBranchNaming: useBranchNaming
        )

        guard case let .success(summary) = result else {
            Issue.record("expected combined creation success, got \(result)")
            return
        }
        let worktree = try #require(summary.worktree)
        let worktreeId = Worktree.makeId(path: URL(fileURLWithPath: worktree.path))
        defer { cleanupRemoteRenameFiles(worktreeId: worktreeId) }
        let pending = state.projectsManager.pendingAutoBranchName(projectId: project.id, worktreeId: worktreeId)
        if typed.isEmpty {
            #expect(worktree.branch.hasPrefix(expectedBranch) && worktree.branch.count > expectedBranch.count)
            #expect(pending == worktree.branch)
        } else {
            #expect(worktree.branch == expectedBranch)
            #expect(pending == nil)
        }
        #expect(FileManager.default.fileExists(atPath: worktree.path))
        #expect(state.selectedWorktreeId == worktreeId)
        let tab = try #require(firstACPTab(in: state, worktreeId: worktreeId))
        #expect(tab.sessionId == summary.id)
        #expect(state.tabs.activeTabId(forWorktree: worktreeId) == tab.id)
    }

    @Test func remoteCreateWorktreeSessionRejectsMissingProjectAndInvalidBranchSafely() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let project = ProjectConfig(
            id: "project-remote-reject",
            name: "Remote Reject",
            path: repository.path,
            color: "blue",
            addedAt: Date()
        )
        let state = AppState(store: ProjectMemoryStore(
            projectsFile: ProjectsFile(projects: [project])
        ))
        state.agentRegistry = enabledClaudeRegistry()
        var branchLookupCount = 0
        state.core.worktreeBranchLoader = { _ in
            branchLookupCount += 1
            return ["main"]
        }

        let missing = await createRemoteWorktreeSession(state,
            projectId: "missing",
            base: "main",
            branch: "feature/phone",
            agentId: "claude"
        )
        let invalid = await createRemoteWorktreeSession(state,
            projectId: project.id,
            base: "main",
            branch: "bad..branch",
            agentId: "claude"
        )
        let invalidAgent = await createRemoteWorktreeSession(state,
            projectId: project.id,
            base: "main",
            branch: "feature/phone",
            agentId: "missing-agent"
        )
        #expect(branchLookupCount == 0)

        let missingBase = await createRemoteWorktreeSession(state,
            projectId: project.id,
            base: "missing-base",
            branch: "feature/phone",
            agentId: "claude"
        )
        let invalidBase = await createRemoteWorktreeSession(state,
            projectId: project.id,
            base: "bad..base",
            branch: "feature/phone",
            agentId: "claude"
        )

        #expect(missing == .failure(
            stage: .worktree,
            message: "Repository is no longer available.",
            worktreeId: nil
        ))
        #expect(invalid == .failure(
            stage: .worktree,
            message: "Could not create worktree.",
            worktreeId: nil
        ))
        #expect(invalidAgent == .failure(
            stage: .worktree,
            message: "Could not create worktree.",
            worktreeId: nil
        ))
        #expect(missingBase == .failure(
            stage: .worktree,
            message: "Could not create worktree.",
            worktreeId: nil
        ))
        #expect(invalidBase == .failure(
            stage: .worktree,
            message: "Could not create worktree.",
            worktreeId: nil
        ))
    }

    @Test func remoteCreateWorktreeSessionRejectsRemoteDestinationBeforeCreating() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer {
            try? FileManager.default.removeItem(at: repository)
        }
        let project = ProjectConfig(
            id: "project-remote-collision",
            name: "Remote Collision",
            path: RemotePath.virtual(host: "remote.test", realPath: repository.path),
            color: "blue",
            addedAt: Date(),
            host: "remote.test"
        )
        let state = AppState(store: ProjectMemoryStore(
            projectsFile: ProjectsFile(projects: [project])
        ))
        state.agentRegistry = enabledClaudeRegistry()
        state.config.worktrees.rootPath = "/remote worktrees"
        state.config.worktrees.pathTemplate = "{worktreeRoot}/{repo}-{branch}"
        state.core.worktreeBranchLoader = { _ in ["main"] }
        state.core.worktreeDestinationPreparer = { _, destination in destination }
        var command: (host: String, cwd: String?, command: String)?
        state.core.remoteCommandRunner = { host, cwd, commandToRun in
            command = (host, cwd, commandToRun)
            return ProcessResult(exitCode: 0, stdout: "", stderr: "")
        }
        var sessionCreationAttempted = false
        state.host.remoteSessionCreator = { _ in
            sessionCreationAttempted = true
            return .failure("should not be reached")
        }

        let result = await createRemoteWorktreeSession(state,
            projectId: project.id,
            base: "main",
            branch: "feature/phone",
            agentId: "claude"
        )

        #expect(result == .failure(
            stage: .worktree,
            message: "A worktree already exists at this path.",
            worktreeId: nil
        ))
        #expect(command?.host == "remote.test")
        #expect(command?.cwd == nil)
        #expect(command?.command == "test -e '/remote worktrees/Remote Collision-feature-phone'")
        #expect(state.projectsManager.visibleWorktrees(projectId: project.id).isEmpty)
        #expect(!sessionCreationAttempted)
    }

    /// A remote project may reuse a destination path that also exists on this
    /// Mac; only the project's own host decides whether it is taken.
    @Test func cliCreateWorktreeChecksARemoteDestinationOnItsHostNotOnThisMac() async throws {
        let worktreeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-twin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: worktreeRoot) }
        let localTwin = worktreeRoot.appendingPathComponent("Remote Twin-feature-twin")
        try FileManager.default.createDirectory(at: localTwin, withIntermediateDirectories: true)
        let project = ProjectConfig(
            id: "project-remote-twin",
            name: "Remote Twin",
            path: RemotePath.virtual(host: "remote.test", realPath: "/srv/remote-twin"),
            color: "blue",
            addedAt: Date(),
            host: "remote.test"
        )
        let state = AppState(store: ProjectMemoryStore(projectsFile: ProjectsFile(projects: [project])))
        state.config.worktrees.rootPath = worktreeRoot.path
        state.config.worktrees.pathTemplate = "{worktreeRoot}/{repo}-{branch}"
        state.core.worktreeDestinationPreparer = { repo, destination in
            URL(fileURLWithPath: RemotePath.virtualizing(destination.path, like: repo.path))
        }
        var probedHost: String?
        state.core.remoteCommandRunner = { host, _, _ in
            probedHost = host
            return ProcessResult(exitCode: 0, stdout: "", stderr: "")
        }
        let origin = Worktree(
            id: project.path, projectId: project.id, name: "main", branch: "main",
            path: URL(fileURLWithPath: project.path), status: .clean, lastActivity: .distantPast
        )

        let response = await state.cliCreateWorktree(origin: origin, branch: "feature/twin", base: "main")

        #expect(probedHost == "remote.test")
        #expect(response == .error("A worktree already exists at this path."))
    }

    /// Startup recovery finds an interrupted delegated create by its recorded
    /// destination, so the prepared one (remote home swapped, virtual) must be
    /// recorded before anything is created.
    @Test func delegatedWorktreeRecordsThePreparedDestinationBeforeCreating() async throws {
        let project = ProjectConfig(
            id: "project-remote-delegated",
            name: "Remote Delegated",
            path: RemotePath.virtual(host: "remote.test", realPath: "/srv/remote-delegated"),
            color: "blue",
            addedAt: Date(),
            host: "remote.test"
        )
        let state = AppState(store: ProjectMemoryStore(projectsFile: ProjectsFile(projects: [project])))
        state.config.worktrees.rootPath = "/Users/local/.alas/worktrees"
        state.config.worktrees.pathTemplate = "{worktreeRoot}/{repo}-{branch}"
        let prepared = URL(fileURLWithPath: RemotePath.virtual(
            host: "remote.test",
            realPath: "/home/remote/.alas/worktrees/Remote Delegated-feature-child"
        ))
        state.core.worktreeDestinationPreparer = { _, _ in prepared }
        state.core.remoteCommandRunner = { _, _, _ in ProcessResult(exitCode: 1, stdout: "", stderr: "") }
        var recorded: URL?

        let result = await state.createDelegatedWorktree(
            projectId: project.id,
            branch: "feature/child",
            base: "main",
            recordDestination: { destination in
                recorded = destination
                throw CocoaError(.fileWriteUnknown)
            }
        )

        #expect(recorded == prepared)
        guard case .failure(let error) = result else {
            Issue.record("expected the create to stop when the destination cannot be recorded")
            return
        }
        #expect(error.message == "Could not record the worktree destination.")
        #expect(state.projectsManager.visibleWorktrees(projectId: project.id).isEmpty)
    }

    @Test func remoteCreateWorktreeSessionPreservesWorktreeWhenSessionCreationFails() async throws {
        let repository = try await makeRemoteBranchesRepository()
        let worktreeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-session-failure-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: worktreeRoot)
            try? FileManager.default.removeItem(at: repository)
        }
        let project = ProjectConfig(
            id: "project-remote-session-failure",
            name: "Remote Session Failure",
            path: repository.path,
            color: "blue",
            addedAt: Date()
        )
        let state = AppState(store: ProjectMemoryStore(
            projectsFile: ProjectsFile(projects: [project])
        ))
        state.config.worktrees.rootPath = worktreeRoot.path
        state.config.worktrees.pathTemplate = "{worktreeRoot}/{repo}-{branch}"
        state.agentRegistry = enabledClaudeRegistry()
        state.host.remoteSessionCreator = { _ in .failure("internal details") }

        let result = await createRemoteWorktreeSession(state,
            projectId: project.id,
            base: "main",
            branch: "feature/phone",
            agentId: "claude"
        )

        guard case let .failure(stage, message, worktreeId) = result else {
            Issue.record("expected session creation failure, got \(result)")
            return
        }
        #expect(stage == .session)
        #expect(message == "Worktree created, but the session could not be created.")
        let createdWorktreeId = try #require(worktreeId)
        defer { cleanupRemoteRenameFiles(worktreeId: createdWorktreeId) }
        let createdWorktree = try #require(state.worktree(withId: createdWorktreeId))
        #expect(FileManager.default.fileExists(atPath: createdWorktree.path.path))
    }

    @Test func remoteChangeListReportsSessionUnknownForAnUnknownSession() async throws {
        let state = AppState(store: MemoryStore())
        let result = await state.core.remoteChangeList(sessionId: "no-such-session")
        #expect(result == .failure(reason: .sessionUnknown, message: nil))
    }

    @Test func remoteFileDiffReportsSessionUnknownForAnUnknownSession() async throws {
        let state = AppState(store: MemoryStore())
        let result = await state.core.remoteFileDiff(sessionId: "no-such-session", path: "a.txt")
        #expect(result == .failure(reason: .sessionUnknown, message: nil))
    }

    @Test func remoteFileTreeReportsSessionUnknownForAnUnknownSession() async throws {
        let state = AppState(store: MemoryStore())
        let result = await state.core.remoteFileTree(sessionId: "no-such-session", path: nil)
        #expect(result == .failure(reason: .sessionUnknown, message: nil))
    }

    @Test func remoteFileContentsReportsSessionUnknownForAnUnknownSession() async throws {
        let state = AppState(store: MemoryStore())
        let result = await state.core.remoteFileContents(sessionId: "no-such-session", path: "a.txt")
        #expect(result == .failure(reason: .sessionUnknown, byteSize: nil, message: nil))
    }

    @Test func remoteChangeListReportsWorktreeUnavailableWhenProjectAndWorktreeReturnsNil() async throws {
        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }

        let state = makeRemoteRenameState()
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        // Simulate worktree deletion while manager still holds session reference.
        // First ensure the session is in the manager's rows.
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))
        #expect(manager.sessionRows.contains(where: { $0.id == tab.sessionId }))

        // Now delete the worktree from projectsManager, making projectAndWorktree return nil
        let project = try #require(state.projects.first)
        let visibleWorktrees = state.projectsManager.visibleWorktrees(projectId: project.id)
        for wt in visibleWorktrees {
            state.projectsManager.removeOptimisticWorktree(id: wt.id, projectId: project.id)
        }

        let result = await state.core.remoteChangeList(sessionId: tab.sessionId)
        #expect(result == .failure(reason: .worktreeUnavailable, message: nil))
    }

    @Test(arguments: ["a.txt", "tab\tfile.txt", "line\nfile.txt", "quote\"file.txt", "back\\slash.txt"])
    func commitInspectionIgnoresLaterCommitsAndWorkingTreeEdits(fileName: String) async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "committed\n".write(to: repository.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", fileName], cwd: repository)
        _ = try await Process.git(["commit", "-qm", "first"], cwd: repository)
        let sha = try await Process.git(["rev-parse", "HEAD"], cwd: repository)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try "later\n".write(to: repository.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "b.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-qm", "second"], cwd: repository)
        try "uncommitted\n".write(to: repository.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        defer { cleanupRemoteRenameFiles(worktreeId: worktreeId) }
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)
        guard case .success(let files, false) = await state.core.remoteCommitFiles(sessionId: tab.sessionId, sha: sha) else {
            Issue.record("expected commit files")
            return
        }
        #expect(files.map(\.path) == [fileName])
        guard case .success(let hunks, false, _) = await state.core.remoteCommitDiff(
            sessionId: tab.sessionId, sha: sha, path: fileName) else {
            Issue.record("expected commit diff")
            return
        }
        #expect(hunks.flatMap(\.lines).filter { $0.kind == "add" }.map(\.text) == ["committed"])
        #expect(await state.core.remoteCommitDiff(sessionId: tab.sessionId, sha: sha, path: "b.txt")
            == .failure(reason: .pathRejected, message: nil))
        #expect(await state.core.remoteCommitFiles(sessionId: tab.sessionId, sha: "--all")
            == .failure(reason: .pathRejected, message: nil))
    }

    @Test func remoteChangeListReportsUnstagedCountsAgainstTheIndex() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "A\n".write(to: repository.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "a.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repository)
        try "X\n".write(to: repository.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "a.txt"], cwd: repository)
        try "A\n".write(to: repository.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let result = await state.core.remoteChangeList(sessionId: tab.sessionId)
        guard case let .success(_, _, _, staged, unstaged, _, _, _, _, _, _) = result else {
            Issue.record("expected a successful change list, got \(result)")
            return
        }
        #expect(staged.first { $0.path == "a.txt" }?.add == 1)
        #expect(staged.first { $0.path == "a.txt" }?.del == 1)
        #expect(unstaged.first { $0.path == "a.txt" }?.add == 1)
        #expect(unstaged.first { $0.path == "a.txt" }?.del == 1)
    }

    @Test func remoteChangeListMatchesUnstagedTabPathCountsByRawPath() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let path = "a\tb.txt"
        let file = repository.appendingPathComponent(path)
        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", path], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repository)
        try "one\ntwo\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", path], cwd: repository)
        try "one\nTWO\n".write(to: file, atomically: true, encoding: .utf8)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId { cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId) }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let result = await state.core.remoteChangeList(sessionId: tab.sessionId)
        guard case let .success(_, _, _, _, unstaged, _, _, _, _, _, _) = result else {
            Issue.record("expected a successful change list, got \(result)")
            return
        }
        let row = try #require(unstaged.first { $0.path == path })
        #expect(row.add == 1)
        #expect(row.del == 1)
    }

    @Test func remoteFileContentsAndDiffRejectAGitignoredFile() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "secret.env\n".write(
            to: repository.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "TOKEN=abc\n".write(
            to: repository.appendingPathComponent("secret.env"), atomically: true, encoding: .utf8)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)
        let contentsResult = await state.core.remoteFileContents(sessionId: tab.sessionId, path: "secret.env")
        #expect(contentsResult == .failure(reason: .pathRejected, byteSize: nil, message: nil))

        let diffResult = await state.core.remoteFileDiff(sessionId: tab.sessionId, path: "secret.env")
        #expect(diffResult == .failure(reason: .pathRejected, message: nil))
    }

    /// `normalizedRelativePath` used to trim the path before resolving it,
    /// which happened to close this bypass for the wrong reason (a real
    /// file legitimately named with leading/trailing whitespace would have
    /// been silently misrouted to a different, trimmed path). Now that
    /// resolution preserves the client's exact bytes, the padded path
    /// simply doesn't name the real `secret.env` file — it fails to resolve
    /// to anything, rather than being caught by the ignore check — so the
    /// outcome shape changes (not-found / empty diff instead of path
    /// rejected), but the actual security guarantee (the real, ignored
    /// content is never served) must still hold.
    @Test func remoteFileContentsAndDiffRejectAGitignoredFileWithAWhitespacePaddedPath() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "secret.env\n".write(
            to: repository.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "TOKEN=abc\n".write(
            to: repository.appendingPathComponent("secret.env"), atomically: true, encoding: .utf8)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)
        let contentsResult = await state.core.remoteFileContents(sessionId: tab.sessionId, path: " secret.env")
        if case .success(let text, _, _) = contentsResult {
            Issue.record("secret content must never be served for a whitespace-padded path, got: \(text)")
        }
        #expect(contentsResult == .failure(reason: .notFound, byteSize: nil, message: nil))

        let diffResult = await state.core.remoteFileDiff(sessionId: tab.sessionId, path: " secret.env")
        if case .success(let hunks, _, _) = diffResult {
            let text = hunks.flatMap(\.lines).map(\.text).joined()
            #expect(!text.contains("abc"), "secret content must never be served for a whitespace-padded path")
        }
    }

    /// A TRACKED symlink whose own name doesn't match any ignore pattern
    /// (`public-env`) but whose target does (`.env`) must not have the
    /// target's content served. `isPathIgnored("public-env")` correctly
    /// reports "not ignored" — the check runs against the alias's own name,
    /// which is the whole point of a symlink alias — so the read/diff path
    /// itself must independently reject any symlink rather than trusting
    /// the ignore check alone.
    @Test func remoteFileContentsRejectsButDiffSafelyShowsATrackedSymlinkAliasingAGitignoredTarget() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try ".env\n".write(
            to: repository.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "TOKEN=super-secret\n".write(
            to: repository.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: repository.appendingPathComponent("public-env"),
            withDestinationURL: repository.appendingPathComponent(".env"))
        _ = try await Process.git(["add", "public-env"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "add public-env symlink"], cwd: repository)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        // "feature/remote" still points at the initial commit, from before
        // public-env existed — comparing against it makes public-env show
        // up as a genuinely ADDED path in the diff, exercising the actual
        // "does this leak secret content" question instead of trivially
        // passing on an empty (nothing-changed-since-HEAD) diff.
        state.config.worktrees.baseBranch = "feature/remote"
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        // Confirm the premise: the alias's own name is genuinely not ignored.
        let ignored = try await GitService().isPathIgnored(worktreePath: repository, path: "public-env")
        #expect(!ignored)

        let contentsResult = await state.core.remoteFileContents(sessionId: tab.sessionId, path: "public-env")
        #expect(contentsResult == .failure(reason: .notFound, byteSize: nil, message: nil))
        if case .success(let text, _, _) = contentsResult {
            Issue.record("secret content must never be served through a symlink alias, got: \(text)")
        }

        // Unlike a direct content read, a DIFF of a symlink is safe: git
        // tracks a symlink's blob as its destination path string only,
        // never the target's content — this must SUCCEED and show `.env`
        // (the destination), never the secret token inside it.
        let diffResult = await state.core.remoteFileDiff(sessionId: tab.sessionId, path: "public-env")
        guard case let .success(hunks, _, _) = diffResult else {
            Issue.record("expected a successful symlink diff, got \(diffResult)")
            return
        }
        let text = hunks.flatMap(\.lines).map(\.text).joined()
        #expect(text.contains(".env"))
        #expect(!text.contains("super-secret"), "secret content must never be served through a symlink alias diff")
    }

    @Test func remoteFileContentsAndDiffServeATrackedFileNormally() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "hello\n".write(to: repository.appendingPathComponent("visible.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "visible.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-m", "add visible file"], cwd: repository)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let contentsResult = await state.core.remoteFileContents(sessionId: tab.sessionId, path: "visible.txt")
        guard case .success("hello\n", false, _) = contentsResult else {
            Issue.record("expected the file's contents, got \(contentsResult)")
            return
        }
    }

    /// Reproduces the race `remoteWorktreeContext` used to lose: a manager's
    /// own background `refreshRecentNow()` (fired from `init` before any
    /// session exists) can land its `recentSessions()` read after
    /// `createSession()` has already installed the session live but before
    /// that session's own `upsertSession` write is visible to a fresh read —
    /// overwriting `sessionRows` with a snapshot that omits the new session.
    /// Forcing an extra `refreshRecentNow()` here — without first flushing
    /// the just-created session's write — reproduces exactly that ordering.
    /// Whether or not `sessionRows` actually loses the row on a given run,
    /// the session is live either way, so the assertion must hold
    /// regardless — this is what distinguishes the fix (checking
    /// `liveSession` too) from the old `sessionRows`-only lookup.
    @Test func remoteFileContentsSucceedsWhenLiveSessionRacesAheadOfPersistedSessionRows() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "hello\n".write(to: repository.appendingPathComponent("visible.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "visible.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-m", "add visible file"], cwd: repository)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)
        let manager = try #require(state.acpManager(forWorktreeId: worktreeId))

        await manager.refreshRecentNow()

        let contentsResult = await state.core.remoteFileContents(sessionId: tab.sessionId, path: "visible.txt")
        guard case .success("hello\n", false, _) = contentsResult else {
            Issue.record("expected the file's contents, got \(contentsResult)")
            return
        }
    }

    /// `AppState.readRemoteWorktreeFileRaw` must go over the (attempted) SSH
    /// transport for a worktree whose root is registered in
    /// `RemoteHostRegistry` — never silently fall back to reading local
    /// disk. There is no reachable SSH server in this environment, so this
    /// test can't drive a real end-to-end remote read; instead it proves the
    /// negative that matters: given a local directory that genuinely
    /// contains the requested file with known content, reading it through
    /// the "remote" branch does NOT return that local content. A regression
    /// that reintroduced a local-disk fallback would make this test fail by
    /// returning `.data(...)` with the real bytes.
    ///
    /// Uses `nonexistent-host.invalid` rather than `127.0.0.1`: `127.0.0.1`
    /// is a real, routable address that would silently exercise an actual
    /// local SSH server on any machine with Remote Login enabled, making
    /// this test pass for the wrong reason (or fail outright) instead of
    /// proving the no-fallback invariant it's named for. `.invalid` is an
    /// IANA-reserved TLD (RFC 2606) guaranteed never to resolve, and DNS
    /// resolution failure is fast — unlike a non-routable IP (e.g.
    /// TEST-NET-1), which would instead hang for the configured SSH
    /// `ConnectTimeout` (10-30s) waiting for packets nothing ever answers.
    @Test func readRemoteWorktreeFileRawDoesNotFallBackToLocalDiskWhenTheHostIsUnreachable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-raw-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = "local content that a remote read must never return\n"
        try marker.write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let state = AppState(store: MemoryStore())
        let outcome = await state.core.readRemoteWorktreeFileRaw(
            host: "nonexistent-host.invalid", worktreeRoot: root.path, relativePath: "a.txt")

        switch outcome {
        case .data(let data):
            Issue.record("remote read must not fall back to local disk, got local bytes: \(data)")
        case .notFound, .unreadable, .containmentRejected, .tooLarge:
            break // any failure kind is fine — the point is it did not read local disk
        }
    }

    /// Companion to the above: confirms the fixture actually would have
    /// produced a misleadingly "successful" local read had the code taken
    /// the local-disk branch instead — otherwise the test above would pass
    /// vacuously (any host, reachable or not, "not returning local content"
    /// is meaningless if there's no local content to begin with).
    @Test func readRemoteWorktreeFileRawFixtureWouldSucceedIfReadLocally() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-raw-read-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = "local content that a remote read must never return\n"
        try marker.write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let outcome = await RemoteWorktreeFileAccess.readFileContents(at: root.appendingPathComponent("a.txt"))
        #expect(outcome == .text(marker))
    }

    /// `AppState.remoteFileTree` must verify remote containment for a
    /// worktree registered in `RemoteHostRegistry` before listing a
    /// non-root directory — never trust `RemoteWorktreeFileAccess.resolve`
    /// alone, since that check only performs LOCAL symlink resolution and
    /// is a no-op when nothing exists locally at the worktree's path to
    /// escape from (the real vulnerability: a symlink inside the SSH
    /// worktree pointing outside it).
    ///
    /// As with `readRemoteWorktreeFileRawDoesNotFallBackToLocalDiskWhenTheHostIsUnreachable`,
    /// there is no reachable SSH server in this environment, so this can't
    /// drive a real end-to-end escape. Instead it proves the fix's
    /// fail-closed behavior directly: `repository` is a REAL local git repo
    /// with a real "alias" subdirectory tracked in git, so — absent the
    /// fix — `GitService.fileTreeChildren` would happily list its (real,
    /// local) contents once `resolve` vacuously passes. Registering
    /// `repository.path` with `RemoteHostRegistry` (as a real remote
    /// worktree root would be) makes `worktree.path.isRemoteAlasPath` true,
    /// so the new containment check runs and must fail closed against the
    /// unreachable host rather than falling through to the real local
    /// listing. `nonexistent-host.invalid` is used for the same reason as
    /// the sibling test: an IANA-reserved TLD guaranteed never to resolve.
    @Test func remoteFileTreeVerifiesRemoteContainmentBeforeListingANonRootDirectory() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer {
            try? FileManager.default.removeItem(at: repository)
        }
        let aliasDir = repository.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: aliasDir, withIntermediateDirectories: true)
        try "secret\n".write(to: aliasDir.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "alias"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "add alias dir"], cwd: repository)

        let remoteRepository = URL(fileURLWithPath: RemotePath.virtual(host: "nonexistent-host.invalid", realPath: repository.path))

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: remoteRepository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let result = await state.core.remoteFileTree(sessionId: tab.sessionId, path: "alias")

        guard case let .failure(reason, _) = result else {
            Issue.record("expected remote containment verification to fail closed, got \(result)")
            return
        }
        #expect(reason == .gitFailed)
    }

    /// LOCAL-worktree counterpart of the SSH-specific
    /// `shouldClassifyRemotelyDiscoveredEntry` fix: `GitService.fileTree`'s
    /// LOCAL root scan can mark a directory `.ignored` even though it holds
    /// a tracked, force-added descendant (gitignore rules don't un-track a
    /// path already in the index) — intentional, since the native desktop
    /// Files tab keeps such a directory visible via
    /// `FileTreeListView.filteredNodes`'s recursive keep-if-has-visible-children
    /// check. `AppState.remoteFileNodes` used to do a flat, non-recursive
    /// `compactMap` that dropped the directory outright — since
    /// `RemoteFileNode` carries no `children`, once dropped from the ROOT
    /// listing the client could never issue the `listFiles` request that
    /// would reveal `generated/keep.txt`. This exercises the fix via the
    /// same seam other tests in this file use for the root-level remote file
    /// tree (`state.core.remoteFileTree(sessionId:path: nil)`), against a real
    /// LOCAL git repo (not registered with `RemoteHostRegistry`), so it
    /// actually drives `GitService.fileTree`'s local branch end-to-end.
    @Test func remoteFileTreeSurfacesAnIgnoredRootDirectoryWithATrackedDescendant() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "generated/\n".write(
            to: repository.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: repository.appendingPathComponent("generated"), withIntermediateDirectories: true)
        try "tracked\n".write(
            to: repository.appendingPathComponent("generated/keep.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", ".gitignore"], cwd: repository)
        _ = try await Process.git(["add", "-f", "generated/keep.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "seed"], cwd: repository)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let result = await state.core.remoteFileTree(sessionId: tab.sessionId, path: nil)

        guard case let .success(nodes, _) = result else {
            Issue.record("expected a successful root file tree listing, got \(result)")
            return
        }
        let generated = try #require(nodes.first { $0.path == "generated" })
        #expect(generated.kind == "dir")
        // Unmarked, so a viewer hiding ignored nodes still shows the way to `keep.txt`.
        #expect(generated.visibility == nil)
    }

    /// An ignored file stays off the wire unless the listing asks for it, and
    /// then carries its visibility so the viewer can dim it.
    @Test func remoteFileTreeListsIgnoredFilesOnlyWhenAsked() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "*.log\n".write(
            to: repository.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "noise\n".write(
            to: repository.appendingPathComponent("debug.log"), atomically: true, encoding: .utf8)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        cleanupWorktreeId = try #require(state.selectedWorktreeId)
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        guard case let .success(hidden, _) = await state.core.remoteFileTree(sessionId: tab.sessionId, path: nil),
              case let .success(shown, _) = await state.core.remoteFileTree(
                  sessionId: tab.sessionId, path: nil, includeIgnored: true)
        else {
            Issue.record("expected both root listings to succeed")
            return
        }
        #expect(!hidden.contains { $0.path == "debug.log" })
        #expect(shown.first { $0.path == "debug.log" }?.visibility == "ignored")
        #expect(shown.first { $0.path == ".gitignore" }?.visibility == nil)
    }

    /// Regression for the Files-tab badge source: `remoteFileTree` used to
    /// badge nodes from `GitService.status(worktreePath:)`, which is
    /// working-tree/index-relative and so has nothing to say about a file
    /// that was changed in a COMMIT already on the branch — the common case
    /// when reviewing an agent's finished work on a clean checkout. The
    /// Changes tab already badges this correctly via
    /// `changedFilesAgainstRef(ref: comparisonRef)`; the Files tab must
    /// report the same badge for the same file instead of showing it
    /// unbadged just because the working tree itself is clean.
    @Test func remoteFileTreeBadgesACommittedChangeEvenWithACleanWorkingTree() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        _ = try await Process.git(["checkout", "-q", "feature/remote"], cwd: repository)
        try "hello\n".write(
            to: repository.appendingPathComponent("example.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "example.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "add example"], cwd: repository)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let result = await state.core.remoteFileTree(sessionId: tab.sessionId, path: nil)

        guard case let .success(nodes, _) = result else {
            Issue.record("expected a successful root file tree listing, got \(result)")
            return
        }
        let example = try #require(nodes.first { $0.path == "example.txt" })
        #expect(example.badge != nil)
    }

    /// Nested-directory counterpart: `fileTreeChildren` used to always build
    /// its nodes with `badges: [:]`, so a change in a subdirectory lost its
    /// badge the moment a client expanded into that directory, even though
    /// the root listing (or the Changes tab) would show it badged.
    @Test func remoteFileTreeChildrenBadgesACommittedChangeInASubdirectory() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        _ = try await Process.git(["checkout", "-q", "feature/remote"], cwd: repository)
        try FileManager.default.createDirectory(
            at: repository.appendingPathComponent("subdir"), withIntermediateDirectories: true)
        try "hello\n".write(
            to: repository.appendingPathComponent("subdir/example.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "subdir/example.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "add example"], cwd: repository)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let result = await state.core.remoteFileTree(sessionId: tab.sessionId, path: "subdir")

        guard case let .success(nodes, _) = result else {
            Issue.record("expected a successful subdirectory file tree listing, got \(result)")
            return
        }
        let example = try #require(nodes.first { $0.path == "subdir/example.txt" })
        #expect(example.badge != nil)
    }

    /// End-to-end reproduction of the bug: a binary file that existed at the
    /// comparison ref but was deleted from the working tree since must still
    /// surface `.binary`, not an empty "successful" diff (the working-tree
    /// sniff alone can't tell — the file isn't there to sniff).
    @Test func remoteFileDiffReportsBinaryForABinaryFileDeletedSinceTheComparisonRef() async throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-binary-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }
        _ = try await Process.git(["init", "-q", "-b", "main"], cwd: repository)
        _ = try await Process.git(["config", "user.email", "test@example.com"], cwd: repository)
        _ = try await Process.git(["config", "user.name", "Test User"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "--allow-empty", "-m", "initial"], cwd: repository)

        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(
            to: repository.appendingPathComponent("image.bin"))
        _ = try await Process.git(["add", "image.bin"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "add binary"], cwd: repository)
        _ = try await Process.git(["branch", "start"], cwd: repository)

        _ = try await Process.git(["rm", "-q", "image.bin"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "remove binary"], cwd: repository)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId {
                cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId)
            }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        state.config.worktrees.baseBranch = "start"
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let diffResult = await state.core.remoteFileDiff(sessionId: tab.sessionId, path: "image.bin")
        #expect(diffResult == .failure(reason: .binary, message: nil))
    }

    @Test func remoteFileDiffUsesTheIndexForAStagedDiffBinaryCheck() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        _ = try await Process.git(["checkout", "-q", "feature/remote"], cwd: repository)
        let file = repository.appendingPathComponent("mixed.dat")
        try "staged text\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "mixed.dat"], cwd: repository)
        try Data([0x00, 0x01, 0x02]).write(to: file)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId { cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId) }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let diffResult = await state.core.remoteFileDiff(sessionId: tab.sessionId, path: "mixed.dat", stage: "staged")
        guard case .success = diffResult else {
            Issue.record("expected staged text diff, got \(diffResult)")
            return
        }
    }

    @Test func remoteFileDiffUsesTheIndexForAMissingUnstagedDiffBinaryCheck() async throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-missing-unstaged-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }
        _ = try await Process.git(["init", "-q", "-b", "main"], cwd: repository)
        _ = try await Process.git(["config", "user.email", "test@example.com"], cwd: repository)
        _ = try await Process.git(["config", "user.name", "Test User"], cwd: repository)
        let file = repository.appendingPathComponent("mixed.dat")
        try Data([0x00, 0x01, 0x02]).write(to: file)
        _ = try await Process.git(["add", "mixed.dat"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repository)
        _ = try await Process.git(["checkout", "-q", "-b", "feature/remote"], cwd: repository)
        try "staged text\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "mixed.dat"], cwd: repository)
        try FileManager.default.removeItem(at: file)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId { cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId) }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let diffResult = await state.core.remoteFileDiff(sessionId: tab.sessionId, path: "mixed.dat", stage: "unstaged")
        guard case let .success(hunks, _, _) = diffResult else {
            Issue.record("expected unstaged text deletion diff, got \(diffResult)")
            return
        }
        #expect(hunks.flatMap(\.lines).contains { $0.kind == "delete" && $0.text == "staged text" })
    }

    @Test func remoteFileDiffUsesOriginalPathForAnUnstagedRename() async throws {
        let repository = try await makeRemoteBranchesRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        try "one\ntwo\n".write(to: repository.appendingPathComponent("old.txt"), atomically: true, encoding: .utf8)
        _ = try await Process.git(["add", "old.txt"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "-m", "base"], cwd: repository)
        try FileManager.default.moveItem(
            at: repository.appendingPathComponent("old.txt"),
            to: repository.appendingPathComponent("new.txt"))
        _ = try await Process.git(["add", "-N", "new.txt"], cwd: repository)
        try "one\nTWO\n".write(to: repository.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        var cleanupWorktreeId: String?
        defer {
            if let cleanupWorktreeId { cleanupRemoteRenameFiles(worktreeId: cleanupWorktreeId) }
        }
        let state = makeRemoteGitBackedState(repositoryPath: repository)
        let worktreeId = try #require(state.selectedWorktreeId)
        cleanupWorktreeId = worktreeId
        state.openNewACPSession(agentID: "test-agent")
        let tab = try #require(acpTabs(in: state).first)

        let diffResult = await state.core.remoteFileDiff(sessionId: tab.sessionId, path: "new.txt", stage: "unstaged")
        guard case let .success(hunks, _, _) = diffResult else {
            Issue.record("expected unstaged rename diff, got \(diffResult)")
            return
        }
        let lines = hunks.flatMap(\.lines)
        #expect(lines.contains { $0.kind == "delete" && $0.text == "two" })
        #expect(lines.contains { $0.kind == "add" && $0.text == "TWO" })
    }

    private func statusCode(port: UInt16, host: String, path: String) async throws -> Int? {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.setValue(host, forHTTPHeaderField: "Host")
        let (_, resp) = try await URLSession.shared.data(for: req)
        return (resp as? HTTPURLResponse)?.statusCode
    }

    private func remoteServerPort(_ state: AppState) async throws -> UInt16 {
        let server = try #require(state.remoteServer)
        if let port = state.remotePort { return port }
        // The listener can fall back when the preferred port was taken after the fixture selected it.
        return try await withCheckedThrowingContinuation { continuation in
            let previous = server.onPortChange
            server.onPortChange = { port in
                previous?(port)
                server.onPortChange = previous
                if let port {
                    continuation.resume(returning: port)
                } else {
                    continuation.resume(throwing: POSIXError(.EADDRNOTAVAIL))
                }
            }
        }
    }

    private func data(port: UInt16, host: String, path: String) async throws -> Data {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.setValue(host, forHTTPHeaderField: "Host")
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }

    private func availableTCPPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return UInt16(bigEndian: bound.sin_port)
    }

    private func makeRemoteRenameState() -> AppState {
        let worktreeID = UUID().uuidString
        let projectPath = "/tmp/project-\(worktreeID)"
        try! FileManager.default.createDirectory(
            at: URL(fileURLWithPath: projectPath).appendingPathComponent(".git"),
            withIntermediateDirectories: true
        )
        let project = ProjectConfig(
            id: UUID().uuidString,
            name: "test",
            path: projectPath,
            color: "blue",
            addedAt: Date()
        )
        let state = AppState(store: ProjectMemoryStore(projectsFile: ProjectsFile(projects: [project])))
        let worktree = Worktree(
            id: worktreeID,
            projectId: project.id,
            name: "main",
            branch: "main",
            path: URL(fileURLWithPath: project.path),
            status: .clean,
            lastActivity: Date(),
            lineageID: WorktreeService.localLineageID(forWorktreeAt: URL(fileURLWithPath: project.path))
        )
        state.projectsManager.insertOptimisticWorktree(worktree)
        state.selectedWorktreeId = worktree.id
        state.config.changes.aiToolId = "test-agent"
        state.agentRegistry = AgentRegistry(
            builtinState: [:],
            customs: [
                AgentDefinition(
                    id: "test-agent",
                    displayName: "Test Agent",
                    binary: "test-agent",
                    binaryOverride: nil,
                    promptModeArgs: [],
                    bypassPermissionsFlag: nil,
                    extraTerminalArgs: nil,
                    isBuiltin: false,
                    isEnabled: true,
                    builtinLogoAssetName: nil
                ),
            ],
            installedIds: ["test-agent"]
        )
        return state
    }

    /// Like `makeRemoteRenameState()` but points the worktree at a real git
    /// repository (rather than a bare `/tmp` directory) so `remoteFileDiff`
    /// / `remoteFileContents`' git-backed checks (ignore status, diffing)
    /// have a real repo to work against.
    private func makeRemoteGitBackedState(repositoryPath: URL) -> AppState {
        let project = ProjectConfig(
            id: UUID().uuidString,
            name: "test",
            path: repositoryPath.path,
            color: "blue",
            addedAt: Date()
        )
        let state = AppState(store: ProjectMemoryStore(projectsFile: ProjectsFile(projects: [project])))
        let worktree = Worktree(
            id: UUID().uuidString,
            projectId: project.id,
            name: "main",
            branch: "main",
            path: repositoryPath,
            status: .clean,
            lastActivity: Date(),
            lineageID: WorktreeService.localLineageID(forWorktreeAt: repositoryPath)
        )
        state.projectsManager.insertOptimisticWorktree(worktree)
        state.selectedWorktreeId = worktree.id
        state.config.changes.aiToolId = "test-agent"
        state.agentRegistry = AgentRegistry(
            builtinState: [:],
            customs: [
                AgentDefinition(
                    id: "test-agent",
                    displayName: "Test Agent",
                    binary: "test-agent",
                    binaryOverride: nil,
                    promptModeArgs: [],
                    bypassPermissionsFlag: nil,
                    extraTerminalArgs: nil,
                    isBuiltin: false,
                    isEnabled: true,
                    builtinLogoAssetName: nil
                ),
            ],
            installedIds: ["test-agent"]
        )
        return state
    }

    private func makeRemoteBranchesRepository() async throws -> URL {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-remote-branches-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        _ = try await Process.git(["init", "-q", "-b", "main"], cwd: repository)
        _ = try await Process.git(["config", "user.email", "test@example.com"], cwd: repository)
        _ = try await Process.git(["config", "user.name", "Test User"], cwd: repository)
        _ = try await Process.git(["commit", "-q", "--allow-empty", "-m", "initial"], cwd: repository)
        _ = try await Process.git(["branch", "feature/remote"], cwd: repository)
        return repository
    }

    private func enabledClaudeRegistry() -> AgentRegistry {
        AgentRegistry(
            builtinState: [
                "claude": BuiltinAgentState(isEnabled: true, binaryOverride: nil, extraTerminalArgs: nil),
            ],
            customs: [],
            installedIds: ["claude"]
        )
    }

    private func acpTabs(in state: AppState) -> [ACPSessionTabState] {
        guard let worktreeId = state.selectedWorktreeId else { return [] }
        return state.tabs.tabs(forWorktree: worktreeId).compactMap { tab in
            if case .acpSession(let tabState) = tab {
                return tabState
            }
            return nil
        }
    }

    private func firstACPTab(in state: AppState, worktreeId: String) -> ACPSessionTabState? {
        state.tabs.tabs(forWorktree: worktreeId).compactMap { tab in
            if case .acpSession(let session) = tab { return session }
            return nil
        }.first
    }

    private func remoteWorktreeCopy(_ source: Worktree, id: String, name: String) -> Worktree {
        Worktree(
            id: id,
            projectId: source.projectId,
            name: name,
            branch: name,
            path: source.path.appendingPathComponent(name),
            status: source.status,
            lastActivity: source.lastActivity
        )
    }

    private func seedStoredSession(
        id: String,
        agentId: String = "test-agent",
        title: String,
        titleSource: ACPSessionTitleSource = .placeholder,
        remoteSessionId: String? = nil,
        archived: Bool = false,
        updatedAt: Int64? = nil,
        lastOpenedAt: Int64? = nil,
        in manager: ACPSessionManager
    ) async throws {
        let now = Int64(Date().timeIntervalSince1970)
        try await manager.persistence.upsertSession(ACPSessionRow(
            id: id,
            agentId: agentId,
            title: title,
            titleSource: titleSource,
            remoteSessionId: remoteSessionId,
            currentModel: nil,
            currentMode: nil,
            autoRun: false,
            createdAt: now,
            updatedAt: updatedAt ?? now,
            lastOpenedAt: lastOpenedAt ?? now,
            archived: archived
        ))
        await manager.refreshRecentNow()
    }

    /// What a Remote client's creation does: the host creates the session,
    /// then the app opens it as the gateway asks.
    private func createRemoteSession(
        _ state: AppState, worktreeId: String, agentId: String, modelId: String? = nil, effortId: String? = nil
    ) async -> RemoteCreateSessionResult {
        let result = await RemoteGatewayHostCalls.host(state.host).createSession(
            RemoteSessionCreation(worktreeID: worktreeId, agentID: agentId, modelID: modelId, effortID: effortId), .app
        )
        if case .success(let summary) = result, let worktreeID = summary.worktreeId {
            state.sessionCreated(summary.id, worktreeID: worktreeID)
        }
        return result
    }

    /// `branch` is the name a client types; the host composes it with
    /// `branchPrefix`, pinned so the user's own settings don't leak in.
    private func createRemoteWorktreeSession(
        _ state: AppState, projectId: String, base: String, branch: String, agentId: String, caller: HostCaller = .app,
        branchPrefix: String = "", useBranchNaming: Bool? = nil
    ) async -> RemoteCreateWorktreeSessionResult {
        state.config.worktrees.branchPrefix = branchPrefix
        state.config.worktrees.branchTemplate = nil
        let result = await RemoteGatewayHostCalls.host(state.host).createWorktreeSession(
            RemoteWorktreeSessionCreation(projectID: projectId, base: base, branch: branch, agentID: agentId,
                                          useBranchNaming: useBranchNaming), caller
        )
        if case .success(let summary) = result, let worktreeID = summary.worktreeId {
            state.sessionCreated(summary.id, worktreeID: worktreeID)
        }
        return result
    }

    private func cleanupRemoteRenameFiles(worktreeId: String) {
        try? FileManager.default.removeItem(atPath: "/tmp/project-\(worktreeId)")
        try? FileManager.default.removeItem(at: Paths.tabsFile(forWorktreeId: worktreeId))
        let db = Paths.acpSessionsDB(forWorktreeId: worktreeId)
        try? FileManager.default.removeItem(at: db)
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: db.path + "-wal"))
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: db.path + "-shm"))
    }
}

extension AppState {
    /// The session list a Remote client of this app sees.
    func sessionSummaries() async -> [RemoteSessionSummary] {
        await RemoteGatewayHostCalls.host(host).sessionSummaries { self.sessionTabIndex($0, owner: $1) }
    }
}
