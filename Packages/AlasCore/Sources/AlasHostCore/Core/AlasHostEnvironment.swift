import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents
import AlasACP
import AlasAgentKit

/// What a host adds to the core's worktree and Workspace lifecycles: the
/// app closes its terminals, asks about repository hooks and refreshes what
/// it shows. Every requirement has a default, which is what a host without
/// a UI gets (`HeadlessHostEnvironment`): nothing extra is stopped, nobody
/// is asked, and unapproved hooks are skipped.
@MainActor
public protocol AlasHostEnvironment: AnyObject {
    /// Stops everything using a worktree that is about to go: its agent
    /// sessions by default. The app also kills its terminals, waiting for
    /// them, and closes its tabs. Throwing refuses the operation.
    func quiesceWorktree(_ worktree: Worktree, in core: AlasCoreContext) async throws
    /// Quiesces as above; with `refusingUnsavedEdits`, refuses (throws)
    /// when an editor holds an unsaved change as it would close.
    func quiesceWorktree(_ worktree: Worktree, refusingUnsavedEdits: Bool, in core: AlasCoreContext) async throws
    /// Whether an interrupted checkpoint restore must be recovered before the
    /// worktree can be removed.
    func checkpointRecoveryBlocksRemoval(_ worktree: Worktree, in core: AlasCoreContext) async -> Bool
    /// Starts background cleanup of a removed worktree's staged files.
    func launchWorktreeCleanup(_ ticket: WorktreeTrashCleanupTicket) throws
    /// Re-reads a project's worktrees after a creation or removal. Returns
    /// whether the project list changed and still needs saving.
    func refreshProjectWorktrees(_ projectID: String, in core: AlasCoreContext) async throws -> Bool
    /// Reads repository hooks from a worktree.
    var repoHookLoader: RepoHookLoader { get }
    /// Asks about unapproved repository hooks.
    var repoHookPrompter: RepoHookPrompter { get }
    /// The global startup scripts.
    func globalTerminalConfig() -> AppConfig.Terminal
    /// Stops everything running in a Workspace checkout before a lifecycle
    /// operation touches it.
    func stopWorkspaceCheckoutSessions(_ checkout: WorkspaceCheckout, in core: AlasCoreContext) async throws
    /// Approves and prepares a Workspace member's repository hook. Nil skips it.
    func resolveWorkspaceRepoHook(_ request: WorkspaceRepoHookRequest) async throws -> String?
    /// Starts and hosts run scripts.
    var runLauncher: any RunLauncher { get }
    /// Whether new sessions may use `agentID`, in a project on `remoteHost`
    /// when it is set.
    func admitsAgent(_ agentID: String, remoteHost: String?) -> Bool
    /// Whether an interrupted checkpoint restore keeps new agent sessions out
    /// of `owner` now.
    func checkpointRecoveryBlocksSessions(owner: SessionOwnerID, in core: AlasCoreContext) async -> Bool
    /// Whether `owner` takes a new session right now, read synchronously after
    /// the last suspension of a creation: the app's own view of a checkout
    /// or worktree being archived, deleted or changed.
    func admitsSessionCreation(owner: SessionOwnerID, in core: AlasCoreContext) -> Bool
    /// The session manager for a worktree, created on first use. Throws while
    /// another operation holds the worktree.
    func sessionManager(for worktree: Worktree, in core: AlasCoreContext) throws -> ACPSessionManager
    /// The session manager for a Workspace checkout, created on first use.
    /// Throws a `SessionRefusal` when the checkout cannot host sessions now.
    func sessionManager(forCheckout checkout: WorkspaceCheckout, in core: AlasCoreContext) async throws -> ACPSessionManager
    /// The app's settings, such as the base branch worktrees compare with.
    func configuration() -> AppConfig
    /// The agents new sessions may use, installed and not turned off.
    func enabledAgents() -> [AgentDefinition]
    /// The models and thinking levels agents advertised, when the host keeps them.
    var modelCatalog: ACPAgentModelCatalog? { get }
    /// The index of each worktree's files, shared with the app's own pickers.
    var fileIndex: FileIndex { get }
    /// The index of each worktree's symbols, shared with the app's `@` picker;
    /// nil where no grammars are linked to parse them.
    var symbolIndex: WorktreeSymbolIndex? { get }
    /// The configured agent `id`, enabled or not.
    func agent(id: String) -> AgentDefinition?
    /// The owner of terminal session `id`, which only a host with terminals knows.
    func terminalSessionOwner(_ sessionID: String) -> SessionOwnerID?
    /// The Workspace checkout `id` as the host has it loaded; nil where it
    /// keeps none loaded, which only callers in a checkout need.
    func workspaceCheckout(id: UUID) -> WorkspaceCheckout?
    /// The name of Workspace `id` as the host has it loaded; nil where it
    /// keeps none loaded.
    func workspaceName(id: UUID) -> String?
    /// The line the host has already worked out on what `worktree` is for;
    /// nil without one. Reads only: it never starts working one out.
    func worktreeExplanation(for worktree: Worktree, in project: ProjectConfig) -> String?
    /// The SF Symbol a project icon's symbol `name` draws as; nil where the
    /// host draws it from its own artwork, or draws none.
    func projectIconSystemSymbol(named name: String) -> String?
    /// How commands reach a remote checkout's host.
    var workspaceRemoteTransport: WorkspaceRemoteTransport { get }
    /// Which instance of the host this is: session leases and delegations
    /// are claimed in its name.
    var instanceID: String { get }
    /// The agents that can run in `worktree`, on its project's host, as of a
    /// fresh check.
    func agentAvailability(in worktree: Worktree, core: AlasCoreContext) async -> AgentAvailabilityState
    /// Creates a worktree for a delegated session without changing what the
    /// user is looking at, recording its prepared destination through
    /// `recordDestination` before anything is created.
    func createDelegatedWorktree(
        projectID: String, branch: String, base: String?,
        recordDestination: @MainActor (URL) async throws -> Void, in core: AlasCoreContext
    ) async -> Result<Worktree, ACPSessionOrchestrationCoordinator.WorktreeCreationError>
    /// A delegated session's parent was recorded or loaded.
    func delegatedSessionParentsChanged()
    /// Why a Workspace checkout keeps `worktree` from being deleted on its
    /// own; nil when none does.
    func workspaceDeletionRefusal(for worktree: Worktree) -> String?
    /// Whether an editor holds unsaved changes in `worktree`.
    func hasUnsavedEditorChanges(in worktree: Worktree) -> Bool
    /// The path a renamed file had before, in a provider review, for the
    /// providers that publish comments against it.
    func providerReviewOriginalPath(_ session: ReviewDraftSessionID, path: String, in core: AlasCoreContext) async -> String?
    /// An agent replied to a review comment on `worktree`, which raises
    /// attention for the user.
    func reviewReplyAdded(_ reply: ReviewCommentReply, to comment: ReviewDraftComment, in worktree: Worktree)
    /// Whether script `scriptKey`'s run console is hidden in `worktreeID`;
    /// nil when no console of it is open.
    func runConsoleIsHidden(scriptKey: String, worktreeID: String) -> Bool?
    /// Whether `alas notify` is relayed to the host's subscribers, such as
    /// paired Macs, rather than shown as a banner here.
    var relaysNotices: Bool { get }
    /// Whether paired Macs may stage, commit and sync this host's worktrees;
    /// an app host keeps those to the user at it.
    var servesWorktreeGit: Bool { get }
    /// Summarize Session for live agent session `sessionID`, as the app's
    /// on-device model writes it.
    func sessionRecap(sessionID: String, in core: AlasCoreContext) async throws -> HostSessionRecap
}

