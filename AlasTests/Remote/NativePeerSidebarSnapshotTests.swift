import Foundation
import Testing
@testable import Alas

@MainActor
struct NativePeerSidebarSnapshotTests {
    private func row(_ id: String, peer: String, status: String) -> RemoteSessionSummary {
        RemoteSessionSummary(
            id: "\(peer):\(id)", title: id, agentId: "claude", status: status,
            canDrive: false, serverId: peer, serverName: peer
        )
    }

    @Test func groupsOnlyVerifiedOnlinePeerRowsAndCountsUniqueWaitingSessions() throws {
        let peers = [
            RemoteHelloPeer(serverId: "b", name: "Mac B", state: "online"),
            RemoteHelloPeer(serverId: "c", name: "Mac C", state: "offline"),
            RemoteHelloPeer(serverId: "d", name: "Mac D", state: "unverified")
        ]
        let rows = [
            row("one", peer: "b", status: "awaitingPermission"),
            row("two", peer: "b", status: "awaitingInput"),
            row("one", peer: "b", status: "awaitingPermission"),
            row("three", peer: "b", status: "streaming"),
            row("four", peer: "c", status: "awaitingInput"),
            row("five", peer: "d", status: "awaitingPermission"),
            RemoteSessionSummary(id: "local", title: "Local", agentId: "claude",
                                 status: "awaitingInput", canDrive: false)
        ]

        let snapshot = NativePeerSidebarSnapshot.build(peers: peers, rows: rows)

        #expect(snapshot.groups.map(\.serverId) == ["b", "c", "d"])
        #expect(snapshot.groups[0].sessions.map(\.id).sorted() == ["b:one", "b:three", "b:two"])
        #expect(snapshot.groups[0].attentionCount == 2)
        #expect(snapshot.groups[1].sessions.isEmpty)
        #expect(snapshot.groups[1].attentionCount == 0)
        #expect(snapshot.groups[2].sessions.isEmpty)
        #expect(snapshot.attentionRows.map(\.id).sorted() == ["b:one", "b:two"])
        #expect(snapshot.attentionCount == 2)
    }

    @Test func groupsKeepPairingOrderAcrossARenameAndCarryEachPeersIcon() {
        let peers = [
            RemoteHelloPeer(serverId: "z", name: "Studio", state: "online", icon: .macStudio),
            RemoteHelloPeer(serverId: "a", name: "Air", state: "online")
        ]
        let rows = [row("s", peer: "z", status: "idle")]
        let first = NativePeerSidebarSnapshot.build(peers: peers, rows: rows)
        let renamed = NativePeerSidebarSnapshot.build(
            peers: [RemoteHelloPeer(serverId: "z", name: "Zz top", state: "online", icon: .macStudio), peers[1]],
            rows: rows
        )

        // A rename never moves a peer's page in the pager.
        #expect(first.groups.map(\.serverId) == ["z", "a"])
        #expect(renamed.groups.map(\.serverId) == ["z", "a"])
        #expect(renamed.groups.first?.sessions.first?.id == "z:s")
        // A peer that advertises no icon, as an older Alas, draws as a laptop.
        #expect(first.groups.map(\.icon) == [.macStudio, .laptop])
    }

    @Test func theFilterKeepsMatchingWorktreesAndDropsReposLeftEmpty() {
        let repos = NativePeerRepoGroup.build(sessions: [
            worktreeRow("1", project: "alas", worktreeId: "w1", branch: "nacho/peer-icons", updatedAt: 3),
            worktreeRow("2", project: "alas", worktreeId: "w2", branch: "main", updatedAt: 2),
            worktreeRow("3", project: "ttd", worktreeId: "w3", branch: "main", updatedAt: 1),
        ])

        let filtered = NativePeerRepoGroup.filtered(repos, query: "icons")
        #expect(filtered.map(\.name) == ["alas"])
        #expect(filtered.first?.worktrees.map(\.title) == ["nacho/peer-icons"])
        #expect(NativePeerRepoGroup.filtered(repos, query: "  ") == repos)
    }

