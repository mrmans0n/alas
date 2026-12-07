import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents
import AlasIntegrations
import AlasACP
import AlasAgentKit
import AlasSessions

/// The headless composition root: the projects Alas manages, their worktrees,
/// and the session managers that run agents in them. Nothing here needs the
/// app; `AppState` builds one at launch and keeps only UI state on top.
@MainActor
@Observable
public final class AlasCoreContext {
    /// The worktree is being created or deleted, so nothing new starts in it.
    public struct WorktreeOperationInProgress: Error, Equatable {}

    public var projects: ProjectsManager
    /// One session manager per owner (worktree or workspace checkout).
    public var sessionManagers: [SessionOwnerID: ACPSessionManager] = [:]
    /// Where artifact stores live. Tests point it at a scratch directory.
    @ObservationIgnored public var artifactsRoot: URL = Paths.artifactsRoot
    /// How publishing reads a file on a Machine. Tests run the same script in a local shell.
    @ObservationIgnored public var artifactRemoteRead: RemoteArtifactRead = RemoteArtifactPathPolicy.sshRead
    /// One artifact library per Session Owner key, created on first use.
    @ObservationIgnored private var artifactLibraries: [String: ArtifactLibrary] = [:]
    /// The libraries of gone owners' kept stores, by scope directory then owner key.
    @ObservationIgnored private var keptArtifactLibraries: [String: [String: ArtifactLibrary]] = [:]
    /// Bumped by setKept, deleteKept and removeOwner, so a visible Kept list refreshes.
    public internal(set) var artifactKeptRevision = 0

    /// The artifact library of one Session Owner, created and loaded on first use.
    public func artifactLibrary(forOwnerKey key: String) -> ArtifactLibrary {
        if let library = artifactLibraries[key] { return library }
        let library = ArtifactLibrary(
            ownerKey: key,
            store: ArtifactStore(directory: Paths.artifactsDir(forOwnerKey: key, root: artifactsRoot)))
        artifactLibraries[key] = library
        library.followStore()
        Task { await library.load() }
        return library
    }

    /// The library of a Session Owner, if one was created.
    func cachedArtifactLibrary(forOwnerKey key: String) -> ArtifactLibrary? {
        artifactLibraries[key]
    }

    /// The library of a gone owner's kept store, created and loaded on first
    /// use. It does not follow the store, which would recreate a deleted one.
    func keptArtifactLibrary(scope: String, ownerKey: String) -> ArtifactLibrary {
        if let library = keptArtifactLibraries[scope]?[ownerKey] { return library }
        let library = ArtifactLibrary(
            ownerKey: ownerKey,
            store: ArtifactStore(directory: Paths.artifactsKeptDir(scope: scope, ownerKey: ownerKey, root: artifactsRoot)))
        keptArtifactLibraries[scope, default: [:]][ownerKey] = library
        Task { await library.load() }
        return library
    }

    func cachedKeptArtifactLibrary(scope: String, ownerKey: String) -> ArtifactLibrary? {
        keptArtifactLibraries[scope]?[ownerKey]
    }

    /// Observed command lifecycles, keyed by worktree then script. A run's
    /// outcome outlives whatever shell ran it.
    public var runRecords = RunRecordStore()
    /// Completed-run history.
    public let runHistory: RunHistory
    /// Runs project scripts without a terminal.
    @ObservationIgnored public let runs: RunService
    /// Decides when scheduled runs start; its runner decides how.
    public let runScheduler: RunScheduler
    /// Watches bound pull and merge requests; AppState installs its effects.
    public let reviewShepherd: ReviewShepherd
    /// Watches every request of a bound gg stack; AppState installs its effects.
    public let stackShepherd: StackShepherd
    /// Review before push: reviews the commits Alas is about to push.
    public let shipReviewer: ShipReviewer
    /// Agent reviews started from review tabs.
    public let tabReviewer: ReviewTabReviewer
    /// The throwaway checkouts of reviewers that can't run read-only.
    @ObservationIgnored let reviewCheckouts = ReviewScratchCheckouts()
    /// Told why a ship review stopped, with the message to show; the app
    /// installs it, a headless host notifies through the harness.
    @ObservationIgnored public var shipReviewNotice: (@MainActor (ShipReviewID, String) -> Void)?
    /// Hands each scheduled chat session's first finished turn to its firing.
    @ObservationIgnored public let scheduledAgentTurns = ScheduledAgentTurns()
    /// Waits for a run's completion file. Injectable so tests can settle runs.
    @ObservationIgnored public let runCompletionWaiter: RunCompletionWaiter
    /// Runs whose completion is being waited for, keyed by run ID.
    @ObservationIgnored @_spi(AppHost) @_spi(Testing) public var runObservations: [String: RunObservation] = [:]
    /// Told exactly once when a run settles, keyed by run ID. The worktree is
    /// carried so a worktree teardown can settle every run it owns, including
    /// ones that never produced an archivable record.
    @ObservationIgnored @_spi(Testing) public internal(set) var runSettlementHandlers: [String: (worktreeID: String, notify: (RunScriptSettlement) -> Void)] = [:]