extension AlasHostEnvironment {
    public func sessionRecap(sessionID: String, in core: AlasCoreContext) async throws -> HostSessionRecap {
        throw HostError.invalidRequest(reason: "This host does not summarize sessions.")
    }

    public func providerReviewOriginalPath(_ session: ReviewDraftSessionID, path: String, in core: AlasCoreContext) async -> String? {
        await core.providerReviewOriginalPath(session, path: path)
    }

    /// A host with no editors has no unsaved changes to refuse.
    public func quiesceWorktree(_ worktree: Worktree, refusingUnsavedEdits: Bool, in core: AlasCoreContext) async throws {
        try await quiesceWorktree(worktree, in: core)
    }

    public func quiesceWorktree(_ worktree: Worktree, in core: AlasCoreContext) async throws {
        await core.disposeSessionManager(owner: .worktree(worktree.id))
    }

    public func checkpointRecoveryBlocksRemoval(_ worktree: Worktree, in core: AlasCoreContext) async -> Bool {
        await core.hasPendingCheckpointRecovery(worktree)
    }

    public func launchWorktreeCleanup(_ ticket: WorktreeTrashCleanupTicket) throws {
        try WorktreeTrashCleaner.launch(ticket)
    }

    public func refreshProjectWorktrees(_ projectID: String, in core: AlasCoreContext) async throws -> Bool {
        try await core.projects.refreshWorktrees(projectId: projectID)
    }

