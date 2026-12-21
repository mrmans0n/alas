import Foundation
import Testing
@testable import AlasCore

@Suite struct RemoteSessionDirectoryTests {
    private func wt(_ project: String = "alas", _ name: String = "main", branch: String = "main", path: String = "/r/main", changed: Int = 0) -> RemoteWorktreeSummary {
        RemoteWorktreeSummary(projectName: project, worktreeName: name, branch: branch, path: path, metricsAvailable: true, comparisonRef: nil, commitCount: 0, changedFileCount: changed, addedLines: 0, deletedLines: 0, conflictCount: 0)
    }

    private func session(_ id: String, title: String = "t", status: String = "idle", active: Bool = true, project: String? = "p1", worktreeId: String? = "w1", at: Int64 = 1, worktree: RemoteWorktreeSummary? = nil, serverId: String? = nil, serverName: String? = nil, parent: String? = nil, checkout: RemoteSessionCheckout? = nil) -> RemoteSessionSummary {
        RemoteSessionSummary(id: id, title: title, agentId: "a", status: status, canDrive: false, isActive: active, projectId: project, worktreeId: worktreeId, updatedAt: at, worktree: worktree ?? wt(), serverId: serverId, serverName: serverName, parentSessionId: parent, checkout: checkout)
    }

    private func sections(_ s: [RemoteSessionSummary]) -> [RemoteRepoSection] {
        RemoteSessionDirectory.sections(s, localHostName: "Mac")
    }

    @Test func sessionRowsNestChildrenUnderTheirParentAndRankGroupsByTheirNeediestSession() throws {
        let list = [
            session("idleNew", at: 9),
            session("parent", at: 5),
            session("child", status: "awaitingPermission", at: 4, parent: "parent"),
            session("grandchild", at: 3, parent: "child"),
            session("running", status: "streaming", at: 2),
        ]
        let w = try #require(sections(list).first?.worktrees.first)
        #expect(w.sessionRows.map(\.id) == ["parent", "child", "grandchild", "running", "idleNew"])
        #expect(w.sessionRows.map(\.depth) == [0, 1, 1, 0, 0])
    }

    @Test func sessionRowsListAChildWhoseParentIsNotOpenHereAtTopLevel() throws {
        let list = [session("orphan", at: 2, parent: "elsewhere"), session("other", at: 1)]
        let w = try #require(sections(list).first?.worktrees.first)
        #expect(w.sessionRows.map(\.id) == ["orphan", "other"])
        #expect(w.sessionRows.map(\.depth) == [0, 0])
    }

    @Test(arguments: [
        (["w1", "w1"], 1),
        (["w1", "w2"], 2),
        ([nil, nil], 1),  // same path
    ] as [([String?], Int)])
    func groupsByRepoThenWorktree(ids: [String?], expected: Int) {
        let s = ids.enumerated().map { session("s\($0.offset)", worktreeId: $0.element) }
        let result = sections(s)
        #expect(result.count == 1)
        #expect(result[0].worktrees.count == expected)
    }

    @Test func aMachineCheckoutsSessionsJoinTheirLocalProjectsSection() {
        var remote = wt("alas", "feature", path: "/m/feature")
        remote.linkedProjectId = "p1"
        let result = sections([session("s1"), session("s2", project: "p-mini", worktreeId: "w2", worktree: remote)])
        #expect(result.count == 1)
        #expect(result[0].worktrees.count == 2)
    }

    @Test func aWorkspaceCheckoutsSessionsShareOneRowTitledByItsBranch() throws {
        let checkout = RemoteSessionCheckout(id: "c1", name: "Shop", branch: "feat/x", rootPath: "/w/shop", members: [])
        let result = sections([
            RemoteSessionSummary(id: "s1", title: "t", agentId: "a", status: "idle", canDrive: false, projectId: nil, worktreeId: nil, updatedAt: 2, checkout: checkout),
            RemoteSessionSummary(id: "s2", title: "t", agentId: "a", status: "idle", canDrive: false, projectId: nil, worktreeId: nil, updatedAt: 3, checkout: checkout),
            session("s3"),
        ])
        #expect(result.count == 2)
        let section = try #require(result.first { $0.id == "|workspace:Shop" })
        #expect(section.title == "Shop")
        #expect(section.repositoryKey == nil)
        #expect(section.worktrees.map(\.id) == ["checkout:c1"])
        #expect(section.worktrees.first?.title == "feat/x")
        #expect(section.worktrees.first?.summary == nil)
        #expect(section.worktrees.first?.activeSessions.map(\.id) == ["s2", "s1"])
    }