    /// Called before anything of a worktree being deleted stops. `alas-host`
    /// closes its shells there, throwing to refuse the delete when it can't;
    /// the app's own quiesce already closes its terminals, so it leaves this nil.
    @ObservationIgnored @_spi(AppHost) public var willRemoveWorktree: (@MainActor (_ worktreeID: String) async throws -> Void)?
    /// Called once a deleted worktree's checkout is gone. The app deletes the
    /// worktree's VMs there, or with `keepsVMs` only stops them, keeping their
    /// disks, so every caller (the app, the CLI, remote clients) settles them alike.
    @ObservationIgnored @_spi(AppHost) public var didRemoveWorktree: (@MainActor (_ worktree: Worktree, _ keepsVMs: Bool) -> Void)?
    /// Whether `alas-host` has a shell open in any of these worktrees, which
    /// keeps their project from being removed. The app's terminals don't
    /// block removal, so it leaves this nil.
    @ObservationIgnored @_spi(AppHost) public var hasHostConsoles: (@MainActor (_ worktreeIDs: Set<String>) -> Bool)?
    /// The shells `alas-host` keeps, where its schedules start terminal
    /// agents. Nil in the app, whose schedules open terminal tabs.
    @ObservationIgnored @_spi(AppHost) public weak var hostConsoles: HostConsoles?
    /// Runs between a host file change's checks and the change, so a test can swap a folder in that window.
    @ObservationIgnored var beforeFileChange: (@MainActor () throws -> Void)?

    /// The on-device text model's files and state.
    @ObservationIgnored public let localTextModelStore: LocalTextModelStore
    /// The on-device text engine every local-text feature shares.
    @ObservationIgnored public private(set) lazy var localText: any LocalTextGenerating =
        localTextOverride ?? LocalTextEngine.make(localTextModelStore)
    @ObservationIgnored public private(set) lazy var sessionSummaries = SessionSummaryCoordinator(
        engine: localText,
        modelID: "\(LocalTextModelManifest.pinnedModel)@\(LocalTextModelManifest.pinnedRevision)"
    )
    @ObservationIgnored private let localTextOverride: (any LocalTextGenerating)?
    /// Durable Workspace definitions and checkouts.
    @ObservationIgnored public let workspaceStore: WorkspaceStore
    /// The worktrees' checkpoints, which a paired Mac lists and restores.
    @ObservationIgnored public let checkpoints: WorktreeCheckpointService
    /// What the host adds to lifecycles: the app's terminals, prompts and
    /// refresh, or nothing when headless.
    @ObservationIgnored public let environment: any AlasHostEnvironment
    @ObservationIgnored private var workspaceCheckoutCoordinator: WorkspaceCheckoutCoordinator?
    /// Checkouts `unarchiveWorkspaceCheckout` is reactivating. Archive treats
    /// their members as owned already: the coordinator checks them before
    /// the store flips, and display snapshots catch up only afterwards.
    /// Counted, since two unarchives of one checkout can overlap.
    @ObservationIgnored var unarchivingWorkspaceCheckouts: [UUID: Int] = [:]
    /// Test hooks for preparing a new worktree's destination: a project's
    /// branches, the prepared path, and a command on the project's host.
    @_spi(Testing) @ObservationIgnored public var worktreeBranchLoader: (@MainActor (URL) async throws -> [String])?
    @_spi(Testing) @ObservationIgnored public var worktreeDestinationPreparer: (@MainActor (URL, URL) async throws -> URL)?
    /// The session store delegation recovery reads a child's queue from, by
    /// the worktree id the child was persisted under.
    @_spi(Testing) @ObservationIgnored public var delegatedSessionsDB: (String) -> URL = { Paths.acpSessionsDB(forWorktreeId: $0) }
    @_spi(Testing) @ObservationIgnored public var remoteCommandRunner: (@MainActor (String, String?, String) async throws -> ProcessResult)?
    /// Test hook that replaces connecting a new session to its agent.
    @_spi(Testing) @ObservationIgnored public var sessionAttachScheduler: (@MainActor (ACPSessionManager, ACPSession.ID) -> Void)?