    public var repoHookLoader: RepoHookLoader { RepoHookLoader() }

    public var repoHookPrompter: RepoHookPrompter { .skipping }

    public func globalTerminalConfig() -> AppConfig.Terminal { AppConfig.defaults.terminal }

    public func configuration() -> AppConfig { AppConfig.defaults }

    /// The built-in agents in their default state; a headless host does not
    /// detect what is installed.
    public func enabledAgents() -> [AgentDefinition] {
        AgentConfiguredCatalog.enabled(builtinState: AppConfig.defaults.agents.builtinState, customs: [])
    }

    public var modelCatalog: ACPAgentModelCatalog? { nil }

    /// A fresh index; a host that keeps one shares it instead.
    public var fileIndex: FileIndex { FileIndex() }

    /// None: the headless host links no tree-sitter grammars.
    public var symbolIndex: WorktreeSymbolIndex? { nil }

    public func agent(id: String) -> AgentDefinition? {
        AgentConfiguredCatalog.all(builtinState: AppConfig.defaults.agents.builtinState, customs: []).first { $0.id == id }
    }

    public func terminalSessionOwner(_ sessionID: String) -> SessionOwnerID? { nil }

    public func workspaceCheckout(id: UUID) -> WorkspaceCheckout? { nil }

    public func workspaceName(id: UUID) -> String? { nil }

    public func worktreeExplanation(for worktree: Worktree, in project: ProjectConfig) -> String? { nil }

    public func projectIconSystemSymbol(named name: String) -> String? { nil }

    public var workspaceRemoteTransport: WorkspaceRemoteTransport { WorkspaceRemoteTransport() }

    public var instanceID: String { HostInstance.id }

    public func agentAvailability(in worktree: Worktree, core: AlasCoreContext) async -> AgentAvailabilityState {
        .available(enabledAgents())
    }

