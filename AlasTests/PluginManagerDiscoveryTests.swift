import Foundation
import Synchronization
import Testing
@testable import Alas

struct PluginManagerDiscoveryTests {
    @Test func invalidAndDuplicateFoldersAreReportedAndNotLoaded() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "PluginDiscovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func install(_ folder: String, id: String, script: Bool = true, entry: String = "plugin.js") throws {
            let dir = root.appending(path: folder)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{"id":"\#(id)","name":"N","version":"1","api":4,"entry":"\#(entry)"}"#.utf8)
                .write(to: dir.appending(path: "plugin.json"))
            if script { try Data([0]).write(to: dir.appending(path: "plugin.js")) }
        }
        try install("good", id: "io.x.good")
        // A dot-folder is a plugin like any other.
        try install(".dotted", id: "io.x.dotted")
        // Refused by its size, before it is read.
        try install("too-big", id: "io.x.toobig", script: false)
        try Data(count: PluginLimits().maxSourceBytes + 1).write(to: root.appending(path: "too-big/plugin.js"))
        try install("no-script", id: "io.x.noscript", script: false)
        try install("dup-a", id: "io.x.dup")
        try install("dup-b", id: "io.x.dup")
        // A local copy shadows the catalog's copy in the folder named after the id.
        try install("io.x.shadowed", id: "io.x.shadowed")
        try install("my-build", id: "io.x.shadowed")
        // An entry symlinked to a file outside its folder escapes the folder.
        try install("linked-out", id: "io.x.linkedout", script: false)
        let outside = root.appending(path: "outside.js")
        try Data([0]).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "linked-out/plugin.js"), withDestinationURL: outside)
        // So does an entry that reaches its file through a symlinked directory.
        try install("linked-dir", id: "io.x.linkeddir", script: false, entry: "link/plugin.js")
        let outsideDir = FileManager.default.temporaryDirectory.appending(path: "PluginDiscoveryOutside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try Data([0]).write(to: outsideDir.appending(path: "plugin.js"))
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "linked-dir/link"), withDestinationURL: outsideDir)

        let result = PluginManager.discover(in: root)

        #expect(result.plugins.map(\.folder.lastPathComponent) == [".dotted", "good", "my-build"])
        #expect(Set(result.invalid.map(\.folder.lastPathComponent)) == ["no-script", "dup-a", "dup-b", "linked-out", "linked-dir", "io.x.shadowed", "too-big"])
    }

    /// The user approves what a row showed. If the files changed and were rescanned since, that
    /// approval must not start the old bytes or leave the new ones looking approved.
    @MainActor
    @Test func approvingAStaleRowStartsNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "PluginStaleApproval-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "PluginManagerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func install(_ source: Data) throws {
            let dir = root.appending(path: "p")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{"id":"io.x.p","name":"P","version":"1","api":4,"entry":"plugin.js"}"#.utf8)
                .write(to: dir.appending(path: "plugin.json"))
            try source.write(to: dir.appending(path: "plugin.js"))
        }
        let activate = #"{"jsonrpc":"2.0","id":0,"result":{}}"#
        let project = ProjectConfig(id: "proj", name: "Project", path: "/tmp/proj", color: "blue", addedAt: Date())
        let manager = PluginManager(
            directory: root, approvals: PluginApprovalStore(defaults: defaults),
            projects: { [project] },
            actions: { _ in .inert })

        try install(PluginJSFixture.source([[.send(activate)]]))
        await manager.reload()
        let staleRow = try #require(manager.plugins.first)

        try install(PluginJSFixture.source([[.send(activate), .send(activate)]]))
        await manager.reload()
        await manager.approve(staleRow)

        #expect(manager.hostsByKey.isEmpty)
        #expect(manager.plugins.first.map(manager.isApproved) == false)
    }

    @MainActor
    final class ProjectList {
        var projects: [ProjectConfig]
        init(_ projects: [ProjectConfig]) { self.projects = projects }
    }

    static func project(_ id: String) -> ProjectConfig {
        ProjectConfig(id: id, name: id, path: "/tmp/\(id)", color: "blue", addedAt: Date())
    }

    /// Stands in for `git remote -v`: answers with `kinds` and records which projects it was asked about.
    final class CodeHostProbe: Sendable {
        private let state: Mutex<(kinds: Set<CodeHostKind>?, probed: [String])>
        init(_ kinds: Set<CodeHostKind>?) { state = Mutex((kinds, [])) }
        var kinds: Set<CodeHostKind>? {
            get { state.withLock { $0.kinds } }
            set { state.withLock { $0.kinds = newValue } }
        }
        var probed: [String] { state.withLock { $0.probed } }
        func callAsFunction(_ project: ProjectConfig) -> Set<CodeHostKind>? {
            state.withLock {
                $0.probed.append(project.id)
                return $0.kinds
            }
        }
    }

    @MainActor
    func approvedManager(
        projects: ProjectList, api: Int = 4, requires codeHost: CodeHostKind? = nil, noProject: String? = nil,
        codeHosts: CodeHostProbe = CodeHostProbe(nil)
    ) async throws -> (PluginManager, cleanup: () -> Void) {
        let root = FileManager.default.temporaryDirectory.appending(path: "PluginReconcile-\(UUID().uuidString)")
        let suite = "PluginManagerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dir = root.appending(path: "p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let requires = noProject ?? codeHost.map { #","requires":{"codeHost":"\#($0.rawValue)"}"# } ?? ""
        try Data(#"{"id":"io.x.p","name":"P","version":"1","api":\#(noProject != nil ? 20 : codeHost == nil ? api : 17),"entry":"plugin.js"\#(requires)}"#.utf8)
            .write(to: dir.appending(path: "plugin.json"))
        try PluginJSFixture.source([[.send(#"{"jsonrpc":"2.0","id":0,"result":{}}"#)]])
            .write(to: dir.appending(path: "plugin.js"))
        let manager = PluginManager(
            directory: root, approvals: PluginApprovalStore(defaults: defaults),
            projects: { projects.projects }, actions: { _ in .inert },
            codeHostKinds: { codeHosts($0) })
        await manager.reload()
        await manager.approve(try #require(manager.plugins.first))
        return (manager, {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        })
    }

    @MainActor
    @Test func reconcileFollowsTheProjectList() async throws {
        let projects = ProjectList([Self.project("a")])
        let (manager, cleanup) = try await approvedManager(projects: projects)
        defer { cleanup() }
        let first = try #require(manager.host(pluginID: "io.x.p", projectID: "a"))
        projects.projects = [Self.project("b")]
        await manager.reconcile()
        #expect(manager.hostsByKey.keys.map(\.projectID) == ["b"])
        #expect(first.state == .stopped)
        await manager.shutdown()
    }

    /// A plugin-scoped write reaches the plugin's other instances, not the one that wrote it.
    @MainActor
    @Test func pluginStorageChangesReachEveryOtherInstance() async throws {
        let projects = ProjectList([Self.project("a"), Self.project("b"), Self.project("c")])
        let (manager, cleanup) = try await approvedManager(projects: projects, api: 9)
        defer { cleanup() }
        let writer = try #require(manager.host(pluginID: "io.x.p", projectID: "a"))
        await manager.pluginStorageChanged("k", by: writer)
        let told = ["a", "b", "c"].map { project in
            manager.host(pluginID: "io.x.p", projectID: project)?.trace.contains {
                $0.text.contains(#""method":"storage/changed""#) && $0.text.contains(#""scope":"plugin""#) && $0.text.contains(#""key":"k""#)
            } == true
        }
        #expect(told == [false, true, true])
        await manager.shutdown()
    }

    @MainActor
    @Test func disablingAPluginStopsItsHostsAndEnablingRestartsThem() async throws {
        let projects = ProjectList([Self.project("a")])
        let (manager, cleanup) = try await approvedManager(projects: projects)
        defer { cleanup() }
        let plugin = try #require(manager.plugins.first)
        await manager.setEnabled(plugin, false)
        #expect(manager.hostsByKey.isEmpty)
        #expect(!manager.isEnabled(plugin))
        await manager.reconcile()
        #expect(manager.hostsByKey.isEmpty, "reconcile must not restart a disabled plugin")
        await manager.setEnabled(plugin, true)
        #expect(manager.host(pluginID: "io.x.p", projectID: "a")?.state == .active)
        await manager.shutdown()
    }

    @MainActor
    @Test func aShutDownManagerDoesNotRestartHosts() async throws {
        let projects = ProjectList([Self.project("a")])
        let (manager, cleanup) = try await approvedManager(projects: projects)
        defer { cleanup() }
        await manager.shutdown()
        await manager.reconcile()
        await manager.reload()
        #expect(manager.hostsByKey.isEmpty)
    }

    /// Enabling from a settings row that a rescan has since replaced must not start the old bytes,
    /// whose approval is still stored under the old hash.
    @MainActor
    @Test func enablingAStaleRowDoesNotStartTheReplacedPlugin() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "PluginStaleEnable-\(UUID().uuidString)")
        let suite = "PluginManagerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        func install(_ source: Data) throws {
            let dir = root.appending(path: "p")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{"id":"io.x.p","name":"P","version":"1","api":4,"entry":"plugin.js"}"#.utf8)
                .write(to: dir.appending(path: "plugin.json"))
            try source.write(to: dir.appending(path: "plugin.js"))
        }
        let activate = #"{"jsonrpc":"2.0","id":0,"result":{}}"#
        let projects = ProjectList([Self.project("a")])
        let manager = PluginManager(
            directory: root, approvals: PluginApprovalStore(defaults: defaults),
            projects: { projects.projects }, actions: { _ in .inert })

        try install(PluginJSFixture.source([[.send(activate)]]))
        await manager.reload()
        let staleRow = try #require(manager.plugins.first)
        await manager.approve(staleRow)
        await manager.setEnabled(staleRow, false)

        try install(PluginJSFixture.source([[.send(activate), .send(activate)]]))
        await manager.reload()
        await manager.setEnabled(staleRow, true)

        #expect(manager.hostsByKey.isEmpty)
        await manager.shutdown()
    }

    /// A plugin that requires a code host runs only in projects with a fetch remote on that host.
    @MainActor
    @Test(arguments: [([.gitlab], false), ([.github], true), ([.gitlab, .github], true)] as [(Set<CodeHostKind>, Bool)])
    func aRequiringPluginRunsOnlyWhereARemoteIsOnItsHost(remotes: Set<CodeHostKind>, runs: Bool) async throws {
        let projects = ProjectList([Self.project("a")])
        let (manager, cleanup) = try await approvedManager(projects: projects, requires: .github, codeHosts: CodeHostProbe(remotes))
        defer { cleanup() }
        await manager.invalidateCodeHost(projectID: "a")
        #expect((manager.host(pluginID: "io.x.p", projectID: "a") != nil) == runs)
        await manager.shutdown()
    }

    /// A folder never meets a code host requirement, so it is not even probed.
    @MainActor
    @Test func aFolderProjectGetsNoRequiringHostAndNoProbe() async throws {
        var folder = Self.project("f")
        folder.kind = .folder
        let projects = ProjectList([Self.project("a"), folder])
        let probe = CodeHostProbe([.github])
        let (manager, cleanup) = try await approvedManager(projects: projects, requires: .github, codeHosts: probe)
        defer { cleanup() }
        await manager.invalidateCodeHost(projectID: "f")
        await manager.invalidateCodeHost(projectID: "a")
        #expect(manager.hostsByKey.keys.map(\.projectID) == ["a"])
        #expect(!probe.probed.contains("f"))
        await manager.shutdown()
    }

    /// No project gets only the plugins that ask for it: `requires.noProject` runs there alone, `noProject` there too.
    @MainActor
    @Test(arguments: [
        (#","requires":{"noProject":true}"#, [ProjectConfig.noProjectID]),
        (#","noProject":true"#, ["a", ProjectConfig.noProjectID, "f"]),
        (#","noProject":false"#, ["a", "f"]),
    ])
    func noProjectGetsOnlyThePluginsThatAskForIt(manifest: String, runsIn: [String]) async throws {
        var folder = Self.project("f")
        folder.kind = .folder
        var home = Self.project(ProjectConfig.noProjectID)
        home.kind = .folder
        let (manager, cleanup) = try await approvedManager(projects: ProjectList([Self.project("a"), folder, home]), noProject: manifest)
        defer { cleanup() }
        #expect(manager.hostsByKey.keys.map(\.projectID).sorted() == runsIn)
        await manager.shutdown()
    }

    /// After the remotes change, the host follows the new probe; a failed probe (nil) keeps the last known hosts.
    @MainActor
    @Test(arguments: [([], false), (nil, true)] as [(Set<CodeHostKind>?, Bool)])
    func reprobingAfterARemoteChangeFollowsTheResult(reprobed: Set<CodeHostKind>?, keepsRunning: Bool) async throws {
        let projects = ProjectList([Self.project("a")])
        let probe = CodeHostProbe([.github])
        let (manager, cleanup) = try await approvedManager(projects: projects, requires: .github, codeHosts: probe)
        defer { cleanup() }
        await manager.invalidateCodeHost(projectID: "a")
        let first = try #require(manager.host(pluginID: "io.x.p", projectID: "a"))
        probe.kinds = reprobed
        await manager.invalidateCodeHost(projectID: "a")
        #expect((manager.host(pluginID: "io.x.p", projectID: "a") === first) == keepsRunning)
        #expect((first.state == .active) == keepsRunning)
        await manager.shutdown()
    }

    /// A plugin without `requires` starts everywhere at once and never makes the manager run git.
    @MainActor
    @Test func aPluginWithoutRequirementsNeverProbes() async throws {
        let projects = ProjectList([Self.project("a")])
        let probe = CodeHostProbe([.gitlab])
        let (manager, cleanup) = try await approvedManager(projects: projects, api: 17, codeHosts: probe)
        defer { cleanup() }
        #expect(manager.host(pluginID: "io.x.p", projectID: "a")?.state == .active)
        await manager.invalidateCodeHost(projectID: "a")
        await manager.reconcile()
        #expect(manager.host(pluginID: "io.x.p", projectID: "a")?.state == .active)
        #expect(probe.probed.isEmpty)
        await manager.shutdown()
    }
}