    @Test func statusLabelsDistinguishRevocationAndUnprovenIdentity() {
        #expect(NativePeerState(wireState: "unauthorized").label == "Token revoked")
        #expect(NativePeerState(wireState: "identityUnproven").label == "Identity unproven")
        #expect(NativePeerState(wireState: "unverified").label == "Identity unproven")
        #expect(NativePeerState(wireState: "offline").label == "Offline")
    }

    private func worktreeRow(
        _ id: String, project: String?, worktreeId: String?, branch: String = "main",
        status: String = "idle", updatedAt: Int64 = 0, projectId: String? = nil,
        isMain: Bool? = nil, createdAt: Double? = nil, lastActivity: Double? = nil
    ) -> RemoteSessionSummary {
        let worktree = project.map {
            RemoteWorktreeSummary(
                projectName: $0, worktreeName: branch, branch: branch,
                path: "/\($0)/\(branch)", metricsAvailable: false, comparisonRef: nil,
                commitCount: 0, changedFileCount: 0, addedLines: 0, deletedLines: 0,
                conflictCount: 0, isMain: isMain, createdAt: createdAt, lastActivity: lastActivity
            )
        }
        return RemoteSessionSummary(
            id: "b:\(id)", title: id, agentId: "claude", status: status, canDrive: false,
            projectId: projectId ?? project, worktreeId: worktreeId, updatedAt: updatedAt,
            worktree: worktree, serverId: "b", serverName: "Mac B"
        )
    }

    @Test func peerSessionsFoldIntoReposAndWorktreesInRecencyOrder() {
        let sessions = [
            worktreeRow("s1", project: "alas", worktreeId: "w1", branch: "feat", status: "awaitingInput", updatedAt: 30),
            worktreeRow("s2", project: "cpcl", worktreeId: "w2", updatedAt: 20),
            worktreeRow("s3", project: "alas", worktreeId: "w1", branch: "feat", status: "streaming", updatedAt: 10),
            worktreeRow("s4", project: "alas", worktreeId: "w3", updatedAt: 5),
            worktreeRow("s5", project: nil, worktreeId: nil, updatedAt: 1)
        ]

        let repos = NativePeerRepoGroup.build(sessions: sessions)

        #expect(repos.map(\.name) == ["alas", "cpcl", NativePeerRepoGroup.unassignedName])
        #expect(repos[0].worktrees.count == 2)
        #expect(repos[0].worktrees[0].sessions.map(\.id) == ["b:s1", "b:s3"])
        #expect(repos[0].worktrees[0].title == "feat")
        #expect(repos[0].worktrees[0].updatedAt == 30)
        #expect(repos[0].attentionCount == 1)
        #expect(repos[2].worktrees.map(\.title) == ["s5"])
    }

    @Test func peerWorktreesPinMainFirstThenFollowOrdering() {
        let sessions = [
            worktreeRow("a", project: "alas", worktreeId: "wa", branch: "beta", updatedAt: 50, createdAt: 1, lastActivity: 30),
            worktreeRow("m", project: "alas", worktreeId: "wm", branch: "main", updatedAt: 1, isMain: true, createdAt: 0, lastActivity: 0),
            worktreeRow("b", project: "alas", worktreeId: "wb", branch: "alpha", updatedAt: 40, createdAt: 2, lastActivity: 40)
        ]
        func titles(_ mode: AppConfig.WorktreeSortMode) -> [String] {
            NativePeerRepoGroup.build(sessions: sessions, ordering: mode)[0].worktrees.map(\.title)
        }

        #expect(titles(.lastUpdateDesc) == ["main", "alpha", "beta"])
        #expect(titles(.lastUpdateAsc) == ["main", "beta", "alpha"])
        #expect(titles(.creationDesc) == ["main", "alpha", "beta"])
        #expect(titles(.creationAsc) == ["main", "beta", "alpha"])
        #expect(titles(.branchAsc) == ["main", "alpha", "beta"])
        #expect(titles(.manual) == ["main", "beta", "alpha"])
    }

    @Test func peerWorktreesKeepArrivalOrderWhenCreationTimeIsMissing() {
        let sessions = ["z", "a", "m"].enumerated().map { i, name in
            worktreeRow(name, project: "alas", worktreeId: "w\(name)", branch: name, updatedAt: Int64(30 - i))
        }
        let titles = NativePeerRepoGroup.build(sessions: sessions, ordering: .creationAsc)[0].worktrees.map(\.title)
        #expect(titles == ["z", "a", "m"])
    }