    /// Attention items and the gate observations pass through to reach them.
    public let attention: AttentionIntake
    /// Agents' activity as their hooks and sessions report it, and the
    /// notifications that report it to the user.
    @ObservationIgnored public let harness: HarnessService
    /// Delegated sessions: who created whom, and the messages between them.
    @ObservationIgnored public let orchestrationPersistence: ACPOrchestrationPersistence
    /// The one coordinator of delegated sessions. It keeps which deliveries
    /// are in flight, so a host has exactly one.
    @ObservationIgnored public private(set) lazy var orchestration = makeOrchestrationCoordinator()
    /// Review comments drafted on a worktree's changes, and the review
    /// sessions they belong to.
    @ObservationIgnored public let reviewDrafts: ReviewDraftCommentStore
    @ObservationIgnored public let reviewSessions: ReviewSessionStore
    /// Sent when review comments change outside a review's own view.
    @ObservationIgnored public let reviewCommentChanges = ChangeSignal<Void>()
    /// Whether a new worktree's destination is taken, on the project's own
    /// host. Replaceable so tests can stand in for that host.
    @ObservationIgnored public var worktreeDestinationExistence: @Sendable (URL, String?) async -> ScheduledWorktreeDestination.PathState = {
        await ScheduledWorktreeDestination.existence(of: $0, onHost: $1)
    }
    /// Sends a review's draft comments to an agent chat for the phone; nil
    /// where nothing can, as on a headless host.
    @ObservationIgnored public var reviewAgents: ReviewAgentSeam?
    /// One per project: a free-name creation holds it from picking a free
    /// name until the worktree exists, so the next pick sees it.
    @ObservationIgnored var freeNameGates: [String: SerialGate] = [:]
    /// Each git project's repository identity (normalized origin), read once
    /// per project; nil inside when it has none. Remote lists use it to group
    /// one repository's checkouts across machines.
    @ObservationIgnored var repositoryKeys: [String: String?] = [:]
    /// The PR or stack publish running for each worktree; one waits for another.
    @ObservationIgnored var prCreateTasks: [String: Task<AlasCLIResponse, Never>] = [:]
    /// The agent `stack_ship` still running for each worktree after its
    /// reply went out, and the failure of one that ended after its reply,
    /// kept until `pr_status` or a turn reports it.
    @ObservationIgnored var stackShipJobs: [String: StackShipJob] = [:]
    @ObservationIgnored var stackShipFailures: [String: StackShipFailure] = [:]
    /// What the two above say, by worktree id, for views to observe: a
    /// running ship wins over an earlier failure.
    public internal(set) var stackShipActivity: [String: StackShipActivity] = [:]
    /// Each agent `pr_status` read still running, and the last one read.
    @ObservationIgnored var prStatusReads: [PRStatusReadKey: Task<AlasCLIResponse, Never>] = [:]
    @ObservationIgnored var prStatusCache: [PRStatusReadKey: CachedPRStatus] = [:]
    /// The error of a read that ended after its callers got a reply.
    @ObservationIgnored var prStatusFailures: [PRStatusReadKey: String] = [:]
    /// Publishes finished per worktree, so a read that overlapped one is not kept.
    @ObservationIgnored var prStatusPublishes: [String: Int] = [:]
    /// Each repository's `.alas/config.json`, read once per change.
    @ObservationIgnored public let repoConfigStore = RepoConfigStore()
    /// Agents' turns and usage limits, as usage views and plugins read them.
    @ObservationIgnored public let usageHistory: UsageHistoryStore?
    /// Each worktree's pull request and checks, by worktree id, kept while
    /// the host runs so every reader sees the one state.
    @ObservationIgnored public internal(set) var reviewLoops: [String: ReviewLoopState] = [:]
    /// A peer's Resolve all with agent running, by worktree id, so Cancel can stop it.
    @ObservationIgnored var bulkConflictResolves: [String: Task<String, Error>] = [:]
    /// How many followers each worktree's review status has, and the task
    /// refreshing the status of those with any.
    @ObservationIgnored var reviewFollowers: [String: Int] = [:]
    @ObservationIgnored var reviewRefreshes: [String: Task<Void, Never>] = [:]
    /// The configured base branch each review loop last took.
    @ObservationIgnored var reviewLoopConfiguredBases: [String: String] = [:]
    /// Installs managed ACP adapters on this Mac, one at a time per agent.
    @_spi(Testing) @ObservationIgnored public var adapterInstalls = ACPAdapterInstallCoordinator()
    /// Reads a followed worktree's review status; `refreshReviewStatus` unless a test replaces it.
    @_spi(Testing) @ObservationIgnored public var reviewStatusRefresh: (@MainActor (String) async -> Void)?
    /// Called with a worktree's id after its followed review status was read.
    @ObservationIgnored var reviewStatusDidRefresh: (@MainActor (String) -> Void)?
    /// Told the server id of a paired Mac that has outcomes waiting in its outbox.
    @ObservationIgnored var peerOutboxDidChange: (@MainActor (String) -> Void)?
    /// How agents here reach paired Macs' hosts; the app installs it with its
    /// peer links, and a host without any leaves it nil.
    /// Remote can come on long after launch, and each time it does it installs
    /// a new client, so collection follows this.
    @ObservationIgnored public var delegationPeers: (any ACPDelegationPeers)? {
        didSet { bindPeerOutboxCollector() }
    }
    /// When this process started, in the seconds delegation rows are stamped
    /// with. Taken before anything can serve, so a row from this time on is
    /// this process's own and recovery leaves it alone.
    @ObservationIgnored var processStartedAt = Int64(Date().timeIntervalSince1970)
    /// Whether `startCollectingPeerOutcomes` ran.
    @ObservationIgnored var collectsPeerOutcomes = false
    /// Collects outcomes from the current `delegationPeers` once
    /// `startCollectingPeerOutcomes` ran.
    @ObservationIgnored var peerOutboxCollector: ACPPeerOutboxCollector?
    /// Told when a child on a paired Mac is blocked on a person: the Mac's
    /// `serverId`, the child's record, and the notice.
    @ObservationIgnored @_spi(AppHost) public var peerChildBlocked: (@MainActor (String, ACPDelegationRecord, ACPPeerOutboxEntry) -> Void)?
    /// Bumped whenever a delegation is written, so views of a session's
    /// children know to look again.
    public internal(set) var delegationRevision = 0
    /// Waits between two reads of a followed worktree's review status.
    @_spi(Testing) @ObservationIgnored public var reviewStatusPause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// When each worktree's local-changes review was opened, by worktree id,
    /// which a paired Mac lists before it has comments. Never saved to the
    /// review stores.
    // ponytail: in memory, lost on restart; a review with comments is still listed.
    @ObservationIgnored var openedLocalChangesReviews: [String: Date] = [:]
    /// Test hook that replaces reading a worktree's Git status for reviews.
    @_spi(Testing) @ObservationIgnored public var reviewGitStatus: (@MainActor (URL) async throws -> [ChangedFile])?
    /// The code hosts reviews open and read pull requests on; a test installs fakes.
    @_spi(Testing) @ObservationIgnored public var codeHostProviders = CodeHostProviderRegistry.live()
    /// Session ids of the pull or merge request reviews being published.
    @ObservationIgnored var publishingReviews: Set<String> = []
    /// Each pull or merge request review's files, loaded once so repeated
    /// comments share one provider diff fetch.
    @ObservationIgnored var providerReviewFiles: [ReviewDraftSessionID: [DiffReviewFileSummary]] = [:] // ponytail: kept until the host stops, as the app's cache was
    /// Each pull or merge request review's request as its diff was last
    /// served, with its image diff commits once asked: replaced, not merged,
    /// by the next read of its diff.
    @ObservationIgnored var providerReviewImages: [ReviewDraftSessionID: ProviderReviewImages] = [:] // ponytail: kept until the host stops, as providerReviewFiles is
    /// Each delegated session's parent, by child id. Observed: the app draws
    /// children under their parents from it.
    public internal(set) var delegatedSessionParents: [String: String] = [:] {
        didSet { if delegatedSessionParents != oldValue { environment.delegatedSessionParentsChanged() } }
    }