    @Test func worktreeKeyFallsBackToSessionIdWithoutPathOrId() {
        let bare = { (id: String) in
            RemoteSessionSummary(id: id, title: "t", agentId: "a", status: "idle", canDrive: false, projectId: nil, worktreeId: nil)
        }
        let result = sections([bare("a"), bare("b")])
        #expect(result.count == 1)
        #expect(result[0].title == "Other")
        #expect(result[0].worktrees.map(\.id).sorted() == ["a", "b"])
    }

    @Test func federatedSessionsGroupUnderTheirHost() {
        let local = session("s1")
        let remote = session("srv:s1", serverId: "srv", serverName: "Studio")
        let result = sections([local, remote])
        #expect(result.count == 2)
        #expect(Set(result.map(\.hostName)) == [nil, "Studio"])
    }

    @Test func closedSessionsAreSeparated() {
        let result = sections([session("a"), session("b", active: false)])
        let w = result[0].worktrees[0]
        #expect(w.activeSessions.map(\.id) == ["a"])
        #expect(w.closedSessions.map(\.id) == ["b"])
    }

    @Test func sortsByRecencyThenTitle() {
        let result = sections([
            session("a", project: "old", worktreeId: "x", at: 1, worktree: wt("Old")),
            session("b", project: "new", worktreeId: "y", at: 9, worktree: wt("New")),
        ])
        #expect(result.map(\.title) == ["New", "Old"])
    }

    @Test(arguments: [
        (RemoteSessionFilter.running, "streaming", 0, true),
        (.running, "idle", 0, false),
        (.dirty, "idle", 2, true),
        (.dirty, "idle", 0, false),
    ])
    func filtersMatchTheWebClient(filter: RemoteSessionFilter, status: String, changed: Int, kept: Bool) {
        let s = sections([session("a", status: status, worktree: wt(changed: changed))])
        #expect(RemoteSessionDirectory.filter(s, by: filter, query: "").count == (kept ? 1 : 0))
    }

    @Test(arguments: [("awaitingPermission", true), ("awaitingInput", true), ("streaming", false), ("idle", false)])
    func attentionOnlyForActiveSessionsAwaitingTheUser(status: String, expected: Bool) {
        #expect(sections([session("a", status: status)])[0].worktrees[0].needsAttention == expected)
        #expect(!sections([session("a", status: status, active: false)])[0].worktrees[0].needsAttention)
    }

    @Test(arguments: [
        (["idle", "streaming", "awaitingInput"], "s2"),
        (["idle", "streaming"], "s1"),
        (["idle", "idle"], "s0"),
    ])
    func leadSessionPrefersWaitingThenRunningThenNewest(statuses: [String], expected: String) throws {
        // Index 0 is the newest, as `sections` sorts them.
        let list = statuses.enumerated().map { session("s\($0.offset)", status: $0.element, at: Int64(10 - $0.offset)) }
        let w = try #require(sections(list).first?.worktrees.first)
        #expect(w.leadSession?.id == expected)
    }

    @Test func leadSessionFallsBackToTheNewestClosedOne() throws {
        let w = try #require(sections([session("old", active: false, at: 1), session("new", active: false, at: 5)]).first?.worktrees.first)
        #expect(w.leadSession?.id == "new")
    }

