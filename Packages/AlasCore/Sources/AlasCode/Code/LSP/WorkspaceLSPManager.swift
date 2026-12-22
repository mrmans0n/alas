import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures

extension Notification.Name {
    /// Posted from `WorkspaceLSPManager` when a language server spawn was
    /// skipped because the resolved binary is blocked by Gatekeeper.
    /// userInfo: ["language": String, "realPath": String].
    public static let lspBlockedByGatekeeper = Notification.Name("lspBlockedByGatekeeper")
}

@MainActor
public protocol DocumentFormatter: AnyObject {
    func language(forFileExtension ext: String) -> String?
    func language(forPath path: String) -> String?
    func formatting(for fileURL: URL, languageId: String, options: LSPFormattingOptions) async -> [LSPTextEdit]?
    func didChange(worktreeRoot: URL, fileURL: URL, languageId: String, text: String, edits: [EditorTextEdit]?) async
}

extension DocumentFormatter {
    /// Reduces the path to its lookup key and defers to the extension-based
    /// requirement, so a conformance only has to implement one of the two.
    public func language(forPath path: String) -> String? {
        language(forFileExtension: LanguageServerRegistry.extensionKey(forPath: path))
    }
}

@Observable
@MainActor
public final class WorkspaceLSPManager: DocumentFormatter {
    /// Identifies a holder by the resolved spawn (root + command + args +
    /// env) rather than the LSP languageId. typescript-language-server
    /// requires per-extension language IDs (`typescript`, `typescriptreact`,
    /// `javascript`, `javascriptreact`), but they all point at the same
    /// binary and a single instance handles cross-file references and
    /// unsaved buffers across the whole project. Keying on the languageId
    /// would split them into 4 isolated servers and stale-out cross-file
    /// hover/diagnostics/definitions for unsaved edits. `env` is part of
    /// the identity because two configs that share root+command+args but
    /// pin different `PATH` / variables must still launch separate
    /// processes — a user override won't be silently merged onto the
    /// first match's environment.
    private struct Key: Hashable {
        /// A URI is only unique within an LSP host. Two remote hosts can both
        /// legitimately serve file:///srv/repo/main.swift.
        let host: String?
        let root: String
        let command: String
        let args: [String]
        let env: [String: String]

        public init(host: String?, root: String, command: String, args: [String], env: [String: String]) {
            self.host = host
            self.root = root
            self.command = command
            self.args = args
            self.env = env
        }
    }

    /// One holder per `(worktreeRoot, language)`. Inserted **before**
    /// awaiting `initialize()` so a concurrent `closeDocument` can find it
    /// and update state in flight.
    ///
    /// `refsByURI` tracks total open intent **per file**. Editor-owned refs
    /// and temporary read-only refs both keep the URI open on the server,
    /// while `temporaryRefsByURI` records the temporary subset so editor
    /// opens can replace temporary disk text and closes only release the
    /// ownership they actually hold. The codex scenario being: file A starts
    /// the server, file B opens during init (sees existing holder, registers
    /// its URI), file A closes during init. With aggregate ref counting the
    /// holder still has refCount=1 (B), so A's resumed open path would
    /// happily send `didOpen` for the already-closed A. With per-URI counts,
    /// A's resume sees `refsByURI[A]` is gone and skips `didOpen`, while B
    /// proceeds normally.
    ///
    /// `openedURIs` records URIs for which `didOpen` was actually delivered,
    /// so `closeDocument` only sends `didClose` when there's something
    /// matching to close on the server side.
    ///
    /// `ready` is a one-shot Task that returns `true` when initialize
    /// succeeded and `false` on failure; both open and close await it
    /// before sending notifications.
    private enum HolderLifeState { case starting, ready, dead }

    private struct Holder {
        let client: LSPClient
        let ready: Task<Bool, Never>
        let serverGeneration: UUID
        var refsByURI: [String: Int]
        var temporaryRefsByURI: [String: Int]
        var temporaryTextsByURI: [String: String]
        var openedURIs: Set<String>
        var versions: [String: Int]   // last didChange version per URI
        var pendingOpenText: [String: String]  // latest text supplied to a not-yet-sent didOpen
        var texts: [String: String]  // last text version sent to the server per URI
        // One holder can serve multiple LSP languageIds (typescript-language-server
        // serves typescript/typescriptreact/javascript/javascriptreact under a
        // single binary). Per-URI tracking lets `restartHolder` reopen each
        // file with the languageId it was originally opened under, instead
        // of forcing every file onto the languageId of the tab that
        // triggered the restart.
        var languagesByURI: [String: String]
        var lifeState: HolderLifeState

        public init(client: LSPClient, ready: Task<Bool, Never>, serverGeneration: UUID, refsByURI: [String: Int], temporaryRefsByURI: [String: Int], temporaryTextsByURI: [String: String], openedURIs: Set<String>, versions: [String: Int], pendingOpenText: [String: String], texts: [String: String], languagesByURI: [String: String], lifeState: HolderLifeState) {
            self.client = client
            self.ready = ready
            self.serverGeneration = serverGeneration
            self.refsByURI = refsByURI
            self.temporaryRefsByURI = temporaryRefsByURI
            self.temporaryTextsByURI = temporaryTextsByURI
            self.openedURIs = openedURIs
            self.versions = versions
            self.pendingOpenText = pendingOpenText
            self.texts = texts
            self.languagesByURI = languagesByURI
            self.lifeState = lifeState
        }
    }

    private enum DocumentOwnership {
        case editor
        case temporary
    }

    /// Coarse status of a document's serving holder. The resolver folds this
    /// into `EditorLSPStatus.loading` (.none and .loading), `.ready`, or
    /// `.problem(.dead)`.
    public enum DocumentStatus: Equatable, Sendable {
        case none
        case loading
        case ready
        case dead
    }

    private var holders: [Key: Holder] = [:]
    private var pendingOpenRefs: [Key: [String: Int]] = [:]
    private var pendingTemporaryOpenRefs: [Key: [String: Int]] = [:]

    /// One status per live server key. Kept across restarts and dead-client
    /// respawns; removed only with the holder in `removeHolder`.
    private var statuses: [Key: LSPServerStatus] = [:]
    @ObservationIgnored private var lifecycleTasks: [Key: Task<Void, Never>] = [:]

    public static let idleGrace: Duration = .seconds(120)
    /// Bumped on every registry replacement so lease owners rebuild.
    public private(set) var registryGeneration = 0
    /// Bumped when a runtime install or Gatekeeper fix invalidates the cached
    /// availability of a language, so lease owners retry servers that were
    /// unavailable. The registry itself did not change, so `registryGeneration`
    /// stays put.
    public private(set) var availabilityGeneration = 0
    @ObservationIgnored private var graceTasks: [Key: Task<Void, Never>] = [:]
    /// Live `LSPServerLease`s per server key (lease id to the language it was
    /// retained for), never holding an empty dictionary. Kept apart from
    /// `holders` so a release that lands while the holder is being replaced
    /// (restart, dead-client respawn) is never lost, and so leases stay
    /// attached to whichever holder currently serves the key. The language
    /// lets a restart respawn through an alias that is still enabled.
    @ObservationIgnored private var leaseIDsByKey: [Key: [UUID: String]] = [:]
    @ObservationIgnored private var xcodeConfigAttempts: Set<String> = []
    private let sleep: @Sendable (Duration) async throws -> Void

    /// Bumping counter that lets `@Observable` consumers (the status badge)
    /// re-run derivations when a holder transitions starting → ready → dead.
    /// Incremented under `@MainActor` so SwiftUI sees changes without a hop.
    public private(set) var stateTick: Int = 0

    private func bumpStateTick() { stateTick &+= 1 }

    private var registry: LanguageServerRegistry
    private let makeClient: (_ executable: URL, _ arguments: [String], _ environment: [String: String], _ language: String, _ rootURI: String, _ remoteHost: String?) -> LSPClient
    private let pythonEnvironment: (LSPServerStatus) -> PythonEnvironment?
    private let remoteLSPAvailable: (_ command: String, _ host: String, _ environment: [String: String]) async -> Bool

    /// Cached per-language availability so the status badge doesn't re-run
    /// `LanguageServerAvailability.status(for:)` on every SwiftUI breadcrumb
    /// re-render. Swift `sourcekit-lsp` can fall back to a bounded `xcrun
    /// --find` probe, so render-adjacent callers should still reuse the cached
    /// result. Cleared whenever the registry changes (the only thing that can
    /// change the answer).
    private let makeAvailability: () -> LanguageServerAvailability
    private var cachedAvailability: LanguageServerAvailability
    private var availabilityCache: [String: LanguageServerAvailability.Status] = [:]