    /// The paired Mac's `serverId` that delegated each session, by child id.
    /// Kept apart from `delegatedSessionParents`: a paired Mac is no one's
    /// parent here, and summaries read this without touching the database.
    public internal(set) var delegatedPeerOrigins: [String: String] = [:]
    /// Who the paired Macs are, to name a delegated session's origin. The app
    /// and the headless host install theirs, read on demand so a profile with
    /// no delegated session never loads the devices; without one every origin
    /// is "another Mac".
    @ObservationIgnored public var delegationPairing: @MainActor () -> RemotePairingService? = { nil }
    /// The name this Mac's peer record gives a server id, for a Mac that
    /// delegates with no device here: a host that paired inbound-only and
    /// sends its requests back over this Mac's link to it.
    @ObservationIgnored public var delegationPeerRecordName: @MainActor (_ serverId: String) -> String? = { _ in nil }

    /// Relayed notices waiting for their user's input, by session id. Each
    /// holds while the session runs on the transcript it was sent from.
    @ObservationIgnored var noticeAwaitingClears: [String: NoticeAwaitingInput] = [:]

    /// Owner storage keys each checkpoint restore keeps new writers out of,
    /// by restore: its worktree and the Workspace checkouts that manage it.
    @ObservationIgnored var checkpointRestoreHolds: [UUID: Set<String>] = [:]
    /// Launches claimed and still starting, by run slot.
    @ObservationIgnored var pendingRunLaunches: [RunSlotKey: PendingRunLaunch] = [:]
    /// Set once `AlasHost.shutdown()` begins: nothing new starts after it,
    /// requests already underway included.
    @ObservationIgnored var isStopping = false
    /// Host-protocol requests being served. Shutdown waits for them to
    /// finish, so none is cut off with a subprocess it started (Git, SSH,
    /// a repository check) still running.
    @ObservationIgnored var requestsUnderway = 0

    /// Refuses work once the host is stopping, checked where the work would
    /// start, after a request's last suspension.
    func refuseIfStopping() throws {
        if isStopping { throw HostStopping() }
    }
    /// Runs in a plain process the launcher started, by run ID.
    @ObservationIgnored var processRuns: [String: (worktreeID: String, projectID: String, scriptKey: String, task: Task<RunScriptCompletion, Error>)] = [:]
    /// Runs and launches stopped but not yet ended: cancelling them returns
    /// before their process exits, so shutdown waits on these.
    @ObservationIgnored var stoppingRuns: [UUID: Task<Void, Never>] = [:]
    /// Why a run in a plain process ended without reporting, for `runScript`.
    @ObservationIgnored var processRunErrors: [String: any Error] = [:]
    /// How long a run outlives its host session before it is given up on.
    @ObservationIgnored public let runHostGrace: RunHostGrace