    @Test func attentionFirstKeepsRecencyWithinEachGroup() throws {
        let list = [
            session("a", worktreeId: "idleNew", at: 9),
            session("b", status: "streaming", worktreeId: "running", at: 5),
            session("c", status: "awaitingPermission", worktreeId: "waiting", at: 1),
            session("d", worktreeId: "idleOld", at: 3),
        ]
        let worktrees = try #require(sections(list).first?.worktrees)
        #expect(RemoteSessionDirectory.attentionFirst(worktrees).map(\.id) == ["waiting", "running", "idleNew", "idleOld"])
    }

    @Test(arguments: [
        (RemoteWorktreeSort.lastUpdateDesc, true, ["b", "c", "a"]),
        (.lastUpdateAsc, true, ["a", "c", "b"]),
        (.creationDesc, true, ["a", "b", "c"]),
        (.creationAsc, true, ["c", "b", "a"]),
        (.creationAsc, false, ["b", "c", "a"]),  // a host without createdAt keeps recency
        (.branchAsc, true, ["c", "b", "a"]),  // by branch, not directory
    ])
    func sortsWorktreesLikeTheMacSidebar(sort: RemoteWorktreeSort, hasCreatedAt: Bool, expected: [String]) throws {
        // (worktree, updatedAt, createdAt, branch); "Y" pins the case-insensitive branch order.
        let list = [("a", 1, 30.0, "z"), ("B", 9, 20.0, "Y"), ("c", 5, 10.0, "x")].map { name, at, created, branch in
            var summary = wt("alas", name, branch: branch, path: "/r/\(name)")
            if hasCreatedAt || name != "a" { summary.createdAt = created }
            return session(name.lowercased(), worktreeId: name.lowercased(), at: Int64(at), worktree: summary)
        }
        let worktrees = try #require(sections(list).first?.worktrees)
        #expect(RemoteSessionDirectory.sorted(worktrees, by: sort).map(\.id) == expected)
    }

    @Test(arguments: [
        (1500, 516, 3), (10, 0, 4), (0, 10, 0), (0, 0, 0),
        // A side with any lines keeps one mark, however lopsided the diff.
        (1000, 1, 3), (1, 1000, 1),
    ])
    func diffMarksSplitByTheShareOfAddedLines(added: Int, deleted: Int, marks: Int) {
        let summary = RemoteWorktreeSummary(projectName: "p", worktreeName: "w", branch: "b", path: "/p", metricsAvailable: true,
                                            comparisonRef: nil, commitCount: 0, changedFileCount: 1,
                                            addedLines: added, deletedLines: deleted, conflictCount: 0)
        #expect(summary.addedMarks() == marks)
    }

    @Test func aStackShepherdStandsInForTheStackCount() {
        let stack = RemoteWorktreeGlance.Stack(merged: 2, total: 5)
        let request = RemoteWorktreeGlance.Shepherd(number: "#12", note: "ready to merge", isLoud: false, replacesStack: false)
        let stackShepherd = RemoteWorktreeGlance.Shepherd(number: "5 PRs", note: nil, isLoud: false, replacesStack: true)
        #expect(RemoteWorktreeGlance(stack: stack, shepherd: request).shownStack == stack)
        #expect(RemoteWorktreeGlance(stack: stack, shepherd: stackShepherd).shownStack == nil)
        #expect(stack.text == "2/5")
        #expect(RemoteWorktreeGlance.Stack(merged: nil, total: 5).text == "5")
        #expect(request.text == "#12 ready to merge")
        #expect(stackShepherd.text == "5 PRs")
    }