    public init(
        registry: LanguageServerRegistry,
        pythonEnvironment: @escaping (LSPServerStatus) -> PythonEnvironment? = { _ in nil },
        makeAvailability: @escaping () -> LanguageServerAvailability = { LanguageServerAvailability() },
        remoteLSPAvailable: @escaping (_ command: String, _ host: String, _ environment: [String: String]) async -> Bool = { command, host, environment in
            await RemoteLSPLauncher.isAvailable(command: command, host: host, env: environment)
        },
        makeClient: @escaping (_ executable: URL, _ arguments: [String], _ environment: [String: String], _ language: String, _ rootURI: String, _ remoteHost: String?) -> LSPClient = { executable, arguments, environment, language, rootURI, remoteHost in
            let transport = LSPTransport(executable: executable, arguments: arguments, environment: environment)
            return LSPClient(
                transport: remoteHost.map { RemotePathLSPTransport(inner: transport, host: $0) } ?? transport,
                language: language,
                rootURI: rootURI
            )
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.registry = registry
        self.pythonEnvironment = pythonEnvironment
        self.makeAvailability = makeAvailability
        self.cachedAvailability = makeAvailability()
        self.remoteLSPAvailable = remoteLSPAvailable
        self.makeClient = makeClient
        self.sleep = sleep
    }

    public func updateRegistry(_ registry: LanguageServerRegistry) {
        self.registry = registry
        cachedAvailability = makeAvailability()
        availabilityCache.removeAll()
        registryGeneration &+= 1
    }

    /// Returns the cached availability status for `language`, falling back
    /// to a single `LanguageServerAvailability.status(for:)` probe and
    /// caching the result. Designed for hot-path callers like the status
    /// badge resolver.
    ///
    /// Missing Swift `sourcekit-lsp` is cached too: that resolution can still
    /// fall back to bounded `xcrun --find`, so negative results must not be
    /// re-probed from render-adjacent status badge paths. Other
    /// `.notInstalled` statuses continue to re-probe so manual installs outside
    /// Alas are picked up.
    /// Runtime installs explicitly invalidate the language below.
    /// `.blockedByGatekeeper` still re-probes because remediation can flip
    /// without changing the registry.
    public func availabilityStatus(forLanguage language: String) -> LanguageServerAvailability.Status? {
        if let cached = availabilityCache[language] { return cached }
        guard let entry = registry.allEntries().first(where: { $0.language == language }) else { return nil }
        let status = cachedAvailability.status(for: entry)
        if shouldCacheAvailabilityStatus(status, for: entry) {
            availabilityCache[language] = status
        }
        return status
    }

    private func shouldCacheAvailabilityStatus(
        _ status: LanguageServerAvailability.Status,
        for entry: LanguageServerConfig
    ) -> Bool {
        switch status {
        case .available, .disabled:
            return true
        case .notInstalled:
            return entry.language == "swift" && entry.command == "sourcekit-lsp"
        case .blockedByGatekeeper:
            return false
        }
    }

    public func invalidateAvailabilityCache(forLanguage language: String) {
        let languages = Set(RecommendedLanguageCatalog.aliasGroup(forLanguage: language))
        availabilityCache = availabilityCache.filter { !languages.contains($0.key) }
        availabilityGeneration &+= 1
    }

    /// Register an open editor tab for `(worktreeRoot, fileURL)`. Spawns
    /// the language server if needed and sends `didOpen` once
    /// initialization completes — unless `closeDocument` for the same
    /// `fileURL` arrived during initialization, in which case the open is
    /// abandoned without notifying the server. Returns the client (or nil
    /// when no server is configured, init failed, or the document was
    /// closed before init completed).
    @discardableResult
    public func openDocument(worktreeRoot: URL, fileURL: URL, languageId: String, text: String) async -> LSPClient? {
        await openDocument(worktreeRoot: worktreeRoot, fileURL: fileURL, languageId: languageId, text: text, ownership: .editor)
    }

    @discardableResult
    public func openTemporaryDocument(worktreeRoot: URL, fileURL: URL, languageId: String, text: String) async -> LSPClient? {
        await openDocument(worktreeRoot: worktreeRoot, fileURL: fileURL, languageId: languageId, text: text, ownership: .temporary)
    }

    @discardableResult
    private func openDocument(
        worktreeRoot: URL,
        fileURL: URL,
        languageId: String,
        text: String,
        ownership: DocumentOwnership
    ) async -> LSPClient? {
        guard let configured = registry.entry(forLanguage: languageId) else { return nil }
        let entry = xcodeRouted(configured, fileURL: fileURL, worktreeRoot: worktreeRoot)
        let target = await resolveKey(entry: entry, worktreeRoot: worktreeRoot, fileURL: fileURL)
        let key = target.key
        let uri = fileURL.lspURI
        let client: LSPClient
        let ready: Task<Bool, Never>
        let isFirstOpener: Bool
        let shouldReplaceTemporaryText: Bool
        switch await claimHolder(
            key: key,
            entry: entry,
            lspRoot: target.lspRoot,
            remoteHost: target.remoteHost,
            languageId: languageId,
            claim: .document(uri: uri, text: text, ownership: ownership)
        ) {
        case .claimed(let claimedClient, let claimedReady, let first, let replace):
            client = claimedClient
            ready = claimedReady
            isFirstOpener = first
            shouldReplaceTemporaryText = replace
        case .unavailable, .abandoned:
            return nil
        }

        let initOk = await ready.value
        if !initOk {
            // Init failed. The opener that spawned the client owns the
            // shutdown call to release the failed `Process`. Leave the
            // holder entry in place with `lifeState = .dead` so the badge
            // can show "problem" and offer "Restart" — removing the holder
            // here would make `documentStatus` report `.none`, indistinguishable
            // from "never opened". `restartHolder` is the proper cleanup path.
            if isFirstOpener {
                await client.shutdown()
            }
            return nil
        }

        // Did this specific file's last ref get dropped while we waited?
        guard let h = holders[key], h.client === client, (h.refsByURI[uri] ?? 0) > 0 else {
            // The file was closed during init (or another task replaced
            // the holder). If our spawned client is no longer the live
            // one, just walk away. If it is and the whole holder is
            // refless, shut it down once.
            if let cur = holders[key], cur.client === client, isUnreferenced(cur, key: key) {
                await detachAndShutdown(key, client: client)
            }
            return nil
        }

        // Send `didOpen` exactly once per URI. Mark the URI as opened
        // *before* sending so a close racing with the in-flight notification
        // sees the marker and balances with `didClose` rather than dropping
        // it. We pull `text` from `pendingOpenText` (updated synchronously
        // by every `openDocument` call before its await) so a later opener's
        // newer content wins even if an earlier opener's continuation
        // resumes first.
        if !h.openedURIs.contains(uri) {
            let openText: String
            if normalRefCount(forURI: uri, in: h) == 0,
               (h.temporaryRefsByURI[uri] ?? 0) > 0,
               let temporaryText = h.temporaryTextsByURI[uri] {
                openText = temporaryText
            } else {
                openText = h.pendingOpenText[uri] ?? text
            }
            if var holder = holders[key] {
                holder.openedURIs.insert(uri)
                holder.versions[uri] = 1
                holder.pendingOpenText.removeValue(forKey: uri)
                holder.texts[uri] = openText
                holder.languagesByURI[uri] = languageId
                holders[key] = holder
                bumpStateTick()
            }
            try? await client.didOpen(
                uri: uri,
                languageId: languageId,
                version: 1,
                text: openText
            )
        } else if shouldReplaceTemporaryText {
            if var holder = holders[key], holder.client === client, holder.openedURIs.contains(uri) {
                let nextVersion = (holder.versions[uri] ?? 1) + 1
                let previousText = holder.texts[uri]
                holder.versions[uri] = nextVersion
                holder.texts[uri] = text
                holder.languagesByURI[uri] = languageId
                holders[key] = holder
                try? await client.didChange(
                    uri: uri,
                    version: nextVersion,
                    text: text,
                    previousText: previousText
                )
            }
        }
        return client
    }

    /// In an Xcode project clangd has no compile flags. sourcekit-lsp gets them
    /// from the build server and serves C-family files itself, so they join
    /// the Swift server there. A customized C-family or Swift entry is left alone.
    private func xcodeRouted(_ entry: LanguageServerConfig, fileURL: URL, worktreeRoot: URL) -> LanguageServerConfig {
        guard RemoteHostRegistry.shared.host(forPath: worktreeRoot.path) == nil,
              let swift = xcodeAlternative(to: entry) else { return entry }
        let root = Self.resolveLSPRoot(fileURL: fileURL, worktreeRoot: worktreeRoot, markers: swift.rootMarkers)
        return XcodeBuildServer.setup(atRoot: root) == .notXcode ? entry : swift
    }

    /// The Swift entry a built-in C-family `entry` may be served by instead.
    private func xcodeAlternative(to entry: LanguageServerConfig) -> LanguageServerConfig? {
        guard XcodeBuildServer.cFamily.contains(entry.language), LanguageServerRegistry.builtIns.contains(entry),
              let swift = registry.entry(forLanguage: "swift"), swift.command == "sourcekit-lsp" else { return nil }
        return swift
    }

    /// Explains what an Xcode project still needs and, when xcode-build-server
    /// is installed, writes the missing `buildServer.json` in the background.
    private func prepareXcodeProject(key: Key, lspRoot: URL, status: LSPServerStatus, availability: LanguageServerAvailability) {
        let setup = XcodeBuildServer.setup(atRoot: lspRoot)
        let probe = LanguageServerConfig(
            language: "", extensions: [], command: XcodeBuildServer.command, args: [],
            env: [:], rootMarkers: [], enabled: true
        )
        let tool = setup == .needsConfig ? availability.resolvedCommand(for: probe) : nil
        // One attempt per root: a failed config must not restart the server in a loop.
        guard let tool, xcodeConfigAttempts.insert(key.root).inserted else {
            if tool == nil { status.note = XcodeBuildServer.note(for: setup, toolInstalled: false) }
            return
        }
        status.note = XcodeBuildServer.note(for: setup, toolInstalled: true)
        let environment = availability.launchEnvironment(for: probe)
        Task { [weak self] in
            guard await XcodeBuildServer.configure(root: lspRoot, executable: tool, environment: environment) else {
                status.note = XcodeBuildServer.failureNote
                return
            }
            // sourcekit-lsp reads buildServer.json only at launch. The restart
            // comes back through here and refreshes the note.
            guard let self, let existing = self.holders[key] else { return }
            // Let opens still waiting on the first initialize attach before
            // the restart: ending the client under them would make them return
            // nil for a document the restart then reopens.
            guard await existing.ready.value, let existing = self.holders[key] else { return }
            await self.restartHolder(key: key, existing: existing, language: existing.client.language)
        }
    }

    private enum HolderClaim {
        case document(uri: String, text: String, ownership: DocumentOwnership)
        /// No document: only ensures a live holder exists. The lease itself is
        /// recorded by id in `leaseIDsByKey`.
        case lease
    }

    private enum ClaimResult {
        case claimed(client: LSPClient, ready: Task<Bool, Never>, isFirstOpener: Bool, shouldReplaceTemporaryText: Bool)
        case unavailable(LSPServerUnavailableReason)
        /// A document claim whose pending ref a close consumed while availability was probed.
        case abandoned
    }

    /// `offMainLocalProbe` moves the local marker walk (a stat per ancestor)
    /// off the main actor. Leases pass it: panes retain servers from view
    /// tasks. Documents keep the synchronous walk so their suspension order,
    /// which the close/open race handling depends on, is unchanged.
    private func resolveKey(
        entry: LanguageServerConfig,
        worktreeRoot: URL,
        fileURL: URL,
        offMainLocalProbe: Bool = false
    ) async -> (key: Key, lspRoot: URL, remoteHost: String?) {
        let remoteHost = RemoteHostRegistry.shared.host(forPath: worktreeRoot.path)
        let lspRoot: URL
        if let remoteHost {
            lspRoot = await Self.resolveRemoteLSPRoot(fileURL: fileURL, worktreeRoot: worktreeRoot, markers: entry.rootMarkers, host: remoteHost)
        } else if offMainLocalProbe {
            let markers = entry.rootMarkers
            lspRoot = await Task.detached { Self.resolveLSPRoot(fileURL: fileURL, worktreeRoot: worktreeRoot, markers: markers) }.value
        } else {
            lspRoot = Self.resolveLSPRoot(fileURL: fileURL, worktreeRoot: worktreeRoot, markers: entry.rootMarkers)
        }
        let key = Key(host: remoteHost, root: lspRoot.path, command: entry.command, args: entry.args, env: entry.env)
        return (key, lspRoot, remoteHost)
    }

    /// Attaches `claim` to the live holder for `key`, spawning one when needed.
    /// Documents and leases share this path so they always land on the same server.
    private func claimHolder(
        key: Key,
        entry: LanguageServerConfig,
        lspRoot: URL,
        remoteHost: String?,
        languageId: String,
        claim: HolderClaim
    ) async -> ClaimResult {
        // A dead client would silently drop hover/diagnostics until every tab
        // closed. Drop it (identity-checked across the await) and respawn. The
        // status object is kept, and so are leases: they are tracked by id per
        // key, not on the holder.
        //
        // A lease must not do that to a dead holder that still has open
        // documents: the respawn would forget them, and no editor would reopen
        // on the new server. The lease attaches to the dead holder, whose
        // status keeps showing the crash, and the explicit restart reopens the
        // documents.
        if let existing = holders[key] {
            let dead = await existing.client.state == .dead
            if dead, let cur = holders[key], cur.client === existing.client, !Self.keepsDeadHolder(cur, for: claim) {
                holders.removeValue(forKey: key)
                bumpStateTick()
            }
        }
        if let existing = holders[key] {
            let replace = applyClaim(claim, key: key, to: existing)
            return .claimed(client: existing.client, ready: existing.ready, isFirstOpener: false, shouldReplaceTemporaryText: replace)
        }
        if case .document(let uri, _, let ownership) = claim {
            addPendingOpenRef(key: key, uri: uri, ownership: ownership)
        }
        let availability = makeAvailability()
        let unavailable: LSPServerUnavailableReason?
        if let remoteHost {
            unavailable = await remoteLSPAvailable(entry.command, remoteHost, entry.env) ? nil : .notInstalled
        } else {
            switch await availability.statusRemediatingGatekeeper(for: entry) {
            case .disabled:
                unavailable = .disabled
            case .notInstalled:
                unavailable = .notInstalled
            case .blockedByGatekeeper(let realPath):
                NotificationCenter.default.post(
                    name: .lspBlockedByGatekeeper,
                    object: nil,
                    userInfo: ["language": entry.language, "realPath": realPath]
                )
                unavailable = .blockedByGatekeeper
            case .available:
                unavailable = nil
            }
        }
        if case .document(let uri, _, let ownership) = claim {
            let stillWanted = consumePendingOpenRef(key: key, uri: uri, ownership: ownership)
            if let unavailable { return .unavailable(unavailable) }
            guard stillWanted else { return .abandoned }
        } else if let unavailable {
            return .unavailable(unavailable)
        }
        if let existing = holders[key] {
            let replace = applyClaim(claim, key: key, to: existing)
            return .claimed(client: existing.client, ready: existing.ready, isFirstOpener: false, shouldReplaceTemporaryText: replace)
        }
        let spawn = Self.resolveSpawn(
            command: entry.command,
            args: entry.args,
            env: entry.env,
            language: entry.language,
            availability: availability,
            remoteHost: remoteHost,
            rootPath: lspRoot.path
        )
        let newClient = makeClient(spawn.executable, spawn.arguments, spawn.environment, languageId, lspRoot.lspURI, remoteHost)
        let status = statuses[key] ?? LSPServerStatus(
            language: entry.language,
            command: entry.command,
            root: lspRoot.path,
            remoteHost: remoteHost
        )
        statuses[key] = status
        status.reset()
        if remoteHost == nil, entry.command == "sourcekit-lsp" {
            prepareXcodeProject(key: key, lspRoot: lspRoot, status: status, availability: availability)
        }
        subscribeLifecycle(of: newClient, key: key)
        let task = Task<Bool, Never> { [weak self] in
            await newClient.setConfigurationHandler { [weak self] scope, section in
                await self?.configurationValue(scope: scope, section: section, key: key) ?? .null
            }
            do {
                try await newClient.initialize()
                self?.didFinishInitialize(key: key, client: newClient, error: nil)
                return true
            } catch {
                self?.didFinishInitialize(key: key, client: newClient, error: error)
                return false
            }
        }
        holders[key] = Self.newHolder(client: newClient, ready: task, claim: claim)
        bumpStateTick()
        return .claimed(client: newClient, ready: task, isFirstOpener: true, shouldReplaceTemporaryText: false)
    }

    private static func keepsDeadHolder(_ holder: Holder, for claim: HolderClaim) -> Bool {
        guard case .lease = claim else { return false }
        return !holder.refsByURI.isEmpty
    }

    /// Adds `claim` to `existing` and cancels a pending idle shutdown. Returns
    /// whether an editor open must replace temporary diff text already sent.
    private func applyClaim(_ claim: HolderClaim, key: Key, to existing: Holder) -> Bool {
        cancelGraceShutdown(key)
        guard case .document(let uri, let text, let ownership) = claim else { return false }
        var shouldReplaceTemporaryText = false
        var refs = existing.refsByURI
        refs[uri, default: 0] += 1
        var temporaryRefs = existing.temporaryRefsByURI
        if ownership == .temporary {
            temporaryRefs[uri, default: 0] += 1
        } else if existing.openedURIs.contains(uri),
                  normalRefCount(forURI: uri, in: existing) == 0,
                  (existing.temporaryRefsByURI[uri] ?? 0) > 0 {
            shouldReplaceTemporaryText = true
        }
        // Record this open's text as the latest pending: if `didOpen` hasn't
        // been sent yet, whichever awaiter wakes first reads this value
        // rather than text captured by an earlier call.
        holders[key] = holderByUpdatingRefs(existing, uri: uri, text: text, refs: refs, temporaryRefs: temporaryRefs, ownership: ownership)
        return shouldReplaceTemporaryText
    }

    private static func newHolder(client: LSPClient, ready: Task<Bool, Never>, claim: HolderClaim) -> Holder {
        switch claim {
        case .document(let uri, let text, let ownership):
            return Holder(
                client: client,
                ready: ready,
                serverGeneration: UUID(),
                refsByURI: [uri: 1],
                temporaryRefsByURI: ownership == .temporary ? [uri: 1] : [:],
                temporaryTextsByURI: ownership == .temporary ? [uri: text] : [:],
                openedURIs: [],
                versions: [:],
                pendingOpenText: [uri: text],
                texts: [:],
                languagesByURI: [:],
                lifeState: .starting
            )
        case .lease:
            return Holder(
                client: client,
                ready: ready,
                serverGeneration: UUID(),
                refsByURI: [:],
                temporaryRefsByURI: [:],
                temporaryTextsByURI: [:],
                openedURIs: [],
                versions: [:],
                pendingOpenText: [:],
                texts: [:],
                languagesByURI: [:],
                lifeState: .starting
            )
        }
    }

    /// No open document and no live lease keep this holder's server wanted.
    private func isUnreferenced(_ holder: Holder, key: Key) -> Bool {
        holder.refsByURI.isEmpty && leaseIDsByKey[key] == nil
    }

    /// Removes the holder in the same synchronous step that found it
    /// unreferenced, then stops its server. A document or lease claimed while
    /// the shutdown is suspended spawns a fresh server instead of attaching to
    /// this dying one.
    private func detachAndShutdown(_ key: Key, client: LSPClient) async {
        removeHolder(key)
        await client.shutdown()
    }

    /// A freshly spawned server nobody is waiting on must not outlive a failed `initialize`.
    private func reapOnInitializeFailure(_ client: LSPClient, ready: Task<Bool, Never>) {
        Task { if !(await ready.value) { await client.shutdown() } }
    }

    /// Retires `holder` after it may have lost its last lease: a dead server
    /// goes at once, a live one waits out the idle grace.
    private func settleIfUnreferenced(_ holder: Holder, key: Key) {
        guard isUnreferenced(holder, key: key) else { return }
        if holder.lifeState == .dead {
            removeHolder(key)
            Task { await holder.client.shutdown() }
        } else {
            scheduleGraceShutdown(key: key, client: holder.client)
        }
    }

    private func cancelGraceShutdown(_ key: Key) {
        graceTasks.removeValue(forKey: key)?.cancel()
    }

    /// Apply new content for an open or pending document. If `didOpen` has
    /// already been delivered, sends `textDocument/didChange` with a fresh
    /// version. If the holder exists but the server is still initializing
    /// (so no `didOpen` has gone out yet), updates `pendingOpenText` so the
    /// delayed `didOpen` carries the latest content — otherwise we'd lose
    /// the reload and the server would analyze the stale tab-open snapshot.
    public func didChange(worktreeRoot: URL, fileURL: URL, languageId: String, text: String, edits: [EditorTextEdit]? = nil) async {
        let uri = fileURL.lspURI
        // Look up by URI instead of recomputing the key from the current
        // entry: if the user edited the registry (command/args/env) after
        // the file was opened, the original holder lives under the old key
        // and a recomputed lookup would miss it, leaking the server.
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot), var holder = holders[key] else { return }
        if !holder.openedURIs.contains(uri) {
            // Server still in `initialize()`. Update the pending text so the
            // suspended `openDocument` reads the new value when it resumes.
            guard (holder.refsByURI[uri] ?? 0) > 0 else { return }
            holder.pendingOpenText[uri] = text
            holders[key] = holder
            return
        }
        let initOk = await holder.ready.value
        guard initOk else { return }
        guard var cur = holders[key], cur.openedURIs.contains(uri) else { return }
        let nextVersion = (cur.versions[uri] ?? 1) + 1
        let previousText = cur.texts[uri]
        cur.versions[uri] = nextVersion
        cur.texts[uri] = text
        holders[key] = cur
        try? await cur.client.didChange(uri: uri, version: nextVersion, text: text, previousText: previousText, edits: edits)
    }