    @ObservationIgnored private let store: any PersistenceStoreProtocol
    @ObservationIgnored private let projectsFile: URL
    @ObservationIgnored private let makeSessionManager: @MainActor (SessionOwnerID, Worktree) -> ACPSessionManager

    /// Wraps projects already loaded, as `AppState` does after its startup migrations.
    public init(
        projects: ProjectsManager,
        store: any PersistenceStoreProtocol = PersistenceStore(),
        projectsFile: URL = Paths.projectsFile,
        runs: RunService = RunService(),
        runHistoryStore: RunHistoryStore? = try? RunHistoryStore(),
        workspaceStore: WorkspaceStore = WorkspaceStore(),
        runScheduler: RunScheduler? = nil,
        reviewShepherd: ReviewShepherd? = nil,
        localTextModelStore: LocalTextModelStore = LocalTextModelStore(),
        localText: (any LocalTextGenerating)? = nil,
        attentionStore: AttentionStore? = nil,
        runCompletionWaiter: @escaping RunCompletionWaiter = { try await RunScriptCompletionMonitor.wait(for: $0) },
        makeSessionManager: @escaping @MainActor (SessionOwnerID, Worktree) -> ACPSessionManager = AlasCoreContext.defaultSessionManager,
        environment: any AlasHostEnvironment = HeadlessHostEnvironment(),
        runHostGrace: RunHostGrace = RunHostGrace(),
        harness: HarnessService = HarnessService(),
        orchestrationPersistence: ACPOrchestrationPersistence = ACPOrchestrationPersistence(),
        reviewDrafts: ReviewDraftCommentStore = ReviewDraftCommentStore(),
        reviewSessions: ReviewSessionStore = ReviewSessionStore(),
        usageHistory: UsageHistoryStore? = nil,
        checkpoints: WorktreeCheckpointService = .init()
    ) {
        self.projects = projects
        self.runs = runs
        self.runScheduler = runScheduler ?? RunScheduler(store: store)
        self.reviewShepherd = reviewShepherd ?? ReviewShepherd(store: store)
        self.stackShepherd = StackShepherd(store: store)
        self.shipReviewer = ShipReviewer(store: store)
        self.tabReviewer = ReviewTabReviewer(store: store)
        self.runCompletionWaiter = runCompletionWaiter
        self.runHistory = RunHistory(store: runHistoryStore)
        self.attention = AttentionIntake(store: attentionStore ?? AttentionStore())
        self.harness = harness
        if environment.relaysNotices {
            // A process without an app bundle has no notification center;
            // `AlasHost.relayNotifications()` hands them to subscribers instead.
            harness.notifications.notificationAdder = { _ in }
        }
        self.orchestrationPersistence = orchestrationPersistence
        self.reviewDrafts = reviewDrafts
        self.reviewSessions = reviewSessions
        self.usageHistory = usageHistory
        self.localTextModelStore = localTextModelStore
        self.localTextOverride = localText
        self.workspaceStore = workspaceStore
        self.checkpoints = checkpoints
        self.environment = environment
        self.runHostGrace = runHostGrace
        self.store = store
        self.projectsFile = projectsFile
        self.makeSessionManager = makeSessionManager
        installShipReviewerEffects()
        installTabReviewerEffects()
    }

    /// Loads the projects persisted at `projectsFile`.
    public convenience init(
        loadingFrom store: any PersistenceStoreProtocol = PersistenceStore(),
        projectsFile: URL = Paths.projectsFile,
        runHistoryStore: RunHistoryStore? = try? RunHistoryStore(),
        workspaceStore: WorkspaceStore = WorkspaceStore(),
        makeSessionManager: @escaping @MainActor (SessionOwnerID, Worktree) -> ACPSessionManager = AlasCoreContext.defaultSessionManager
    ) throws {
        let file = try store.readIfExists(ProjectsFile.self, from: projectsFile) ?? ProjectsFile(projects: [])
        self.init(
            projects: ProjectsManager(persistedProjects: file.projects),
            store: store,
            projectsFile: projectsFile,
            runHistoryStore: runHistoryStore,
            workspaceStore: workspaceStore,
            makeSessionManager: makeSessionManager
        )
    }

    public func saveProjects() throws {
        try store.write(ProjectsFile(projects: projects.projects), to: projectsFile)
    }

    /// Sets and saves project `id`'s gg mode. Saved before it is set, so a
    /// failed save changes nothing.
    public func setProjectGGMode(id: String, mode: GGProjectMode) throws {
        guard let requested = projects.projects.first(where: { $0.id == id }) else {
            throw HostError.notFound(what: "project \(id)")
        }
        // A linked record's gg mode is its group's, which the primary holds.
        let groupIds = Set([requested.linkedProjectId ?? id] + projects.linkedProjects(of: requested.linkedProjectId ?? id).map(\.id))
        try store.write(ProjectsFile(projects: projects.projects.map {
            var project = $0
            if groupIds.contains(project.id) { project.ggMode = mode }
            return project
        }), to: projectsFile)
        projects.setGGMode(projectId: id, mode: mode)
    }