    @Test func peerReposGroupByProjectIdentityNotDisplayName() {
        // Two distinct projects that happen to share a display name must not
        // merge into one repo group, and a rename must not split one project
        // into two. Input is in the recency order `build` always receives
        // (most recent session first), so the rename's newer label wins.
        let sessions = [
            worktreeRow("s3", project: "renamed-alas", worktreeId: "w1", updatedAt: 30, projectId: "proj-a"),
            worktreeRow("s1", project: "alas", worktreeId: "w1", updatedAt: 20, projectId: "proj-a"),
            worktreeRow("s2", project: "alas", worktreeId: "w1", updatedAt: 10, projectId: "proj-b")
        ]

        let repos = NativePeerRepoGroup.build(sessions: sessions)

        #expect(repos.count == 2)
        #expect(repos[0].name == "renamed-alas", "the most recent session's label wins on rename")
        #expect(repos[0].worktrees.flatMap(\.sessions).map(\.id) == ["b:s3", "b:s1"])
        #expect(repos[1].name == "alas")
        #expect(repos[1].worktrees.flatMap(\.sessions).map(\.id) == ["b:s2"])
    }

    @Test func aMachineCheckoutFoldsIntoItsLocalProjectsRepo() {
        let sessions = [
            worktreeRow("s1", project: "alas", worktreeId: "w1", updatedAt: 20, projectId: "local"),
            worktreeRow("s2", project: "alas-mini", worktreeId: "w2", updatedAt: 10, projectId: "mini"),
        ]
        let projects = [
            RemoteProjectOption(id: "local", name: "alas"),
            RemoteProjectOption(id: "mini", name: "alas-mini", linkedProjectId: "local"),
        ]

        let repos = NativePeerRepoGroup.build(sessions: sessions, projects: projects)

        #expect(repos.map(\.projectId) == ["local"])
        #expect(repos[0].name == "alas")
        #expect(repos[0].worktrees.flatMap(\.sessions).map(\.id) == ["b:s1", "b:s2"])
    }

    private func console(
        _ id: String, project: String?, worktreeId: String?, branch: String? = nil, isMain: Bool? = nil
    ) -> PeerConsoleSummary {
        PeerConsoleSummary(
            consoleId: id, title: "zsh", worktreeId: worktreeId, projectId: project,
            projectName: project, worktreeName: worktreeId, rows: 24, columns: 80,
            worktree: branch.map {
                RemoteWorktreeSummary(
                    projectName: project ?? "", worktreeName: $0, branch: $0,
                    path: "/\(project ?? "")/\($0)", metricsAvailable: false, comparisonRef: nil,
                    commitCount: 0, changedFileCount: 0, addedLines: 0, deletedLines: 0,
                    conflictCount: 0, isMain: isMain
                )
            }
        )
    }

    @Test func consolesJoinTheirSessionWorktreeRowOnOnlinePeersOnly() {
        let peers = [
            RemoteHelloPeer(serverId: "b", name: "Mac B", state: "online"),
            RemoteHelloPeer(serverId: "c", name: "Mac C", state: "offline")
        ]
        let rows = [
            worktreeRow("s1", project: "alas", worktreeId: "w1", branch: "feat", updatedAt: 20),
            worktreeRow("s2", project: "alas", worktreeId: "w2", branch: "fix", updatedAt: 10)
        ]
        let snapshot = NativePeerSidebarSnapshot.build(peers: peers, rows: rows, consoles: [
            "b": [console("c1", project: "alas", worktreeId: "w1", branch: "feat"),
                  console("c2", project: "alas", worktreeId: "w1", branch: "feat")],
            "c": [console("c3", project: "alas", worktreeId: "w1")]
        ])

        let worktrees = snapshot.groups[0].repos(ordering: .lastUpdateDesc).flatMap(\.worktrees)
        #expect(worktrees.map(\.title) == ["feat", "fix"])
        #expect(worktrees[0].sessions.map(\.id) == ["b:s1"])
        #expect(worktrees[0].consoles.map(\.consoleId) == ["c1", "c2"])
        #expect(worktrees[1].consoles.isEmpty)
        #expect(snapshot.groups[1].consoles.isEmpty)
    }