    public func closeDocument(worktreeRoot: URL, fileURL: URL, languageId: String) async {
        await closeDocument(worktreeRoot: worktreeRoot, fileURL: fileURL, languageId: languageId, ownership: .editor)
    }

    public func closeTemporaryDocument(worktreeRoot: URL, fileURL: URL, languageId: String) async {
        await closeDocument(worktreeRoot: worktreeRoot, fileURL: fileURL, languageId: languageId, ownership: .temporary)
    }

    private func closeDocument(
        worktreeRoot: URL,
        fileURL: URL,
        languageId: String,
        ownership: DocumentOwnership
    ) async {
        let uri = fileURL.lspURI
        // See `didChange` — find the holder by URI so registry edits made
        // after the open don't strand the original server.
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot), var holder = holders[key], (holder.refsByURI[uri] ?? 0) > 0 else {
            _ = consumePendingOpenRef(forURI: uri, withinWorktreeRoot: worktreeRoot, ownership: ownership)
            return
        }
        var refs = holder.refsByURI
        var temporaryRefs = holder.temporaryRefsByURI
        switch ownership {
        case .editor:
            guard normalRefCount(forURI: uri, in: holder) > 0 else {
                _ = consumePendingOpenRef(forURI: uri, withinWorktreeRoot: worktreeRoot, ownership: ownership)
                return
            }
        case .temporary:
            guard (temporaryRefs[uri] ?? 0) > 0 else {
                _ = consumePendingOpenRef(forURI: uri, withinWorktreeRoot: worktreeRoot, ownership: ownership)
                return
            }
            let newTemporaryRef = (temporaryRefs[uri] ?? 0) - 1
            if newTemporaryRef <= 0 {
                temporaryRefs.removeValue(forKey: uri)
            } else {
                temporaryRefs[uri] = newTemporaryRef
            }
        }
        let newRef = (refs[uri] ?? 0) - 1
        if newRef <= 0 {
            refs.removeValue(forKey: uri)
        } else {
            refs[uri] = newRef
        }
        holder.refsByURI = refs
        holder.temporaryRefsByURI = temporaryRefs
        holders[key] = holder
        if ownership == .editor {
            restorePendingTemporaryTextIfNeeded(key: key, holder: holder, uri: uri)
        }