    @Test func aProjectGlanceCountsEachWorktreeOnceUnderItsNeediestState() {
        var shepherded = wt("alas", "review", path: "/r/review")
        shepherded.glance = RemoteWorktreeGlance(shepherd: .init(number: "#12", note: nil, isLoud: false, replacesStack: false))
        var loud = wt("alas", "failing", path: "/r/failing")
        loud.glance = RemoteWorktreeGlance(shepherd: .init(number: "#13", note: "needs you", isLoud: true, replacesStack: false))
        let list = [
            // Waiting on you while another session in it streams: counted as needing you, not working.
            session("ask", status: "awaitingPermission", worktreeId: "w1"),
            session("run", status: "streaming", worktreeId: "w1"),
            session("busy", status: "streaming", worktreeId: "w2", worktree: wt("alas", "busy", path: "/r/busy")),
            session("idle", worktreeId: "w3", worktree: shepherded),
            session("calm", worktreeId: "w4", worktree: wt("alas", "calm", path: "/r/calm")),
            // A shepherd asking for you counts as needing you even while its agent streams.
            session("loud", status: "streaming", worktreeId: "w5", worktree: loud),
        ]
        let glance = RemoteProjectGlance(sections(list).flatMap(\.worktrees))
        #expect(glance == RemoteProjectGlance(worktrees: 5, working: 1, needsYou: 2, inReview: 2))
        #expect(!glance.isIdle)
    }

    /// RGBA pixels, premultiplied: `count` copies of each colour.
    private static func pixels(_ colors: [(r: UInt8, g: UInt8, b: UInt8, a: UInt8, count: Int)]) -> [UInt8] {
        colors.flatMap { c in (0..<c.count).flatMap { _ in [c.r, c.g, c.b, c.a] } }
    }

    @Test(arguments: [
        // A red mark on a white tile with a black outline: the white and black are ignored.
        (pixels([(255, 255, 255, 255, 60), (0, 0, 0, 255, 20), (220, 30, 30, 255, 10)]), "red"),
        // The larger vivid area wins over a smaller one.
        (pixels([(30, 60, 220, 255, 30), (220, 30, 30, 255, 10)]), "blue"),
        // Transparent pixels don't count, whatever their colour.
        (pixels([(0, 200, 0, 0, 80), (30, 60, 220, 255, 5)]), "blue"),
        // Half-transparent red, premultiplied, still reads as red.
        (pixels([(110, 15, 15, 160, 10)]), "red"),
        // Nothing vivid: a grey glyph on white.
        (pixels([(255, 255, 255, 255, 50), (128, 128, 128, 255, 50)]), "none"),
    ] as [([UInt8], String)])
    func anIconImagesWashTakesItsDominantVividColour(rgba: [UInt8], expected: String) {
        let rgb = RemoteProjectIconPalette.dominant(rgba: rgba)
        let name: String = switch rgb {
        case nil: "none"
        case let c? where c.red > c.green && c.red > c.blue: "red"
        case let c? where c.blue > c.red && c.blue > c.green: "blue"
        default: "other"
        }
        #expect(name == expected)
    }

    @Test func aProjectIconFallsBackToItsLettersWhenItsGlyphCannotBeDrawn() {
        let pixels = Data([1, 2, 3])
        func glyph(_ icon: RemoteProjectIcon, images: [String: Data] = [:]) -> RemoteProjectIcon.Glyph {
            icon.glyph(images: images, hasSymbol: { $0 == "house" })
        }
        #expect(glyph(.init(mode: .symbol, color: "#000000", label: "AL", symbol: "house")) == .symbol("house"))
        #expect(glyph(.init(mode: .symbol, color: "#000000", label: "AL", symbol: "macos.only")) == .label("AL"))
        #expect(glyph(.init(mode: .emoji, color: "#000000", label: "AL", emoji: "🦉")) == .emoji("🦉"))
        // A list sends an image once; the other worktrees of the project name it by key.
        let keyed = RemoteProjectIcon(mode: .image, color: "#000000", label: "AL", imageKey: "p/abc.png")
        #expect(glyph(keyed) == .label("AL"))
        #expect(glyph(keyed, images: ["p/abc.png": pixels]) == .image(pixels))
        var unknown = keyed
        unknown.mode = "hologram"
        #expect(glyph(unknown, images: ["p/abc.png": pixels]) == .label("AL"))

        var first = wt("alas", "main", branch: "main", path: "/alas")
        first.projectIcon = RemoteProjectIcon(mode: .image, color: "#000000", label: "AL", imageKey: "p/abc.png", imageData: pixels)
        var second = wt("alas", "feature", branch: "feature", path: "/alas-feature")
        second.projectIcon = keyed
        #expect(RemoteProjectIcon.images(in: [second, first]) == ["p/abc.png": pixels])
    }