    /// Sets and saves `worktree`'s gg mode. Saved before it is set, so a
    /// failed save changes nothing.
    public func setWorktreeGGMode(of worktree: Worktree, mode: GGWorktreeMode) throws {
        guard let project = projects.projects.first(where: { $0.id == worktree.projectId }) else {
            throw HostError.notFound(what: "project \(worktree.projectId)")
        }
        // As its row's menu: a folder's or an SSH project's worktrees are never stacks.
        guard project.host == nil, !project.isFolder else {
            throw HostError.invalidRequest(reason: "This worktree can't be a gg stack.")
        }
        try store.write(ProjectsFile(projects: projects.projects.map {
            var project = $0
            if project.id == worktree.projectId {
                project.ggWorktreeModes[worktree.id] = mode == .inherit ? nil : mode
            }
            return project
        }), to: projectsFile)
        projects.setGGWorktreeMode(projectId: worktree.projectId, worktreeId: worktree.id, mode: mode)
    }

    /// Lists every project's worktrees from what `projects.json` cached, then
    /// reads them from git and saves what changed, as the app does at launch.
    /// A host that serves starts with this; until then its projects have none.
    public func loadProjectWorktrees() async {
        projects.populateConfiguredProjectWorktreesForRecovery()
        if await projects.refreshAll() {
            try? saveProjects()
        }
    }

    /// Loads the session manager of every visible local worktree that has a
    /// stored session database, so its sessions are listed before anything
    /// opens them.
    public func loadStoredSessionManagers() async {
        for project in projects.projects where project.host == nil {
            for worktree in projects.visibleWorktrees(projectId: project.id)
            where FileManager.default.fileExists(atPath: Paths.acpSessionsDB(for: .worktree(worktree.id)).path) {
                guard let manager = try? sessionManager(for: worktree) else { continue }
                await manager.refreshRecentNow()
            }
        }
    }

    /// Registers the repository or folder at `path` and persists it. Nothing
    /// is kept if the save fails.
    @discardableResult
    public func addProject(
        path: URL,
        displayName: String,
        icon: ProjectIcon,
        host: String? = nil,
        kind: ProjectKind = .git,
        id: String = UUID().uuidString
    ) async throws -> ProjectConfig {
        try refuseIfStopping()
        guard !projects.projects.contains(where: { $0.id == id }) else {
            throw ProjectCreationError.projectAlreadyExists
        }
        let project = try await projects.addProject(
            path: path,
            displayName: displayName,
            icon: icon,
            host: host,
            kind: kind,
            id: id
        )
        // Adding awaits the repository's checks; the host can start stopping meanwhile.
        guard !isStopping else {
            projects.removeProject(id: project.id)
            throw HostStopping()
        }
        do {
            try saveProjects()
        } catch {
            projects.removeProject(id: project.id)
            throw ProjectCreationError.projectPersistenceFailed
        }
        // The project is committed. A refresh or save that fails from here on
        // leaves the topology to the next refresh rather than failing the add.
        if (try? await projects.refreshWorktrees(projectId: project.id)) == true {
            try? saveProjects()
        }
        return project
    }

    /// Forgets project `id` and persists the list. Refuses (`projectBusy`)
    /// while a session, run or host terminal is live or starting in one of its worktrees; idle session
    /// managers of the worktrees no other project lists are disposed. A
    /// worktree it shadowed goes back to the project that lost it.
    public func removeProject(id: String) async throws {
        try refuseIfStopping()
        guard projects.projects.contains(where: { $0.id == id }) else {
            throw HostError.notFound(what: "project \(id)")
        }
        guard !projects.worktreeOperationStates.keys.contains(where: { $0.projectId == id }) else {
            throw WorktreeOperationInProgress()
        }
        let worktreeIDs = Set(projects.worktrees(projectId: id).map(\.id))
        let isLive = worktreeIDs.contains { id in
            sessionManagers[.worktree(id)].map { !$0.runners.isEmpty || $0.hasStartingSession } == true
        }
            || processRuns.values.contains { $0.projectID == id || worktreeIDs.contains($0.worktreeID) }
            || pendingRunLaunches.keys.contains { worktreeIDs.contains($0.worktreeID) }
            || hasHostConsoles?(worktreeIDs) == true
        guard !isLive else { throw HostError.projectBusy }
        // Saved before anything is forgotten, so a failed save changes nothing.
        try store.write(ProjectsFile(projects: projects.projects.filter { $0.id != id }), to: projectsFile)
        let restored = projects.removeProject(id: id)
        runScheduler.pruneSchedules(missingProjectIDs: [id])
        let listed = Set(projects.projects.flatMap { projects.worktrees(projectId: $0.id).map(\.id) })
        for worktreeID in worktreeIDs.subtracting(listed) {
            await disposeSessionManager(owner: .worktree(worktreeID))
        }
        // The removal is committed; a restored project's refresh that fails
        // is left to the next one.
        for projectID in restored where (try? await environment.refreshProjectWorktrees(projectID, in: self)) == true {
            try? saveProjects()
        }
    }

