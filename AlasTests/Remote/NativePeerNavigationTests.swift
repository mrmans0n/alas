import Foundation
import Testing
@testable import Alas

@MainActor
struct NativePeerNavigationTests {
    private final class FakeLinks: FederatedPeerLinks {
        var sessionCarryingPeers: [FederatedPeerInfo] = [.init(serverId: "B", name: "Mac B")]
        var onFederationEvent: (@MainActor (FederatedPeerLinkEvent) -> Void)?
        func sendToPeer(_ message: RemoteClientMessage, serverId: String) {}
        func peerSupports(_ capability: String, serverId: String) -> Bool { true }
        func receive(_ message: RemoteServerMessage) {
            onFederationEvent?(.message(serverId: "B", message))
        }
    }

    private func makeRepo(name: String) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-peer-navigation-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await Process.git(["init", "-q", "-b", "main"], cwd: dir)
        _ = try await Process.git(["commit", "-q", "--allow-empty", "-m", "init"], cwd: dir)
        return dir
    }

    @Test func peerSelectionOverlaysLocalSelectionAndLocalClickClosesIt() {
        let state = AppState(store: TestPersistenceStore())
        let localSelection = state.selectedWorktreeId
        let links = FakeLinks()
        let client = NativePeerSessions(federation: FederatedSessionsProvider(links: links), peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        state.installNativePeerSessionsForTesting(client)
        client.start()
        links.receive(.sessionList(sessions: [
            .init(id: "s", title: "Peer session", agentId: "claude", status: "idle", canDrive: false)
        ]))
        client.select("B:s")
        #expect(client.selectedSessionId == "B:s")
        #expect(state.selectedWorktreeId == localSelection)

        // Even clicking an already-selected local destination must close the
        // peer overlay before selectWorktree's early-return guard.
        state.selectWorktree(id: localSelection)
        #expect(client.selectedSessionId == nil)
        #expect(state.selectedWorktreeId == localSelection)
    }

    @Test func localCenterTabActivationClosesPeerOverlay() {
        let state = AppState(store: TestPersistenceStore())
        let localTab = state.tabs.appendEditor(worktreeId: "local", title: "Local file", relativePath: "a.txt")
        let links = FakeLinks()
        let client = NativePeerSessions(federation: FederatedSessionsProvider(links: links), peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        state.installNativePeerSessionsForTesting(client)
        client.start()
        links.receive(.sessionList(sessions: [
            .init(id: "s", title: "Peer session", agentId: "claude", status: "idle", canDrive: false)
        ]))
        client.select("B:s")

        state.activateWorktreeCenterTab(worktreeId: "local", tabId: localTab.id)

        #expect(client.selectedSessionId == nil)
        #expect(state.tabs.activeTabId(forWorktree: "local") == localTab.id)
    }

    @Test func openingLocalFileClosesPeerOverlay() async throws {
        let repo = try await makeRepo(name: "open-file")
        defer { try? FileManager.default.removeItem(at: repo) }

        let state = AppState(store: TestPersistenceStore())
        let project = try await state.projectsManager.addProject(
            path: repo, displayName: "test", color: "#000000"
        )
        try await state.projectsManager.refreshWorktrees(projectId: project.id)
        let worktree = try #require(state.projectsManager.worktrees(projectId: project.id).first)
        state.selectedWorktreeId = worktree.id
        #expect(state.footerProjectID == project.id)
        let links = FakeLinks()
        let client = NativePeerSessions(federation: FederatedSessionsProvider(links: links), peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        state.installNativePeerSessionsForTesting(client)
        client.start()
        links.receive(.sessionList(sessions: [
            .init(id: "s", title: "Peer session", agentId: "claude", status: "idle", canDrive: false)
        ]))
        client.select("B:s")
        #expect(state.selectedPluginProjectID == project.id)
        #expect(state.footerProjectID == nil)

        state.openFile(relativePath: "a.txt", worktreeId: worktree.id)

        #expect(client.selectedSessionId == nil)
        #expect(state.footerProjectID == project.id)
        #expect(state.tabs.activeTab(forWorktree: worktree.id) != nil)
    }

    @Test func openingConflictClosesPeerOverlay() async throws {
        let repo = try await makeRepo(name: "open-conflict")
        defer { try? FileManager.default.removeItem(at: repo) }

        let state = AppState(store: TestPersistenceStore())
        let project = try await state.projectsManager.addProject(
            path: repo, displayName: "test", color: "#000000"
        )
        try await state.projectsManager.refreshWorktrees(projectId: project.id)
        let worktree = try #require(state.projectsManager.worktrees(projectId: project.id).first)
        state.selectedWorktreeId = worktree.id
        let pane = state.rightPaneStore.state(
            for: worktree,
            baseBranch: "",
            comparisonMode: state.config.changes.comparisonMode
        )
        defer { state.rightPaneStore.deactivate() }
        pane.changes = [ChangedFile(
            path: "file.swift", status: "U", stage: .unstaged,
            add: 0, del: 0, renameFrom: nil, conflict: .bothModified
        )]

        let links = FakeLinks()
        let client = NativePeerSessions(federation: FederatedSessionsProvider(links: links), peers: {
            [.init(serverId: "B", name: "Mac B", state: "online")]
        })
        state.installNativePeerSessionsForTesting(client)
        client.start()
        links.receive(.sessionList(sessions: [
            .init(id: "s", title: "Peer session", agentId: "claude", status: "idle", canDrive: false)
        ]))
        client.select("B:s")

        pane.openConflict?("file.swift")

        #expect(client.selectedSessionId == nil)
        guard let active = state.tabs.activeTab(forWorktree: worktree.id),
              case .mergeConflict = active else {
            Issue.record("Expected the conflict tab to become active")
            return
        }
    }

    @Test func peerRowIdentifiesAgentWorktreeAndAttentionState() {
        let worktree = RemoteWorktreeSummary(
            projectName: "Alas", worktreeName: "federation", branch: "feature/peer",
            path: "/repo/federation", metricsAvailable: false, comparisonRef: nil,
            commitCount: 0, changedFileCount: 0, addedLines: 0, deletedLines: 0,
            conflictCount: 0
        )
        let row = RemoteSessionSummary(id: "B:s", title: "Review", agentId: "claude",
                                       status: "awaitingPermission", canDrive: false,
                                       worktree: worktree, serverId: "B", serverName: "Mac B")
        let presentation = NativePeerSessionRowPresentation(row: row)
        #expect(presentation.detail.contains("claude"))
        #expect(presentation.detail.contains("federation"))
        #expect(presentation.detail.contains("Needs permission"))
    }
}