    @Test func aMachineIsNamedOnlyWhenItsIconIsShared() {
        #expect(RemoteMachineMark.mark(icon: .laptop, name: "air", among: [.laptop]) == nil)
        #expect(RemoteMachineMark.mark(icon: .office, name: "work", among: [.laptop, .office, .laptop])?.showsName == false)
        #expect(RemoteMachineMark.mark(icon: .laptop, name: "air", among: [.laptop, .office, .laptop])?.showsName == true)
    }

    @Test func closedSessionsNeverCountAsRunning() {
        let s = sections([session("a", status: "streaming", active: false)])
        #expect(RemoteSessionDirectory.filter(s, by: .running, query: "").isEmpty)
    }

    @Test(arguments: ["ALAS", "feature", "feat/x", "fix login", "LOGIN"])
    func queryMatchesRepoWorktreeBranchOrSessionTitle(query: String) {
        let s = sections([session("a", title: "Fix login", worktree: wt("alas", "feature", branch: "feat/x"))])
        #expect(RemoteSessionDirectory.filter(s, by: .all, query: query).count == 1)
        #expect(RemoteSessionDirectory.filter(s, by: .all, query: "zzz").isEmpty)
    }

    @Test func countsPerFilter() {
        let s = sections([
            session("a", status: "streaming", project: "p1", worktree: wt("A", changed: 1)),
            session("b", project: "p2", worktreeId: "w2", worktree: wt("B", changed: 3)),
            session("c", project: "p3", worktreeId: "w3", worktree: wt("C")),
        ])
        let c = RemoteSessionDirectory.counts(s)
        #expect(c[.all] == 3)
        #expect(c[.running] == 1)
        #expect(c[.dirty] == 2)
    }

    private func source(_ number: Int, serverId: String? = "owner", live: Bool = true,
                        sessions: [RemoteSessionSummary]) -> RemoteSessionCatalog.Source {
        RemoteSessionCatalog.Source(
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(number)")!,
            serverId: serverId, name: "Mac \(number)", isLive: live, sessions: sessions
        )
    }

    /// One session per checkout: (machine, project id, repository key, updatedAt).
    private func projectGroups(_ checkouts: [(Int, String, String?, Int64)]) -> [RemoteSessionCatalog.ProjectGroup] {
        let sources = Dictionary(grouping: checkouts, by: \.0).map { machine, rows in
            source(machine, serverId: "mac\(machine)", sessions: rows.map { _, project, key, at in
                var summary = wt(project.uppercased(), "\(project)-\(machine)", path: "/r/\(project)")
                summary.repositoryKey = key
                return session("\(project)-\(machine)-\(at)", project: project, worktreeId: "\(project)-\(machine)-\(at)",
                               at: at, worktree: summary)
            })
        }
        return RemoteSessionCatalog.projects(from: RemoteSessionCatalog.hosts(from: sources))
    }

    @Test func oneRepositoryMergesAcrossMachinesNewestFirst() throws {
        let groups = projectGroups([
            (1, "alas", "github.com/o/alas", 5),
            (1, "site", "github.com/o/site", 1),
            (2, "alas", "github.com/o/alas", 9),
        ])
        #expect(groups.map(\.title) == ["ALAS", "SITE"])
        let alas = try #require(groups.first)
        #expect(alas.id == "repo:github.com/o/alas")
        #expect(alas.rows.map(\.worktree.title) == ["alas-2", "alas-1"])
        #expect(alas.hostIDs == [.server("mac2"), .server("mac1")])
    }