        // If the holder never reached `.ready` (init failed), it lingers
        // in the dict so the badge can show `.problem(.dead)` and offer
        // restart. Once the last user-intent ref is released, sweep the
        // dead entry — otherwise repeated open-then-close attempts on a
        // misconfigured server would accumulate stale holders.
        if holder.lifeState == .dead, isUnreferenced(holder, key: key) {
            removeHolder(key)
            return
        }

        let initOk = await holder.ready.value
        guard let cur = holders[key] else { return }
        if !initOk { return }

        // Other tabs still need this file open — nothing to send.
        if (cur.refsByURI[uri] ?? 0) > 0 {
            if ownership == .editor {
                await restoreTemporaryTextIfNeeded(key: key, holder: cur, uri: uri, languageId: languageId)
            }
            return
        }

        // File is fully closed. Send `didClose` if the matching `didOpen`
        // was actually delivered; otherwise the server has nothing to forget.
        if cur.openedURIs.contains(uri) {
            try? await cur.client.didClose(uri: uri)
            if var c = holders[key] {
                c.openedURIs.remove(uri)
                c.versions.removeValue(forKey: uri)
                c.pendingOpenText.removeValue(forKey: uri)
                c.texts.removeValue(forKey: uri)
                c.languagesByURI.removeValue(forKey: uri)
                c.temporaryRefsByURI.removeValue(forKey: uri)
                c.temporaryTextsByURI.removeValue(forKey: uri)
                holders[key] = c
            }
        }