    @Test func consoleOnlyWorktreesAppearInTheirRepoWithMainFirst() {
        let sessions = [
            worktreeRow("s1", project: "alas", worktreeId: "w1", branch: "feat", updatedAt: 20)
        ]
        let consoles = [
            console("c1", project: "alas", worktreeId: "wm", branch: "main", isMain: true),
            // An older host sends no worktree summary; the row falls back to
            // its display names.
            console("c2", project: "cpcl", worktreeId: "legacy")
        ]

        let repos = NativePeerRepoGroup.build(sessions: sessions, consoles: consoles)

        #expect(repos.map(\.name) == ["alas", "cpcl"])
        #expect(repos[0].worktrees.map(\.title) == ["main", "feat"])
        #expect(repos[1].worktrees.map(\.title) == ["legacy"])
    }

    @Test func consoleWithAnEmptyProjectIdLandsInTheUnassignedRepo() {
        let repos = NativePeerRepoGroup.build(
            sessions: [], consoles: [console("c1", project: "", worktreeId: "w")]
        )

        #expect(repos.count == 1)
        #expect(repos[0].projectId == nil)
    }

    @Test func tabsFollowTheHostsTabOrderAndSkipHistory() {
        func session(_ id: String, tab: Int?, active: Bool = true) -> RemoteSessionSummary {
            .init(id: id, title: id, agentId: "claude", status: "idle", canDrive: false, isActive: active, tabIndex: tab)
        }
        func console(_ id: String, tab: Int?) -> PeerConsoleSummary {
            PeerConsoleSummary(
                consoleId: id, title: "zsh", worktreeId: "w", projectId: nil, projectName: nil,
                worktreeName: nil, rows: 24, columns: 80, tabIndex: tab)
        }

        // c1 and c2 are panes of one split tab, listed in pane order.
        #expect(NativePeerWorktreeGroup.tabs(
            sessions: [session("s2", tab: 2), session("old", tab: nil, active: false), session("s1", tab: 1)],
            consoles: [console("c3", tab: 3), console("c1", tab: 0), console("c2", tab: 0)]
        ) == [.console("c1"), .console("c2"), .session("s1"), .session("s2"), .console("c3")])
        // An older host sends no index: sessions as given, then consoles.
        #expect(NativePeerWorktreeGroup.tabs(
            sessions: [session("s2", tab: nil), session("old", tab: nil, active: false), session("s1", tab: nil)],
            consoles: [console("c1", tab: nil)]
        ) == [.session("s2"), .session("s1"), .console("c1")])
    }

    @Test(arguments: [
        ("b", ["a", "c"], "a"),       // the tab before it
        ("a", ["b", "c"], "b"),       // it was first: the new first tab
        ("c", ["a"], "a"),            // skips a neighbour that also closed
        ("b", [], nil),               // nothing left
        ("b", ["a", "b"], "b"),       // still open
        ("x", ["a"], "x"),            // never one of the tabs: left alone
    ] as [(String, [String], String?)])
    func aClosedTabHandsSelectionToItsNeighbour(selected: String, current: [String], expected: String?) {
        let tab = NativePeerTab.session
        #expect(NativePeerWorktreeGroup.reconciledTab(
            tab(selected), previous: ["a", "b", "c"].map(tab), current: current.map(tab)
        ) == expected.map(tab))
    }

    @Test(arguments: [
        ("a", CenterTabNavigationDirection.next, "b"),
        ("c", .next, "a"),            // wraps forward
        ("a", .previous, "c"),        // wraps back
        ("x", .next, nil),            // not one of the tabs
    ] as [(String, CenterTabNavigationDirection, String?)])
    func tabShortcutsStepThroughThePeerTabsAndWrap(
        selected: String, direction: CenterTabNavigationDirection, expected: String?
    ) {
        let tab = NativePeerTab.session
        #expect(NativePeerWorktreeGroup.adjacentTab(
            to: tab(selected), in: ["a", "b", "c"].map(tab), direction: direction
        ) == expected.map(tab))
    }

    /// A dragged tab takes the place of the one it drops on, as a local tab
    /// does; one not in the strip moves nothing.
    @Test(arguments: [
        ("a", "c", ["b", "c", "a", "d"]),
        ("d", "b", ["a", "d", "b", "c"]),
        ("a", "x", ["a", "b", "c", "d"]),
    ])
    func aDraggedTabTakesThePlaceItDropsOn(moved: String, target: String, expected: [String]) {
        #expect(NativePeerCenterTab.moving(moved, onto: target, in: ["a", "b", "c", "d"]) == expected)
    }

    /// A drag names its tab and worktree, so the host closing a tab mid-drag, or a drop into another
    /// worktree's strip, can't make it move a different tab.
    @Test func aTabDragNamesItsTabAndWorktree() {
        let session = NativePeerCenterTab.host(.session("s")), file = NativePeerCenterTab.document(.file(path: "a.txt"))
        let payloads = [session, file].map { NativePeerCenterTab.dragPayload($0, scope: "b|w") }
        #expect(Set(payloads).count == 2)
        #expect(NativePeerCenterTab.dragPayload(session, scope: "b|w") == payloads[0])
        #expect(NativePeerCenterTab.dragPayload(session, scope: "b|other") != payloads[0])
    }

    /// The host's tabs keep the dragged order; one the host closed drops out
    /// and one it opened since follows, in the host's order.
    @Test func hostTabsKeepTheDraggedOrderAsTheHostChangesThem() {
        #expect(NativePeerCenterTab.ordered(["a", "b", "c"], by: nil) == ["a", "b", "c"])
        #expect(NativePeerCenterTab.ordered(["a", "c", "d", "e"], by: ["c", "b", "a"]) == ["c", "a", "d", "e"])
    }

    private func hostWorktree(
        _ branch: String, project: String = "p", isMain: Bool = false, operation: WorktreeOperation? = nil
    ) -> PeerHostWorktree {
        let path = URL(fileURLWithPath: "/srv/\(project)/\(branch)")
        return PeerHostWorktree(
            snapshot: WorktreeSnapshot(
                worktree: Worktree(id: Worktree.makeId(path: path), projectId: project, name: branch, branch: branch,
                                   path: path, status: .clean, lastActivity: .distantPast),
                operation: operation, isArchived: false
            ),
            project: ProjectSnapshot(ProjectConfig(
                id: project, name: "repo", path: "/srv/\(project)", color: "blue", addedAt: .distantPast
            )),
            isMain: isMain, workspaceCheckoutName: nil
        )
    }

    /// Every detached checkout shares the branch value "(detached)", so the
    /// row names its folder, as a local row does.
    @Test func aDetachedHostWorktreeIsTitledByItsFolder() {
        var detached = hostWorktree("spike")
        detached.snapshot.worktree.branch = "(detached)"
        let snapshot = NativePeerSidebarSnapshot.build(
            peers: [RemoteHelloPeer(serverId: "b", name: "Mac B", state: "online")],
            rows: [], hostWorktrees: ["b": [hostWorktree("main", isMain: true), detached]]
        )

        let worktrees = snapshot.groups[0].repos(ordering: .manual)[0].worktrees
        #expect(worktrees.map(\.title) == ["main", "spike"])
        #expect(worktrees.map(\.isDetached) == [false, true])
    }

    /// An idle row is summarized with the git metrics the host's worktree list carries.
    @Test func hostWorktreesListIdleOnesAndJoinSessionRowsByWorktreeId() {
        let (main, feature, idle) = (hostWorktree("main", isMain: true), hostWorktree("feature"), hostWorktree("idle"))
        func metrics(_ worktree: PeerHostWorktree, added: Int) -> RemoteWorktreeOption {
            RemoteWorktreeOption(
                id: worktree.snapshot.worktree.id, projectName: "repo", worktreeName: worktree.snapshot.worktree.name,
                branch: worktree.snapshot.worktree.branch, path: worktree.snapshot.worktree.path.path, metricsAvailable: true,
                comparisonRef: "origin/main", commitCount: 2, changedFileCount: 1, addedLines: added, deletedLines: 3, conflictCount: 0
            )
        }
        let snapshot = NativePeerSidebarSnapshot.build(
            peers: [RemoteHelloPeer(serverId: "b", name: "Mac B", state: "online")],
            rows: [worktreeRow("s", project: "repo", worktreeId: feature.snapshot.worktree.id, branch: "feature", projectId: "p")],
            hostWorktrees: ["b": [main, feature, idle]],
            worktreeMetrics: ["b": [idle.snapshot.worktree.id: metrics(idle, added: 7), feature.snapshot.worktree.id: metrics(feature, added: 9)]]
        )

        let repos = snapshot.groups[0].repos(ordering: .manual)
        #expect(repos.map(\.name) == ["repo"])
        let worktrees = repos[0].worktrees
        #expect(worktrees.map(\.title) == ["main", "feature", "idle"])
        #expect(worktrees[1].sessions.map(\.id) == ["b:s"])
        #expect(worktrees[1].host == feature)
        #expect(worktrees[2].sessions.isEmpty)
        #expect(worktrees[2].worktree?.branch == "idle")
        #expect(worktrees[2].worktree.map { [$0.addedLines, $0.deletedLines, $0.commitCount] } == [7, 3, 2])
        // A session's own summary still comes first.
        #expect(worktrees[1].worktree?.addedLines != 9)
        #expect(worktrees[0].worktree?.metricsAvailable == false)
        #expect(worktrees[2].peerWorktreeId == idle.snapshot.worktree.id)
    }

    @Test func peersWithoutTheHostChannelKeepSessionDerivedGrouping() {
        let peers = [
            RemoteHelloPeer(serverId: "b", name: "Mac B", state: "online"),
            RemoteHelloPeer(serverId: "c", name: "Mac C", state: "online")
        ]
        let rows = [
            worktreeRow("s", project: "repo", worktreeId: "w", projectId: "p"),
            row("t", peer: "c", status: "idle")
        ]
        let withHosts = NativePeerSidebarSnapshot.build(peers: peers, rows: rows, hostWorktrees: ["b": [hostWorktree("idle")]])

        #expect(withHosts.groups[1] == NativePeerSidebarSnapshot.build(peers: peers, rows: rows).groups[1])
        #expect(withHosts.groups[1].hostWorktrees == nil)
    }

    @Test(arguments: [
        (WorktreeOperation.deleting, "Deleting…", "fg-muted", true),
        (.archiving, "Archiving…", "fg-muted", true),
        (.preparingDelete, "Preparing deletion…", "fg-muted", true),
        (.deleteFailed(message: "locked\n"), "Delete failed: locked", "del", false),
    ] as [(WorktreeOperation, String, String, Bool)])
    func hostOperationsOutrankSessionStatus(_ operation: WorktreeOperation, note: String, colorToken: String, pulses: Bool) {
        let group = NativePeerWorktreeGroup(
            id: "w", sessions: [worktreeRow("a", project: "repo", worktreeId: "w", status: "streaming")],
            host: hostWorktree("feature", operation: operation)
        )
        #expect(group.status == .init(note: note, colorToken: colorToken, pulses: pulses))
    }

    @Test func peerWorktreeStatusRanksWaitingOverRunningAndHidesIdle() {
        let waiting = NativePeerWorktreeGroup(id: "w", sessions: [
            worktreeRow("a", project: "alas", worktreeId: "w", status: "streaming"),
            worktreeRow("b", project: "alas", worktreeId: "w", status: "awaitingPermission")
        ])
        #expect(waiting.status?.note == "needs permission")
        #expect(waiting.status?.pulses == false)

        let running = NativePeerWorktreeGroup(id: "w", sessions: [
            worktreeRow("a", project: "alas", worktreeId: "w", status: "streaming")
        ])
        #expect(running.status?.note == "running")
        #expect(running.status?.pulses == true)

        let idle = NativePeerWorktreeGroup(id: "w", sessions: [
            worktreeRow("a", project: "alas", worktreeId: "w")
        ])
        #expect(idle.status == nil)
    }

    @Test(arguments: [
        ("streaming", ActivityState.busy),
        ("awaitingPermission", .permissionRequest),
        ("awaitingInput", .awaitingInput),
        ("idle", nil),
        ("somethingNewer", nil),
    ] as [(String, ActivityState?)])
    func peerSessionTabsTintLikeLocalTabs(status: String, expected: ActivityState?) {
        #expect(row("s", peer: "b", status: status).tabActivityState == expected)
    }
}