    public func createDelegatedWorktree(
        projectID: String, branch: String, base: String?,
        recordDestination: @MainActor (URL) async throws -> Void, in core: AlasCoreContext
    ) async -> Result<Worktree, ACPSessionOrchestrationCoordinator.WorktreeCreationError> {
        // A peer's creation path: startup scripts run without prompting.
        let worktrees = WorktreesAPI(core: core)
        let prepared: PreparedWorktreeCreation
        do {
            prepared = try await worktrees.prepareCreate(projectID: projectID, branch: branch, base: base, caller: .cli)
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
        do {
            try await recordDestination(prepared.request.destination)
        } catch {
            return .failure(.init(message: "Could not record the worktree destination."))
        }
        do {
            return .success(try await worktrees.create(prepared.request, caller: .cli))
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    public func delegatedSessionParentsChanged() {}

    public func workspaceDeletionRefusal(for worktree: Worktree) -> String? { nil }

    public func hasUnsavedEditorChanges(in worktree: Worktree) -> Bool { false }

    public func reviewReplyAdded(_ reply: ReviewCommentReply, to comment: ReviewDraftComment, in worktree: Worktree) {}

    public func runConsoleIsHidden(scriptKey: String, worktreeID: String) -> Bool? { nil }

    public var relaysNotices: Bool { false }

    public var servesWorktreeGit: Bool { false }

    /// Ends the checkout's agent sessions, as a removal ends a worktree's.
    public func stopWorkspaceCheckoutSessions(_ checkout: WorkspaceCheckout, in core: AlasCoreContext) async throws {
        await core.disposeSessionManager(owner: .workspaceCheckout(checkout.id, checkout.executionLocation))
    }

    public func resolveWorkspaceRepoHook(_ request: WorkspaceRepoHookRequest) async throws -> String? { nil }

    public var runLauncher: any RunLauncher { HeadlessRunLauncher.shared }

    /// A worktree's own restore journals decide; a checkout has none of its own.
    public func checkpointRecoveryBlocksSessions(owner: SessionOwnerID, in core: AlasCoreContext) async -> Bool {
        guard case .worktree(let worktreeID) = owner else { return false }
        guard let worktree = core.projects.worktreesByProject.values.lazy.flatMap({ $0 }).first(where: { $0.id == worktreeID }) else {
            return true
        }
        return await core.hasPendingCheckpointRecovery(worktree)
    }

    public func admitsAgent(_ agentID: String, remoteHost: String?) -> Bool {
        ACPLaunchCatalog.specs.contains { $0.agentID == agentID }
    }

    /// A headless host's teardown removes the owner's manager at once, which
    /// creation checks on its own.
    public func admitsSessionCreation(owner: SessionOwnerID, in core: AlasCoreContext) -> Bool { true }

    /// Local worktrees only: a remote project's agent runs on its host,
    /// which only the app reaches.
    public func sessionManager(for worktree: Worktree, in core: AlasCoreContext) throws -> ACPSessionManager {
        guard core.projects.projects.first(where: { $0.id == worktree.projectId })?.host == nil else {
            throw SessionRefusal.ownerUnavailable(reason: "Sessions in remote worktrees start from the app.")
        }
        return try core.sessionManager(for: worktree)
    }

    public func sessionManager(forCheckout checkout: WorkspaceCheckout, in core: AlasCoreContext) async throws -> ACPSessionManager {
        try core.sessionManager(forCheckout: checkout)
    }
}

/// A host without a UI: every requirement keeps its default.
public final class HeadlessHostEnvironment: AlasHostEnvironment {
    public let fileIndex = FileIndex()
    /// The profile's settings, as its `app.json` has them; the defaults
    /// when it has none.
    public let config: AppConfig
    /// The models agents advertised, kept in the profile.
    public let modelCatalog: ACPAgentModelCatalog?

    public init(configuration: AppConfig = .defaults) {
        config = configuration
        modelCatalog = ACPAgentModelCatalog()
    }

    /// The launcher a host installs to run scripts in its consoles. Weak, so
    /// the environment doesn't own the launcher's lifetime.
    @_spi(AppHost) public weak var runLauncherOverride: (any RunLauncher)?

    public var runLauncher: any RunLauncher { runLauncherOverride ?? HeadlessRunLauncher.shared }

    /// Nobody sees a banner on a host without a UI.
    public var relaysNotices: Bool { true }

    /// Nobody is at a headless host's Mac to commit there.
    public var servesWorktreeGit: Bool { true }

    public func configuration() -> AppConfig { config }

    public func globalTerminalConfig() -> AppConfig.Terminal { config.terminal }

    /// The configured agents that are turned on: built-ins in the profile's
    /// state, then its own and its registry installs. A headless host does
    /// not detect which built-ins are installed.
    public func enabledAgents() -> [AgentDefinition] {
        AgentConfiguredCatalog.enabled(builtinState: config.agents.builtinState, customs: config.agents.userAgents)
    }

    public func agent(id: String) -> AgentDefinition? {
        AgentConfiguredCatalog.all(builtinState: config.agents.builtinState, customs: config.agents.userAgents).first { $0.id == id }
    }

    /// Only an agent the profile turned on, with a launch spec, and on a
    /// remote host one that can run there, as the app admits agents.
    public func admitsAgent(_ agentID: String, remoteHost: String?) -> Bool {
        guard ACPLaunchCatalog.specs.contains(where: { $0.agentID == agentID }),
              let agent = enabledAgents().first(where: { $0.id == agentID })
        else { return false }
        return remoteHost == nil || agent.canRunOnRemoteHost
    }
}

/// This process, as a host instance; one that keeps its own id says so.
enum HostInstance {
    static let id = UUID().uuidString
}