    @Test func noProjectIsPinnedFirstAndMergesAcrossMachines() throws {
        let groups = projectGroups([
            (1, RemoteRepoSection.noProjectID, nil, 1),
            (2, RemoteRepoSection.noProjectID, nil, 2),
            (1, "alas", "k", 9),
        ])
        #expect(groups.map(\.isNoProject) == [true, false])
        #expect(groups.first?.hostIDs == [.server("mac2"), .server("mac1")])
        let host = try #require(RemoteSessionCatalog.hosts(from: [source(1, sessions: [
            session("s1", project: "alas", worktreeId: "w1", at: 9),
            session("s2", project: RemoteRepoSection.noProjectID, worktreeId: "home", at: 1,
                    worktree: wt("No project", "mrm", path: "/Users/mrm")),
        ])]).first)
        #expect(host.sections.map(\.isNoProject) == [true, false])
    }

    @Test func newSessionPlacementsPreferTheMachineAndWorktreeUsedLast() throws {
        let groups = projectGroups([(1, "alas", "k", 5), (1, "alas", "k", 7), (2, "alas", "k", 9)])
        let alas = try #require(groups.first { $0.id == "repo:k" })
        #expect(alas.placements.map(\.hostID) == [.server("mac2"), .server("mac1")])
        #expect(alas.placements.map(\.projectId) == ["alas", "alas"])
        #expect(alas.placements.map(\.worktreeId) == ["alas-2-9", "alas-1-7"])
    }

    @Test func aMachineCheckoutStartsNewSessionsInItsLocalProject() {
        var remote = wt("alas", "feature", path: "/m/feature")
        remote.linkedProjectId = "p1"
        let entry = sections([session("s2", project: "p-ssh", worktreeId: "w2", worktree: remote)])[0].worktrees[0]
        #expect(entry.projectId == "p1")
    }

    @Test(arguments: [
        // A folder, or a host too old to send keys.
        ([(1, "notes", nil), (2, "notes", nil)], 2),
        // Two clones on machine 1 are not guessed between; machine 2's stays whole.
        ([(1, "alas", "k"), (1, "fork", "k"), (2, "alas", "k")], 3),
    ] as [([(Int, String, String?)], Int)])
    func projectsItCannotTellApartStayWithTheirMachine(checkouts: [(Int, String, String?)], expected: Int) {
        #expect(projectGroups(checkouts.map { ($0.0, $0.1, $0.2, 1) }).count == expected)
    }

    @Test func federatedCopiesAppearOnceUnderEachOwningHost() throws {
        let sources = (1...3).map { gateway in
            source(gateway, serverId: "mac\(gateway)", sessions: (1...3).map { owner in
                session(owner == gateway ? "s1" : "mac\(owner):s1", status: "streaming",
                        worktree: wt(changed: 1), serverId: owner == gateway ? nil : "mac\(owner)",
                        serverName: "Mac \(owner)")
            })
        }
        let hosts = RemoteSessionCatalog.hosts(from: sources)
        #expect(hosts.count == 3)
        #expect(hosts.flatMap(\.sections).flatMap(\.worktrees).count == 3)
        #expect(RemoteSessionDirectory.counts(hosts.flatMap(\.sections)) == [.all: 3, .running: 3, .dirty: 3])
        for host in hosts {
            let worktree = try #require(host.sections.first?.worktrees.first)
            #expect(worktree.activeSessions.map(\.id) == ["s1"])
            let route = try #require(host.route(for: "s1"))
            #expect(route.sessionId == "s1")
            #expect(sources.first { $0.id == route.hostID }?.name == host.name)
        }
    }

    @Test(arguments: [(true, true, 1), (false, true, 2), (true, false, 1), (false, false, 1)])
    func liveReportsBeatCacheThenPreferDirectRoutes(directLive: Bool, relayLive: Bool, expected: Int) throws {
        let direct = source(1, live: directLive, sessions: [session("s1", title: "Direct")])
        let relay = source(2, serverId: "relay", live: relayLive, sessions: [
            session("owner:s1", title: "Relayed", at: 9, serverId: "owner", serverName: "Owner"),
        ])
        let host = try #require(RemoteSessionCatalog.hosts(from: [relay, direct]).first { $0.id == .server("owner") })
        let route = try #require(host.route(for: "s1"))
        #expect(route.hostID == (expected == 1 ? direct.id : relay.id))
        #expect(route.sessionId == (expected == 1 ? "s1" : "owner:s1"))
        #expect(host.sections.first?.worktrees.first?.activeSessions.first?.title == (expected == 1 ? "Direct" : "Relayed"))
    }

    @Test(arguments: [(false, false), (true, false), (true, true)])
    func machineIsUnreachableOnlyWhenEveryRouteIsOffline(directOffline: Bool, relayOffline: Bool) throws {
        let direct = source(1, live: !directOffline, sessions: [session("s1")])
        let relay = source(2, serverId: "relay", live: !relayOffline, sessions: [session("owner:s1", serverId: "owner")])
        let offline = Set([directOffline ? direct.id : nil, relayOffline ? relay.id : nil].compactMap(\.self))
        let host = try #require(RemoteSessionCatalog.hosts(from: [direct, relay]).first { $0.id == .server("owner") })
        #expect(host.isUnreachable(pairingOffline: directOffline, isOffline: offline.contains) == (directOffline && relayOffline))
    }

    @Test(arguments: [
        ("owner", 1, "Owner"), ("owner", 2, "Owner"), (nil, 1, nil), (nil, 2, "Relay"), ("", 2, "Relay"),
    ] as [(String?, Int, String?)])
    func sessionNamesTheMacRunningIt(serverId: String?, pairedCount: Int, expected: String?) {
        let summary = session("s1", serverId: serverId, serverName: serverId == nil ? nil : "Owner")
        #expect(summary.machineName(pairedName: "Relay", pairedCount: pairedCount) == expected)
    }

    @Test(arguments: [true, false])
    func machineWithoutSessionsFollowsItsPairing(pairingOffline: Bool) throws {
        let host = try #require(RemoteSessionCatalog.hosts(from: [source(1, live: false, sessions: [])]).first)
        #expect(host.isUnreachable(pairingOffline: pairingOffline, isOffline: { _ in true }) == pairingOffline)
    }

    @Test(arguments: [true, false])
    func liveOwnerCatalogRemovesSessionsOnlyRelaysStillReport(ownerLive: Bool) throws {
        let owner = source(1, live: ownerLive, sessions: [])
        let relay = source(2, serverId: "relay", sessions: [session("owner:gone", serverId: "owner")])
        let host = try #require(RemoteSessionCatalog.hosts(from: [owner, relay]).first { $0.id == .server("owner") })
        #expect(host.sections.flatMap(\.worktrees).count == (ownerLive ? 0 : 1))
    }

    @Test func relayOnlyOwnerKeepsOneStableRoute() throws {
        let first = source(1, serverId: "relay1", sessions: [session("owner:s1", serverId: "owner", serverName: "Studio")])
        let second = source(2, serverId: "relay2", sessions: [session("owner:s1", serverId: "owner", serverName: "Studio")])
        for sources in [[first, second], [second, first]] {
            let host = try #require(RemoteSessionCatalog.hosts(from: sources).first { $0.id == .server("owner") })
            #expect(host.name == "Studio")
            #expect(host.sections.flatMap(\.worktrees).count == 1)
            #expect(host.route(for: "s1")?.hostID == first.id)
            #expect(host.route(for: "s1")?.sessionId == "owner:s1")
        }
    }

    @Test func unidentifiedPairingsKeepMatchingCheckoutsSeparate() {
        let hosts = RemoteSessionCatalog.hosts(from: [
            source(1, serverId: nil, sessions: [session("s1")]),
            source(2, serverId: nil, sessions: [session("s1")]),
        ])
        #expect(hosts.count == 2)
        #expect(Set(hosts.map(\.id)).count == 2)
        #expect(hosts.flatMap(\.sections).flatMap(\.worktrees).count == 2)
    }

    @Test(arguments: ["s1", "part:session", "owner:session"])
    func relayRoutePreservesTheOriginalSessionID(nativeID: String) throws {
        let direct = source(1, live: false, sessions: [session(nativeID)])
        let relay = source(2, serverId: "relay", sessions: [session("owner:\(nativeID)", serverId: "owner")])
        let host = try #require(RemoteSessionCatalog.hosts(from: [direct, relay]).first { $0.id == .server("owner") })
        #expect(host.sections.first?.worktrees.first?.activeSessions.map(\.id) == [nativeID])
        #expect(host.route(for: nativeID)?.sessionId == "owner:\(nativeID)")
    }

    @Test(arguments: ["awaitingPermission", "awaitingInput"])
    func inboxShowsOneEntryForDirectAndRelayedCopies(status: String) throws {
        let owner = source(1, sessions: [session("s1", status: status)])
        let reports = [owner] + (2...3).map { gateway in
            source(gateway, serverId: "gateway\(gateway)", sessions: [
                session("owner:s1", status: status, serverId: "owner", serverName: "Owner"),
            ])
        }
        let entries = RemoteSessionCatalog.attentionEntries(from: reports)
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.id.owner == .server("owner"))
        #expect(entry.id.sessionId == "s1")
        #expect(entry.route.hostID == owner.id)
        #expect(entry.route.sessionId == "s1")
        #expect(entry.hostName == "Mac 1")
    }

    @Test func inboxFiltersPendingRequestsAfterReconcilingOwnerState() {
        let owner = source(1, sessions: [
            session("waiting", status: "awaitingInput"),
            session("answered", status: "idle"),
            session("closed", status: "awaitingPermission", active: false),
        ])
        let relay = source(2, serverId: "gateway", sessions: ["waiting", "answered", "closed", "removed"].map {
            session("owner:\($0)", status: "awaitingPermission", serverId: "owner")
        })
        let entries = RemoteSessionCatalog.attentionEntries(from: [owner, relay])
        #expect(entries.map(\.id.sessionId) == ["waiting"])
    }

    @Test func inboxIdentityStaysStableWhenItsPreferredRouteChanges() throws {
        let sessions = [session("s1", status: "awaitingPermission")]
        let relay = source(2, serverId: "gateway", sessions: [
            session("owner:s1", status: "awaitingPermission", serverId: "owner"),
        ])
        let cached = source(1, live: false, sessions: sessions)
        let online = source(1, live: true, sessions: sessions)
        let before = try #require(RemoteSessionCatalog.attentionEntries(from: [cached, relay]).first)
        let after = try #require(RemoteSessionCatalog.attentionEntries(from: [online, relay]).first)
        #expect(before.id == after.id)
        #expect(before.route.hostID == relay.id)
        #expect(before.route.sessionId == "owner:s1")
        #expect(after.route.hostID == online.id)
        #expect(after.route.sessionId == "s1")
    }

    @Test func inboxKeepsIdenticalSessionIDsOnDifferentOwnersSeparate() {
        let entries = RemoteSessionCatalog.attentionEntries(from: [
            source(1, serverId: "owner1", sessions: [session("s1", status: "awaitingPermission")]),
            source(2, serverId: "owner2", sessions: [session("s1", status: "awaitingPermission")]),
        ])
        #expect(entries.count == 2)
        #expect(Set(entries.map(\.id)).count == 2)
    }

    @Test func hostCarriesItsOwnIconElseTheRelayingMacsElseTheLaptop() {
        let hosts = RemoteSessionCatalog.hosts(from: [
            RemoteSessionCatalog.Source(id: UUID(), serverId: "server", name: "Server", icon: .server,
                                        relayedIcons: ["studio": .macStudio], isLive: true,
                                        sessions: [session("studio:s1", serverId: "studio", serverName: "Studio")]),
            RemoteSessionCatalog.Source(id: UUID(), serverId: "plain", name: "Plain", isLive: true, sessions: []),
        ])
        #expect(hosts.first { $0.name == "Server" }?.icon == .server)
        #expect(hosts.first { $0.name == "Studio" }?.icon == .macStudio)
        #expect(hosts.first { $0.name == "Plain" }?.icon == .laptop)
    }
}