    /// The one coordinator for Workspace checkout lifecycles. It reads the
    /// authoritative store, never a display cache, when deciding which
    /// sessions to stop.
    public func workspaceCoordinator() -> WorkspaceCheckoutCoordinator {
        if let workspaceCheckoutCoordinator { return workspaceCheckoutCoordinator }
        let coordinator = WorkspaceCheckoutCoordinator(
            store: workspaceStore,
            sessions: WorkspaceCheckoutSessionStopper(
                store: workspaceStore,
                stop: { [weak self] checkout in
                    guard let self else { return }
                    try await environment.stopWorkspaceCheckoutSessions(checkout, in: self)
                }
            ),
            resolveRepoHook: { [weak self] request in
                try await self?.resolveWorkspaceRepoHook(request)
            },
            memberAdmitsWork: { [weak self] projectID, path in
                let worktreeID = Worktree.makeId(path: URL(fileURLWithPath: path))
                return await self?.projects.operationState(forWorktreeId: worktreeID, projectId: projectID)?.blocksAdmission != true
            },
            checkoutForgotten: { @MainActor [weak self] checkout in
                guard let self else { return }
                await ArtifactsAPI(core: self).removeOwner(of: checkout)
            }
        )
        workspaceCheckoutCoordinator = coordinator
        return coordinator
    }

    private func resolveWorkspaceRepoHook(_ request: WorkspaceRepoHookRequest) async throws -> String? {
        try await environment.resolveWorkspaceRepoHook(request)
    }

    /// Shuts down the owner's agent sessions, persisting what they hold and
    /// releasing their leases, and forgets the manager.
    public func disposeSessionManager(owner: SessionOwnerID) async {
        guard let manager = sessionManagers.removeValue(forKey: owner) else { return }
        manager.flushPendingDraftWrites()
        // A stopped runner reports no turn, so a scheduled firing waiting on
        // one is told here.
        for (sessionID, runner) in manager.runners {
            runner.stop()
            scheduledAgentTurns.sessionClosed(sessionID)
        }
        manager.prepareForDisposal()
        await Self.finishDisposing(manager)
    }

    /// The asynchronous half of disposing a session manager whose runners are
    /// stopped: persist what it holds, end its sessions, release its leases.
    public static func finishDisposing(_ manager: ACPSessionManager) async {
        await manager.flushAllPersistence()
        await manager.disposeAllLiveSessions()
        // Leases go last: a freed lease must not be claimable while an old
        // agent process is still alive.
        await manager.releaseAllOwnedLeases()
    }

    /// A manager with its own session database, as the app keeps per owner.
    public static func defaultSessionManager(owner: SessionOwnerID, worktree: Worktree) -> ACPSessionManager {
        ACPSessionManager(
            worktreeId: worktree.id,
            worktreePath: worktree.path.path,
            owner: owner,
            persistence: ACPSessionPersistence(path: Paths.acpSessionsDB(for: owner).path)
        )
    }

    /// `defaultSessionManager`, resuming after a usage limit, continuing
    /// interrupted sessions, and capturing Claude session hooks as `config`
    /// says when each is decided. With `alasTools`, agents also get the
    /// built-in `alas` MCP server and CLI env. `onTurnCompleted` hears every
    /// turn that ends, and `onChildBlocked` every request a session stops on.
    /// `delegationPeerNames` names the paired Macs a new root session may be
    /// told about, and `isFolderWorktree` keeps git out of folder projects. The
    /// last three replace where sessions are stored and how agents are reached,
    /// for a host that does not run real ones.
    public static func sessionManagerFactory(
        config: @escaping @MainActor () -> AppConfig,
        onChipsObserved: (@MainActor (_ agentId: String, _ host: String?, _ chips: ACPChipState) -> Void)? = nil,
        alasTools: HeadlessAlasTools? = nil,
        onTurnCompleted: ((ACPTurnCompletion) -> Void)? = nil,
        onChildBlocked: ((ACPChildBlocker) -> Void)? = nil,
        delegationPeerNames: (@MainActor () -> [String])? = nil,
        isFolderWorktree: @escaping @MainActor (Worktree) -> Bool = { _ in false },
        sessionsDB: @escaping (SessionOwnerID) -> URL = { Paths.acpSessionsDB(for: $0) },
        setupEvaluator: ACPSessionManager.ACPSetupEvaluator? = nil,
        connectionFactory: ACPSessionManager.ACPConnectionFactory? = nil
    ) -> @MainActor (SessionOwnerID, Worktree) -> ACPSessionManager {
        { owner, worktree in
            var projectContext: ACPSessionManager.MCPProjectContextProvider?
            var builtInMCP: ACPSessionManager.BuiltInMCPProvider?
            if let alasTools {
                projectContext = { alasTools.projectContext(for: worktree) }
                builtInMCP = { await alasTools.attachment($0, worktree: worktree) }
            }
            let manager = ACPSessionManager(
                worktreeId: worktree.id,
                worktreePath: worktree.path.path,
                owner: owner,
                persistence: ACPSessionPersistence(path: sessionsDB(owner).path),
                experimentalACP2Enabled: { config().experimentalACP2Enabled },
                autoResumeAfterUsageLimit: { config().harness.acpAutoResumeAfterUsageLimit },
                continueInterruptedSessions: { config().harness.acpContinueInterruptedSessions },
                onTurnCompleted: onTurnCompleted,
                onChildBlocked: onChildBlocked,
                setupEvaluator: setupEvaluator,
                connectionFactory: connectionFactory,
                mcpProjectContextProvider: projectContext,
                builtInMCPProvider: builtInMCP,
                onChipsObserved: onChipsObserved
            )
            manager.sessionHooksProvider = { config().agents.sessionHooks(for: $0) }
            manager.modelCurationProvider = { config().agents.modelCuration[$0] }
            manager.remoteServerIdProvider = { config().remote.serverId }
            if let delegationPeerNames { manager.delegationPeerNamesProvider = delegationPeerNames }
            // A folder project runs no git, even when its folder is a repository's root.
            let excludesArtifacts = !isFolderWorktree(worktree)
            if excludesArtifacts {
                manager.remoteArtifactsExclusion = {
                    await ArtifactFolderGitExclusion.shared.ensure(host: $0, worktreePath: $1)
                }
            }
            if let alasTools {
                manager.alasCLIEnvProvider = {
                    await alasTools.environment(worktreePath: $0, sessionId: $1, excludesArtifacts: excludesArtifacts)
                }
            }
            return manager
        }
    }