        // Shut down the server if no files remain on it.
        if let c = holders[key], isUnreferenced(c, key: key) {
            await detachAndShutdown(key, client: c.client)
        }
    }

    private func restorePendingTemporaryTextIfNeeded(
        key: Key,
        holder: Holder,
        uri: String
    ) {
        guard !holder.openedURIs.contains(uri),
              normalRefCount(forURI: uri, in: holder) == 0,
              (holder.temporaryRefsByURI[uri] ?? 0) > 0,
              let temporaryText = holder.temporaryTextsByURI[uri]
        else {
            return
        }
        guard var current = holders[key],
              current.client === holder.client,
              !current.openedURIs.contains(uri),
              normalRefCount(forURI: uri, in: current) == 0,
              (current.temporaryRefsByURI[uri] ?? 0) > 0
        else {
            return
        }
        current.pendingOpenText[uri] = temporaryText
        holders[key] = current
    }

    private func restoreTemporaryTextIfNeeded(
        key: Key,
        holder: Holder,
        uri: String,
        languageId: String
    ) async {
        guard holder.openedURIs.contains(uri),
              normalRefCount(forURI: uri, in: holder) == 0,
              (holder.temporaryRefsByURI[uri] ?? 0) > 0,
              let temporaryText = holder.temporaryTextsByURI[uri],
              holder.texts[uri] != temporaryText
        else {
            return
        }
        guard var current = holders[key],
              current.client === holder.client,
              current.openedURIs.contains(uri),
              normalRefCount(forURI: uri, in: current) == 0,
              (current.temporaryRefsByURI[uri] ?? 0) > 0
        else {
            return
        }

        let nextVersion = (current.versions[uri] ?? 1) + 1
        let previousText = current.texts[uri]
        current.versions[uri] = nextVersion
        current.texts[uri] = temporaryText
        current.languagesByURI[uri] = languageId
        holders[key] = current
        try? await current.client.didChange(
            uri: uri,
            version: nextVersion,
            text: temporaryText,
            previousText: previousText
        )
    }

    /// Fire-and-forget `textDocument/didSave`. Skipped if the document was
    /// never opened on the server (init still in flight, or a different
    /// holder is in play). Mirrors `didChange`'s readiness semantics.
    public func didSave(worktreeRoot: URL, fileURL: URL, languageId: String) async {
        let uri = fileURL.lspURI
        // See `didChange` — find the holder by URI so registry edits made
        // after the open still hit the original server.
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot), let holder = holders[key], holder.openedURIs.contains(uri) else { return }
        let initOk = await holder.ready.value
        guard initOk, let cur = holders[key], cur.openedURIs.contains(uri) else { return }
        try? await cur.client.didSave(uri: uri)
    }

    /// Request `textDocument/formatting` for `fileURL` if a live client is
    /// available and the server advertises formatting support. Returns `nil`
    /// when no client exists, the server doesn't support formatting, or the
    /// request fails. Errors are swallowed so callers can fall back to plain
    /// save.
    public func formatting(for fileURL: URL, languageId: String, options: LSPFormattingOptions) async -> [LSPTextEdit]? {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri), let holder = holders[key], holder.openedURIs.contains(uri) else { return nil }
        let initOk = await holder.ready.value
        guard initOk, let cur = holders[key], cur.openedURIs.contains(uri) else { return nil }
        let supportsFormatting = await cur.client.supportsDocumentFormatting
        guard supportsFormatting else { return nil }
        do {
            let edits = try await cur.client.formatting(uri: uri, options: options)
            return edits
        } catch {
            return nil
        }
    }

    /// Polls until the live client for `(fileURL, language)` is available
    /// (i.e. the buffer's `openDocument` task has completed and a holder
    /// exists), then returns it. Returns `nil` if no client appears within
    /// `timeout` seconds or the task is cancelled.
    public func clientWhenReady(forFile fileURL: URL, worktreeRoot: URL, language: String, timeout: TimeInterval = 30) async -> LSPClient? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let c = openedClient(forFile: fileURL, worktreeRoot: worktreeRoot, language: language) { return c }
            try? await Task.sleep(nanoseconds: 50_000_000) // 50 ms
            if Task.isCancelled { return nil }
        }
        return nil
    }

    /// Returns the live client serving `fileURL` for `language`, if any.
    /// Resolves the LSP root via the configured `rootMarkers` so a nested
    /// package's client is found correctly even when the caller only knows
    /// the worktree root.
    public func client(forFile fileURL: URL, worktreeRoot: URL, language: String) -> LSPClient? {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot),
              let holder = holders[key],
              holder.lifeState != .dead else { return nil }
        return holder.client
    }

    /// Coarse holder lifecycle for the file's serving holder, suitable for
    /// the editor status badge. Collapses "no holder yet" and "holder still
    /// initializing" into `.loading` because the user-visible reading is
    /// identical.
    public func documentStatus(forFile fileURL: URL, worktreeRoot: URL) -> DocumentStatus {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot),
              let holder = holders[key] else {
            return .none
        }
        switch holder.lifeState {
        case .starting: return .loading
        case .ready:
            return holder.openedURIs.contains(uri) ? .ready : .loading
        case .dead: return .dead
        }
    }

    /// Live status of the server serving `fileURL`, found through the holder
    /// that tracks the file. Never probes the remote host.
    public func serverStatus(forFile fileURL: URL, worktreeRoot: URL) -> LSPServerStatus? {
        guard let key = holderKey(forURI: fileURL.lspURI, withinWorktreeRoot: worktreeRoot) else { return nil }
        return statuses[key]
    }

    private func subscribeLifecycle(of client: LSPClient, key: Key) {
        lifecycleTasks[key]?.cancel()
        let events = client.lifecycleEvents
        lifecycleTasks[key] = Task { [weak self] in
            for await event in events {
                self?.handleLifecycle(event, key: key, client: client)
            }
        }
    }

    private func handleLifecycle(_ event: LSPClient.LifecycleEvent, key: Key, client: LSPClient) {
        guard var holder = holders[key], holder.client === client, let status = statuses[key] else { return }
        switch event {
        case .progress(let tasks):
            status.applyProgress(tasks)
        case .exited(let detail):
            holder.lifeState = .dead
            holders[key] = holder
            status.recordExit(detail)
            bumpStateTick()
        }
    }

    private func didFinishInitialize(key: Key, client: LSPClient, error: (any Error)?) {
        guard var holder = holders[key], holder.client === client else { return }
        let status = statuses[key]
        if let error {
            holder.lifeState = .dead
            var exitExpected = false
            if case LSPError.transportClosed = error { exitExpected = true }
            status?.recordInitializeFailure(String(describing: error), exitExpected: exitExpected)
        } else {
            status?.markInitialized()
            if case .crashed? = status?.phase {
                // The process exited between the initialize reply and this hop.
                holder.lifeState = .dead
            } else {
                holder.lifeState = .ready
            }
        }
        holders[key] = holder
        bumpStateTick()
    }

    private func removeHolder(_ key: Key) {
        holders.removeValue(forKey: key)
        statuses.removeValue(forKey: key)
        lifecycleTasks.removeValue(forKey: key)?.cancel()
        graceTasks.removeValue(forKey: key)?.cancel()
        bumpStateTick()
    }

    /// Read-only access to the active registry for derivation by views.
    public var activeRegistry: LanguageServerRegistry { registry }

    /// Number of open file URIs currently served by the holder serving
    /// `fileURL`. Used by the badge to warn when restarting would affect
    /// multiple tabs. Looks up the holder via the file URI (not the
    /// worktree root) so nested-package holders are matched correctly —
    /// pre-resolving the LSP root from `worktreeRoot` would miss them.
    public func openFilesUsing(forFile fileURL: URL, worktreeRoot: URL) -> Int {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot) else { return 0 }
        return holders[key]?.openedURIs.count ?? 0
    }

    /// Returns the client only after the specific file has completed the
    /// initialize + didOpen path. Request/notification features should use
    /// this instead of `client(forFile:)` so they never talk to a server that
    /// is still starting or has not seen the document yet.
    public func openedClient(forFile fileURL: URL, worktreeRoot: URL, language: String) -> LSPClient? {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot),
              let holder = holders[key],
              holder.openedURIs.contains(uri) else {
            return nil
        }
        return holder.client
    }

    /// Captures the server-owned ordering token for a position request only
    /// after this document's didOpen/didChange sequence has been acknowledged.
    /// The caller is responsible for flushing its debounced editor edits before
    /// calling this method.
    public func requestContext(
        forFile fileURL: URL,
        worktreeRoot: URL,
        worktreeID: String,
        range: LSPRange
    ) async -> EditorRequestContext? {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot),
              let holder = holders[key],
              holder.openedURIs.contains(uri) else {
            return nil
        }
        let ready = await holder.ready.value
        guard ready,
              let current = holders[key],
              current.client === holder.client,
              current.serverGeneration == holder.serverGeneration,
              current.openedURIs.contains(uri),
              let version = current.versions[uri] else {
            return nil
        }
        return EditorRequestContext(
            document: EditorDocumentID(host: key.host, worktreeID: worktreeID, uri: uri),
            version: version,
            serverGeneration: current.serverGeneration,
            range: range
        )
    }

    public func isCurrent(_ context: EditorRequestContext) -> Bool {
        holders.contains { key, holder in
            key.host == context.document.host
                && holder.openedURIs.contains(context.document.uri)
                && holder.serverGeneration == context.serverGeneration
                && holder.versions[context.document.uri] == context.version
        }
    }

    /// Indentation uses the same document-derived options as explicit formatting.
    /// Unknown sections and scopes never borrow configuration from another holder.
    private func configurationValue(scope: String?, section: String?, key: Key) -> LSPJSONValue {
        guard let scope else { return .null }
        switch section {
        case "python":
            // Pyright scopes this section to its workspace folder, not to a document.
            guard let status = statuses[key],
                  URL(string: scope).flatMap({ $0.isFileURL ? $0.path : nil }) == status.workspacePath,
                  let environment = pythonEnvironment(status) else { return .null }
            return environment.configuration
        case "editor":
            return documentOptions(scope: scope, key: key).map {
                .object(["tabSize": .number(String($0.tabSize)), "insertSpaces": .bool($0.insertSpaces)])
            } ?? .null
        case "editor.tabSize":
            return documentOptions(scope: scope, key: key).map { .number(String($0.tabSize)) } ?? .null
        case "editor.insertSpaces":
            return documentOptions(scope: scope, key: key).map { .bool($0.insertSpaces) } ?? .null
        default:
            return .null
        }
    }

    private func documentOptions(scope: String, key: Key) -> LSPFormattingOptions? {
        guard let holder = holders[key], holder.openedURIs.contains(scope), let text = holder.texts[scope] else { return nil }
        return .inferred(from: text)
    }

    public func workspaceEditVersion(for document: EditorDocumentID, worktreeRoot: URL) -> Int? {
        guard let key = holderKey(forURI: document.uri, withinWorktreeRoot: worktreeRoot), key.host == document.host,
              let holder = holders[key], holder.openedURIs.contains(document.uri) else { return nil }
        return holder.versions[document.uri]
    }

    /// Returns `nil` when the file is not currently open on an LSP server.
    /// Returns `false` when it is open but the served text does not contain
    /// `text` at `line`.
    public func openedDocumentLineMatches(
        forFile fileURL: URL,
        worktreeRoot: URL,
        line: Int,
        text: String
    ) -> Bool? {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot),
              let holder = holders[key],
              holder.openedURIs.contains(uri) else {
            return nil
        }
        guard line >= 0, let servedText = holder.texts[uri] else { return false }
        let lines = servedText.split(separator: "\n", omittingEmptySubsequences: false)
        guard line < lines.count else { return false }
        return String(lines[line]) == text
    }

    /// Keeps the server for `fileURL` running without opening the file. Returns
    /// as soon as the server is claimed so the caller can show it starting.
    public func retainServer(worktreeRoot: URL, fileURL: URL, languageId: String) async -> LSPServerRetainResult {
        guard let configured = registry.allEntries().first(where: { $0.language == languageId }), configured.enabled else {
            return .unavailable(language: languageId, reason: .disabled)
        }
        let entry = xcodeRouted(configured, fileURL: fileURL, worktreeRoot: worktreeRoot)
        let target = await resolveKey(entry: entry, worktreeRoot: worktreeRoot, fileURL: fileURL, offMainLocalProbe: true)
        let key = target.key
        // Record the lease before claiming so no teardown can see the holder
        // as unreferenced while the claim is suspended. Nothing can release
        // this id until the lease object exists below.
        let id = UUID()
        leaseIDsByKey[key, default: [:]][id] = languageId
        switch await claimHolder(key: key, entry: entry, lspRoot: target.lspRoot, remoteHost: target.remoteHost, languageId: languageId, claim: .lease) {
        case .claimed(let client, let ready, let isFirstOpener, _):
            if isFirstOpener { reapOnInitializeFailure(client, ready: ready) }
            guard let status = statuses[key] else {
                preconditionFailure("a claimed holder always has a status")
            }
            return .serving(LSPServerLease(status: status) { [weak self] in self?.releaseLease(key: key, id: id) })
        case .unavailable(let reason):
            releaseLease(key: key, id: id)
            return .unavailable(language: entry.language, reason: reason)
        case .abandoned:
            preconditionFailure("lease claims are never abandoned")
        }
    }

    /// Servers that pull settings through workspace/configuration re-read them after this notification.
    public func configurationDidChange(language: String) async {
        for (key, status) in statuses where status.language == language {
            guard let holder = holders[key], await holder.ready.value else { continue }
            try? await holder.client.didChangeConfiguration()
        }
    }

    /// Restarts the server `status` describes, keeping its documents, leases,
    /// and the status object itself.
    public func restart(status: LSPServerStatus) async {
        guard let key = statuses.first(where: { $0.value === status })?.key,
              let existing = holders[key] else { return }
        await restartHolder(key: key, existing: existing, language: existing.client.language)
    }

    private func releaseLease(key: Key, id: UUID) {
        // Forget the lease before looking for its holder: the holder is absent
        // mid-restart and mid-respawn, and the release must still count.
        guard leaseIDsByKey[key]?.removeValue(forKey: id) != nil else { return }
        if leaseIDsByKey[key]?.isEmpty == true { leaseIDsByKey.removeValue(forKey: key) }
        guard let holder = holders[key] else { return }
        settleIfUnreferenced(holder, key: key)
    }

    /// Keeps an unreferenced server alive for `idleGrace` so switching tabs
    /// does not force a re-index.
    private func scheduleGraceShutdown(key: Key, client: LSPClient) {
        cancelGraceShutdown(key)
        let sleep = self.sleep
        graceTasks[key] = Task { [weak self] in
            do { try await sleep(Self.idleGrace) } catch { return }
            guard let self, !Task.isCancelled,
                  let cur = self.holders[key], cur.client === client, self.isUnreferenced(cur, key: key)
            else { return }
            self.graceTasks[key] = nil
            await self.detachAndShutdown(key, client: client)
        }
    }

    /// Tear down the holder currently serving `fileURL` under `worktreeRoot`
    /// and re-open every URI it had open. Holder-scoped (not tab-scoped) so
    /// all tabs sharing the holder benefit from one restart — which matches
    /// the user intuition "restart the Swift server".
    ///
    /// Looks the holder up via `holderKey(forURI:withinWorktreeRoot:)` so a
    /// nested-package holder keyed under a sub-directory of `worktreeRoot`
    /// is found correctly — pre-resolving the LSP root from `worktreeRoot`
    /// would miss nested-package holders.
    ///
    /// No-op when no matching holder exists.
    public func restartHolder(forFile fileURL: URL, worktreeRoot: URL, languageId: String) async {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot),
              let existing = holders[key] else { return }
        await restartHolder(key: key, existing: existing, language: languageId)
    }

    /// Tear down the holder serving `language` under `rootURL` and re-open
    /// every URI it had open. `rootURL` must be the LSP root the holder is
    /// keyed under; for nested packages, prefer `restartHolder(forFile:worktreeRoot:languageId:)`
    /// which resolves the key via the file URI.
    ///
    /// No-op when no matching holder exists.
    public func restartHolder(forLanguage language: String, rootURL: URL) async {
        guard let entry = registry.entry(forLanguage: language) else { return }
        let lspRoot = Self.resolveLSPRoot(fileURL: rootURL, worktreeRoot: rootURL, markers: entry.rootMarkers)
        let key = Key(
            host: RemoteHostRegistry.shared.host(forPath: rootURL.path),
            root: lspRoot.path,
            command: entry.command,
            args: entry.args,
            env: entry.env
        )
        guard let existing = holders[key] else { return }
        await restartHolder(key: key, existing: existing, language: language)
    }

    private func restartHolder(key: Key, existing: Holder, language: String) async {
        // Mark the holder dead synchronously so concurrent `openDocument`
        // calls see a dying holder rather than bumping refs on the one we're
        // about to shut down. The stable status goes back to `.starting` in
        // the same step: the shutdown below can take seconds, and an
        // Alas-initiated restart must not read as a crash while it runs.
        if var h = holders[key], h.client === existing.client {
            h.lifeState = .dead
            holders[key] = h
            statuses[key]?.reset()
            bumpStateTick()
        }

        await existing.client.shutdown()

        // Reopen state is sampled AFTER shutdown completes. This @MainActor
        // method is reentrant across the await, so other open/close calls
        // can have mutated `refsByURI`, `texts`, `languagesByURI`, etc. We
        // want to base the reopen on the latest snapshot — otherwise a tab
        // closed during the shutdown await would still get its document
        // reopened, and a tab opened during the await would get dropped.
        //
        // Refcount multiplicity is preserved: a URI held by two tabs has
        // refsByURI[uri] = 2, and `openDocument` increments refs by 1 per
        // call. We call `openDocument` once per reference so the post-
        // restart holder ends with the same refcount.
        //
        // Per-URI languageId is honored on shared servers
        // (typescript-language-server serves typescript / typescriptreact /
        // javascript / javascriptreact under one binary).
        let refsToReopen: [String: Int]
        let temporaryRefsToReopen: [String: Int]
        let temporaryTextsToReopen: [String: String]
        let textsByURI: [String: String]
        let languagesByURI: [String: String]
        if let cur = holders[key], cur.client === existing.client {
            refsToReopen = cur.refsByURI
            temporaryRefsToReopen = cur.temporaryRefsByURI
            temporaryTextsToReopen = cur.temporaryTextsByURI
            textsByURI = cur.texts.merging(cur.pendingOpenText) { current, _ in current }
            languagesByURI = cur.languagesByURI
            holders.removeValue(forKey: key)
            bumpStateTick()
        } else {
            // The holder was already replaced (e.g. by the dead-client
            // detection path in a concurrent `openDocument`). Nothing for
            // us to reopen — the live holder owns its own state.
            return
        }

        let reopenRoot = URL(fileURLWithPath: key.root)
        for (uri, refCount) in refsToReopen {
            guard refCount > 0, let fileURL = URL(string: uri) else { continue }
            let text = textsByURI[uri] ?? ""
            let reopenLanguage = languagesByURI[uri] ?? language
            let temporaryRefCount = temporaryRefsToReopen[uri] ?? 0
            let editorRefCount = max(refCount - temporaryRefCount, 0)
            for _ in 0 ..< editorRefCount {
                _ = await openDocument(worktreeRoot: reopenRoot, fileURL: fileURL, languageId: reopenLanguage, text: text)
            }
            let temporaryText = temporaryTextsToReopen[uri] ?? text
            for _ in 0 ..< temporaryRefCount {
                _ = await openTemporaryDocument(worktreeRoot: reopenRoot, fileURL: fileURL, languageId: reopenLanguage, text: temporaryText)
            }
        }

        // Leases outlive the holder they were taken against. Reopened documents
        // respawn a holder when there are any; a lease-only server needs its
        // own. Only claim when none exists: `claimHolder` would discard a dead
        // holder, and with it the documents just reopened onto it.
        if holders[key] == nil, let entry = leaseRespawnEntry(for: key) {
            if case .claimed(let client, let ready, true, _) = await claimHolder(key: key, entry: entry, lspRoot: reopenRoot, remoteHost: key.host, languageId: entry.language, claim: .lease) {
                reapOnInitializeFailure(client, ready: ready)
            }
            // The last lease may have been released while the replacement spawned.
            if let holder = holders[key] { settleIfUnreferenced(holder, key: key) }
        }

        if holders[key] == nil {
            statuses.removeValue(forKey: key)
            lifecycleTasks.removeValue(forKey: key)?.cancel()
        }
    }

    /// The enabled entry a leased server respawns through. Languages that
    /// share one server (typescript and javascript) share a key, so the
    /// language a restart was started for may have been disabled while another
    /// leased alias is still enabled. Prefers the leases' own languages, then
    /// any enabled entry that spawns the same command.
    private func leaseRespawnEntry(for key: Key) -> LanguageServerConfig? {
        guard let leases = leaseIDsByKey[key] else { return nil }
        let leasedLanguages = Set(leases.values)
        let sameServer = registry.allEntries().filter {
            $0.enabled && $0.command == key.command && $0.args == key.args && $0.env == key.env
        }
        return sameServer.first { leasedLanguages.contains($0.language) } ?? sameServer.first
    }

    /// True when `fileURL` has already been delivered to a live (non-dead)
    /// server via `didOpen`. Lets a re-open path (e.g. after the install
    /// nudge succeeds) skip the call entirely instead of reusing
    /// `openDocument`, which unconditionally bumps `refsByURI` for an
    /// existing holder and would unbalance the eventual `didClose`.
    public func isDocumentOpen(fileURL: URL, worktreeRoot: URL) -> Bool {
        let uri = fileURL.lspURI
        guard let key = holderKey(forURI: uri, withinWorktreeRoot: worktreeRoot),
              let holder = holders[key] else { return false }
        return holder.openedURIs.contains(uri) && normalRefCount(forURI: uri, in: holder) > 0
    }

    /// Locates the holder currently tracking `uri` (regardless of which
    /// registry entry version was used to spawn it). Used by close,
    /// didChange, didSave, and `client(forFile:)` so a registry edit
    /// after an open doesn't leak the original server.
    private func holderKey(forURI uri: String) -> Key? {
        for (key, holder) in holders where holder.refsByURI[uri] != nil {
            return key
        }
        return nil
    }

    private func pendingOpenRefs(for ownership: DocumentOwnership) -> [Key: [String: Int]] {
        switch ownership {
        case .editor: return pendingOpenRefs
        case .temporary: return pendingTemporaryOpenRefs
        }
    }

    private func setPendingOpenRefs(_ refs: [Key: [String: Int]], for ownership: DocumentOwnership) {
        switch ownership {
        case .editor: pendingOpenRefs = refs
        case .temporary: pendingTemporaryOpenRefs = refs
        }
    }

    private func addPendingOpenRef(key: Key, uri: String, ownership: DocumentOwnership) {
        var pending = pendingOpenRefs(for: ownership)
        var refs = pending[key] ?? [:]
        refs[uri, default: 0] += 1
        pending[key] = refs
        setPendingOpenRefs(pending, for: ownership)
    }

    private func consumePendingOpenRef(key: Key, uri: String, ownership: DocumentOwnership) -> Bool {
        var pending = pendingOpenRefs(for: ownership)
        guard var refs = pending[key], let count = refs[uri], count > 0 else { return false }
        if count == 1 {
            refs.removeValue(forKey: uri)
        } else {
            refs[uri] = count - 1
        }
        if refs.isEmpty {
            pending.removeValue(forKey: key)
        } else {
            pending[key] = refs
        }
        setPendingOpenRefs(pending, for: ownership)
        return true
    }

    private func consumePendingOpenRef(
        forURI uri: String,
        withinWorktreeRoot worktreeRoot: URL,
        ownership: DocumentOwnership
    ) -> Bool {
        let rootPath = worktreeRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let pending = pendingOpenRefs(for: ownership)
        for key in pending.keys where pending[key]?[uri] != nil {
            if key.root == rootPath || key.root.hasPrefix(rootPrefix) {
                return consumePendingOpenRef(key: key, uri: uri, ownership: ownership)
            }
        }
        return false
    }

    private func holderByUpdatingRefs(
        _ holder: Holder,
        uri: String,
        text: String,
        refs: [String: Int],
        temporaryRefs: [String: Int],
        ownership: DocumentOwnership
    ) -> Holder {
        var pending = holder.pendingOpenText
        var temporaryTexts = holder.temporaryTextsByURI
        if !holder.openedURIs.contains(uri) {
            switch ownership {
            case .editor:
                pending[uri] = text
            case .temporary:
                temporaryTexts[uri] = text
                if normalRefCount(forURI: uri, in: holder) == 0 {
                    pending[uri] = text
                }
            }
        } else if ownership == .temporary {
            temporaryTexts[uri] = text
        }
        return Holder(
            client: holder.client,
            ready: holder.ready,
            serverGeneration: holder.serverGeneration,
            refsByURI: refs,
            temporaryRefsByURI: temporaryRefs,
            temporaryTextsByURI: temporaryTexts,
            openedURIs: holder.openedURIs,
            versions: holder.versions,
            pendingOpenText: pending,
            texts: holder.texts,
            languagesByURI: holder.languagesByURI,
            lifeState: holder.lifeState
        )
    }

    private func normalRefCount(forURI uri: String, in holder: Holder) -> Int {
        max((holder.refsByURI[uri] ?? 0) - (holder.temporaryRefsByURI[uri] ?? 0), 0)
    }

    /// Worktree-scoped variant: returns a holder for `uri` only if its
    /// `Key.root` falls inside `worktreeRoot`. Used as the last fallback in
    /// external open/close so a tab in worktree B never matches a holder in
    /// worktree A that happens to serve the same SDK file.
    private func holderKey(forURI uri: String, withinWorktreeRoot worktreeRoot: URL) -> Key? {
        let rootPath = worktreeRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let host = RemoteHostRegistry.shared.host(forPath: rootPath)
        for (key, holder) in holders where holder.refsByURI[uri] != nil {
            if key.host == host, (key.root == rootPath || key.root.hasPrefix(rootPrefix)) {
                return key
            }
        }
        return nil
    }

    /// Find an existing holder serving any file inside `worktreeRoot` for
    /// `language`. Used by external-document open/close where we don't have
    /// an in-worktree file URI on hand but know the originating worktree.
    ///
    /// Unlike the old `holderKey(forWorktreeRoot:language:)` helper, this
    /// scans existing holders instead of recomputing the key from scratch.
    /// That matters for workspaces with nested packages: the running holder
    /// was keyed against the nested package directory, not the worktree root,
    /// so a recomputed lookup would miss it.
    private func holderKeyForExternal(worktreeRoot: URL, language: String) -> Key? {
        guard let entry = registry.entry(forLanguage: language) else { return nil }
        let worktreePath = worktreeRoot.path
        let pathPrefix = worktreePath.hasSuffix("/") ? worktreePath : worktreePath + "/"
        let host = RemoteHostRegistry.shared.host(forPath: worktreePath)
        // In an Xcode project the file's server is the Swift one (`xcodeRouted`).
        let entries = [entry] + [xcodeAlternative(to: entry)].compactMap { $0 }
        for (key, holder) in holders {
            guard key.host == host,
                  entries.contains(where: { key.command == $0.command && key.args == $0.args && key.env == $0.env })
            else { continue }
            // The holder's lspRoot may be the worktree itself or a nested
            // package directory inside it. Either way, its path must start
            // with the worktree path.
            if key.root == worktreePath || key.root.hasPrefix(pathPrefix) {
                return key
            }
            // Fallback: if the holder has any open URI inside the worktree,
            // it's serving this workspace.
            for uri in holder.refsByURI.keys {
                if let url = URL(string: uri),
                   url.path.hasPrefix(pathPrefix) {
                    return key
                }
            }
        }
        return nil
    }

    /// Notify the running LSP client for `originatingWorktreeRoot`/`language`
    /// that a read-only out-of-worktree file is logically open. Issues
    /// `textDocument/didOpen` the first time a given URI is registered and
    /// increments a reference count for subsequent calls with the same URI.
    ///
    /// `originatingFileURL` is the in-worktree file the user was viewing when
    /// they navigated to this external document (e.g. via ⌘-click). When
    /// provided, the holder is looked up via the existing URI-keyed helper
    /// (`holderKey(forURI:)`) so nested-package layouts with multiple LSP
    /// servers resolve to the correct server. Falls back to the prefix-scan
    /// approach when nil or when the originating file's URI isn't tracked yet
    /// (e.g. app restart with persisted external tabs).
    ///
    /// Returns `true` when a holder was found and `didOpen` was sent (or the
    /// URI was already open with a positive refcount). Returns `false` when no
    /// holder was available — the call silently no-ops in that case and the
    /// caller can retry later.
    @discardableResult
    public func openExternalDocument(
        absoluteURL: URL,
        originatingWorktreeRoot: URL,
        originatingFileURL: URL? = nil,
        language: String,
        contents: String
    ) async -> Bool {
        let uri = absoluteURL.lspURI
        let key: Key?
        if let originatingFileURL,
           let preciseKey = holderKey(forURI: originatingFileURL.lspURI, withinWorktreeRoot: originatingWorktreeRoot) {
            key = preciseKey
        } else {
            // Fall back to prefix-scan; also try scanning by the external
            // URI itself. Use worktree-scoped lookup as the last fallback
            // to avoid matching a holder in a different worktree that
            // happens to serve the same SDK file.
            key = holderKeyForExternal(worktreeRoot: originatingWorktreeRoot, language: language) ?? holderKey(forURI: uri, withinWorktreeRoot: originatingWorktreeRoot)
        }
        guard let key, var holder = holders[key] else { return false }

        // Skip dead holders so an external-tab reopen/retry loop doesn't
        // accumulate refs on a server that's never going to answer. The
        // caller treats `false` as "retry later"; the in-worktree
        // `openDocument` path will respawn a fresh holder when a real tab
        // opens, and the badge can offer Restart in the meantime.
        guard holder.lifeState != .dead else { return false }

        // Bump refcount and record pending text in case the server is still
        // initializing — the same approach used by openDocument for in-worktree
        // files.
        var refs = holder.refsByURI
        refs[uri, default: 0] += 1
        var pending = holder.pendingOpenText
        if !holder.openedURIs.contains(uri) { pending[uri] = contents }
        holder.refsByURI = refs
        holder.pendingOpenText = pending
        holders[key] = holder

        let initOk = await holder.ready.value
        guard initOk, let cur = holders[key], cur.client === holder.client,
              (cur.refsByURI[uri] ?? 0) > 0 else { return false }

        if !cur.openedURIs.contains(uri) {
            let openText = cur.pendingOpenText[uri] ?? contents
            if var h = holders[key] {
                h.openedURIs.insert(uri)
                h.versions[uri] = 1
                h.pendingOpenText.removeValue(forKey: uri)
                h.texts[uri] = openText
                // Record the languageId so `restartHolder` can reopen
                // this URI under the right language on shared servers
                // (typescript-language-server, etc).
                h.languagesByURI[uri] = language
                holders[key] = h
                // Match in-worktree `openDocument`: bump the tick so the
                // badge transitions from `.loading` to `.ready` (and the
                // restart-impact count refreshes) without waiting for an
                // unrelated UI change.
                bumpStateTick()
            }
            try? await cur.client.didOpen(
                uri: uri,
                languageId: language,
                version: 1,
                text: openText
            )
        }
        return true
    }

    /// Notify the running LSP client that a previously opened external
    /// (out-of-worktree) document is no longer needed. Decrements the
    /// reference count incremented by `openExternalDocument`; when it reaches
    /// zero, issues `textDocument/didClose`.
    ///
    /// `originatingFileURL` mirrors the parameter on `openExternalDocument`:
    /// when provided, the holder is found via URI lookup for precision in
    /// nested-package layouts. Falls back to the prefix-scan approach when
    /// nil or not yet tracked.
    ///
    /// Silently no-ops if no LSP client is running for the given worktree and
    /// language, or if the URI was never opened.
    public func closeExternalDocument(
        absoluteURL: URL,
        originatingWorktreeRoot: URL,
        originatingFileURL: URL? = nil,
        language: String
    ) async {
        let uri = absoluteURL.lspURI
        let key: Key?
        if let originatingFileURL,
           let preciseKey = holderKey(forURI: originatingFileURL.lspURI, withinWorktreeRoot: originatingWorktreeRoot) {
            key = preciseKey
        } else {
            // Scan the external URI itself first (scoped to the worktree) to
            // ensure we decrement the correct holder. Only fall back to the
            // language-by-worktree scan if the URI isn't found in any holder's
            // refsByURI — with multiple nested LSP holders for the same language,
            // the prefix-scan could pick an arbitrary holder that doesn't actually
            // have this URI registered, leaving the ref count imbalanced.
            key = holderKey(forURI: uri, withinWorktreeRoot: originatingWorktreeRoot) ?? holderKeyForExternal(worktreeRoot: originatingWorktreeRoot, language: language)
        }
        guard let key,
              var holder = holders[key],
              (holder.refsByURI[uri] ?? 0) > 0 else { return }

        // Decrement the refcount synchronously before awaiting.
        var refs = holder.refsByURI
        let newRef = (refs[uri] ?? 0) - 1
        if newRef <= 0 {
            refs.removeValue(forKey: uri)
        } else {
            refs[uri] = newRef
        }
        holder.refsByURI = refs
        holders[key] = holder

        let initOk = await holder.ready.value
        guard initOk, let cur = holders[key] else { return }

        // Another opener still has this URI open — nothing to send.
        if (cur.refsByURI[uri] ?? 0) > 0 { return }

        // Send didClose only if didOpen was actually delivered.
        if cur.openedURIs.contains(uri) {
            try? await cur.client.didClose(uri: uri)
            if var c = holders[key] {
                c.openedURIs.remove(uri)
                c.versions.removeValue(forKey: uri)
                c.pendingOpenText.removeValue(forKey: uri)
                c.texts.removeValue(forKey: uri)
                c.languagesByURI.removeValue(forKey: uri)
                holders[key] = c
            }
        }
        // Shut down the server only when no refs remain. External documents
        // attach to a running server that may also serve in-worktree tabs;
        // skip teardown when in-worktree refs are still present. If the
        // external doc was the last reference, the holder must be cleaned up
        // to avoid leaking the LSP process until app exit.
        if let c = holders[key], isUnreferenced(c, key: key) {
            await detachAndShutdown(key, client: c.client)
        }
    }

    /// Maps a file extension to its configured language id, or nil if no
    /// enabled server claims that extension. Delegates to the registry so
    /// user-defined entries (Settings → Code) are honored.
    public func language(forFileExtension ext: String) -> String? {
        registry.language(forFileExtension: ext)
    }

    // MARK: - Spawn resolution

    private struct Spawn {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]

        public init(executable: URL, arguments: [String], environment: [String: String]) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
        }
    }

    /// Resolves the spawn command for `entry`. Bare commands (no `/`) are
    /// resolved against PATH and the Swift xcrun fallback so the badge and
    /// launch paths stay consistent. When `xcrun --find sourcekit-lsp`
    /// returns an absolute path, we use it directly instead of wrapping
    /// with `/usr/bin/env` — that ensures `sourcekit-lsp` launches even
    /// when it lives inside Xcode.app and isn't on PATH.
    private static func resolveSpawn(
        command: String,
        args: [String],
        env: [String: String],
        language: String,
        availability: LanguageServerAvailability,
        remoteHost: String? = nil,
        rootPath: String? = nil
    ) -> Spawn {
        if let remoteHost, let rootPath {
            let invocation = RemoteLSPLauncher.invocation(
                host: remoteHost,
                rootPath: rootPath,
                command: command,
                args: args,
                env: env
            )
            return Spawn(
                executable: URL(fileURLWithPath: invocation.executable),
                arguments: invocation.args,
                environment: [:]
            )
        }
        let probe = LanguageServerConfig(
            language: language, extensions: [], command: command, args: args,
            env: env, rootMarkers: [], enabled: true
        )
        if command.contains("/") {
            return Spawn(
                executable: URL(fileURLWithPath: command),
                arguments: args,
                environment: availability.launchEnvironment(for: probe)
            )
        }
        if let spawnArgs = availability.spawnArguments(for: probe) {
            return Spawn(
                executable: URL(fileURLWithPath: spawnArgs.executable),
                arguments: spawnArgs.arguments,
                environment: availability.launchEnvironment(for: probe)
            )
        }
        return Spawn(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [command] + args,
            environment: availability.launchEnvironment(for: probe)
        )
    }

    // MARK: - Root resolution

    /// Walks up from `fileURL`'s parent toward `worktreeRoot`, returning the
    /// nearest ancestor directory that contains any of the `markers`. This
    /// lets sourcekit-lsp (or any other server with `rootMarkers` set in
    /// `LanguageServerRegistry`) initialize at the proper package/project
    /// root for files in nested packages — `Package.swift`, `*.xcodeproj`,
    /// `.git`, etc. Falls back to `worktreeRoot` when no marker is found.
    /// Patterns may contain `*` for simple globs.
    public nonisolated static func resolveLSPRoot(fileURL: URL, worktreeRoot: URL, markers: [String]) -> URL {
        guard !markers.isEmpty else { return worktreeRoot }
        let fm = FileManager.default
        let worktreePath = worktreeRoot.standardizedFileURL.path
        var dir = fileURL.deletingLastPathComponent().standardizedFileURL
        // Bound the climb to the worktree — never escape upward.
        while dir.path.hasPrefix(worktreePath) {
            if directory(dir, contains: markers, fm: fm) {
                return dir
            }
            if dir.path == worktreePath { break }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return worktreeRoot
    }

    public static func remoteLSPRootProbeCommand(fileURL: URL, worktreeRoot: URL, markers: [String]) -> String {
        let markerAssignments = markers.enumerated().map { index, marker in
            "m\(index)=\(SSHCommand.shellQuote(marker))"
        }.joined(separator: "; ")
        let markerChecks = markers.enumerated().map { index, marker -> String in
            let markerVariable = "\"$m\(index)\""
            if marker.contains("*") {
                return "if find \"$dir\" -maxdepth 1 -name \(markerVariable) -print -quit | grep -q .; then printf '%s\\n' \"$dir\"; exit 0; fi"
            }
            return "if [ -e \"$dir/$m\(index)\" ]; then printf '%s\\n' \"$dir\"; exit 0; fi"
        }.joined(separator: "; ")
        let file = SSHCommand.shellQuote(fileURL.path)
        let root = SSHCommand.shellQuote(worktreeRoot.path)
        return """
        file=\(file); root=\(root); \(markerAssignments); dir=$(dirname "$file"); case "$dir" in "$root"|"$root"/*) ;; *) printf '%s\\n' "$root"; exit 0;; esac; while :; do \(markerChecks); [ "$dir" = "$root" ] && break; parent=$(dirname "$dir"); [ "$parent" = "$dir" ] && break; dir="$parent"; done; printf '%s\\n' "$root"
        """
    }

    public static func resolveRemoteLSPRoot(fileURL: URL, worktreeRoot: URL, markers: [String], host: String) async -> URL {
        guard !markers.isEmpty else { return worktreeRoot }
        do {
            let result = try await RemoteExec.run(
                host: host,
                cwd: nil,
                command: remoteLSPRootProbeCommand(fileURL: fileURL, worktreeRoot: worktreeRoot, markers: markers)
            )
            guard result.exitCode == 0 else { return worktreeRoot }
            let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return worktreeRoot }
            return URL(fileURLWithPath: path)
        } catch {
            return worktreeRoot
        }
    }

    nonisolated private static func directory(_ dir: URL, contains markers: [String], fm: FileManager) -> Bool {
        var entries: [String]?
        for marker in markers {
            if marker.contains("*") {
                if entries == nil { entries = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] }
                if let entries, entries.contains(where: { glob(marker, $0) }) { return true }
            } else {
                if fm.fileExists(atPath: dir.appendingPathComponent(marker).path) { return true }
            }
        }
        return false
    }

    /// Minimal `*` glob — covers the realistic rootMarker shapes
    /// (`*.xcodeproj`, `*.json`, `Package.*`) without pulling in regex or
    /// `fnmatch(3)`. Multiple `*` are supported; `?` and character classes
    /// are not.
    nonisolated private static func glob(_ pattern: String, _ name: String) -> Bool {
        if !pattern.contains("*") { return pattern == name }
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        var idx = name.startIndex
        if let first = parts.first, !first.isEmpty {
            guard name.hasPrefix(first) else { return false }
            idx = name.index(idx, offsetBy: first.count)
        }
        if let last = parts.last, parts.count > 1, !last.isEmpty {
            guard name.hasSuffix(last) else { return false }
        }
        for chunk in parts.dropFirst().dropLast() where !chunk.isEmpty {
            guard let r = name.range(of: chunk, range: idx..<name.endIndex) else { return false }
            idx = r.upperBound
        }
        return true
    }
}