    /// The session manager for `worktree`, created on first use. None is
    /// handed out, cached or new, while the worktree is being created or
    /// deleted.
    public func sessionManager(for worktree: Worktree) throws -> ACPSessionManager {
        guard projects.admitsNewWork(in: worktree) else { throw WorktreeOperationInProgress() }
        let owner = SessionOwnerID.worktree(worktree.id)
        if let manager = sessionManagers[owner] { return manager }
        let manager = makeSessionManager(owner, worktree)
        let worktreeId = worktree.id
        if environment.servesWorktreeGit, manager.onCheckpointCapture == nil {
            manager.onCheckpointCapture = { [weak self] prompt, hasAttachments in
                await self?.captureAutomaticCheckpoint(worktree, prompt: prompt, hasAttachments: hasAttachments)
            }
        }
        manager.admitsNewWork = { [weak self] in
            guard let self else { return false }
            return projects.admitsNewWork(worktreeId: worktreeId) && !isHeldByCheckpointRestore(owner)
        }
        manager.autoRunAllowedProvider = { [weak self] sessionId in
            await self?.delegatedAutoRunAllowed(sessionId) ?? false
        }
        sessionManagers[owner] = manager
        return manager
    }

    /// The session manager for a local Workspace checkout, created on first
    /// use through the same factory as a worktree's, at the checkout's root.
    /// None is handed out for one that is archived, busy, remote, or whose
    /// root is gone.
    public func sessionManager(forCheckout checkout: WorkspaceCheckout) throws -> ACPSessionManager {
        let owner = SessionOwnerID.workspaceCheckout(checkout.id, checkout.executionLocation)
        if let manager = sessionManagers[owner] { return manager }
        guard checkout.archivedAt == nil, checkout.operation == .idle else {
            throw SessionRefusal.ownerUnavailable(reason: "The Workspace checkout is archived or busy.")
        }
        guard checkout.executionLocation.normalized == .local else {
            throw SessionRefusal.ownerUnavailable(reason: "Sessions in remote Workspace checkouts start from the app.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: checkout.rootPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SessionRefusal.ownerUnavailable(reason: "The Workspace checkout's folder is missing.")
        }
        let root = URL(fileURLWithPath: checkout.rootPath)
        let manager = makeSessionManager(owner, Worktree(
            id: owner.storageKey, projectId: "", name: checkout.fallbackWorkspaceName, branch: checkout.branch,
            path: root, status: .clean, lastActivity: Date()
        ))
        manager.admitsNewWork = { [weak self] in self?.isHeldByCheckpointRestore(owner) == false }
        sessionManagers[owner] = manager
        return manager
    }
}

/// The app's Send to agent of a review, which the core can't reach itself.
public struct ReviewAgentSeam: Sendable {
    public var targets: @Sendable (_ worktreeID: String) async -> [ReviewFeedbackAgentTarget]
    public var send: @Sendable (_ worktreeID: String, _ sessionID: String, _ target: ReviewFeedbackAgentTarget) async throws -> Void

    public init(
        targets: @escaping @Sendable (_ worktreeID: String) async -> [ReviewFeedbackAgentTarget],
        send: @escaping @Sendable (_ worktreeID: String, _ sessionID: String, _ target: ReviewFeedbackAgentTarget) async throws -> Void
    ) {
        self.targets = targets
        self.send = send
    }
}
