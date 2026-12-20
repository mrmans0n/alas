import Foundation
import Observation

/// Paired Macs' worktrees, followed over the host channel of each online
/// peer that serves it (`host.v1` and `host.events.v1`). Peers without it
/// keep the session-derived grouping.
@MainActor
@Observable
final class NativePeerHosts {
    /// Visible worktrees by peer `serverId`. A key exists only for a peer
    /// whose channel holds a snapshot.
    private(set) var worktrees: [String: [PeerHostWorktree]] = [:]
    /// Archived worktrees, keyed like `worktrees`.
    private(set) var archivedWorktrees: [String: [PeerHostWorktree]] = [:]
    /// Each peer's latest run per (worktree, script), keyed like `worktrees`.
    private(set) var runs: [String: [RunRecord]] = [:]
    /// Each peer's shepherd pills by session id, keyed like `worktrees`.
    private(set) var shepherds: [String: [String: HostSessionShepherd]] = [:]
    private(set) var delegatedFromNames: [String: [String: String]] = [:]
    /// Each peer's followed worktrees' review statuses by worktree id, keyed like `worktrees`.
    private(set) var reviewStatuses: [String: [String: ReviewLoopSnapshot]] = [:]
    /// Each peer's count of `reviewsChanged` by worktree id, keyed like
    /// `worktrees`, for a review view to read again on.
    private(set) var reviewRevisions: [String: [String: Int]] = [:]
    /// Each peer's count of subscriptions, by `serverId`: bumped when its
    /// channel subscribes again, so a view reads again after a reconnect
    /// whose missed events no revision records.
    private(set) var subscriptions: [String: Int] = [:]
    @ObservationIgnored private var subscribed: Set<String> = []
    /// Changes each time the git target's follow is sent: for a new target,
    /// and on a channel subscribed again, whose events do not repeat an
    /// unchanged status. Nil until sent.
    private(set) var gitFollowKey: String?
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// Fired with the peer's `serverId` when its runs changed, so a run's
    /// console can be listed without waiting for the next poll.
    @ObservationIgnored var onRunsChanged: (@MainActor (_ serverId: String) -> Void)?

    /// Fired with the peer's `serverId` when it has delegation outcomes waiting to be collected.
    @ObservationIgnored var onDelegationOutboxChanged: (@MainActor (_ serverId: String) -> Void)?

    /// Fired with the peer's `serverId` when its channel becomes subscribed, so a
    /// collect sent then cannot miss the event that follows, and when it is dropped.
    @ObservationIgnored var onAvailabilityChanged: (@MainActor (_ serverId: String) -> Void)?

    private let sendPortForward: @MainActor (_ serverId: String, PeerPortForwardRequest) -> Void
    private let supports: @MainActor (_ serverId: String, _ capability: String) -> Bool
    let confirm: @MainActor (PeerWorktreeRemoval.Confirmation, _ peerName: String) async -> Bool
    let showError: @MainActor (_ title: String, _ message: String) -> Void
    /// Shows a notice a peer's agent sent, with the peer's server id.
    private let notice: @MainActor (_ serverId: String, HostNotice) -> Void
    /// Shows a notice about one of a peer's worktrees, with the peer's server id.
    private let worktreeNotice: @MainActor (_ serverId: String, HostWorktreeNotice) -> Void
    /// The peers' channels; this follows them and derives its state.
    let channels: PeerHostChannels
    /// The worktree whose review status is followed, and whether its channel's
    /// current subscription was sent the follow.
    @ObservationIgnored private var gitFollow: GitFollow?
    @ObservationIgnored private var gitFollowSent = false
    @ObservationIgnored private var gitFollowSends = 0
    /// The host files followed, by peer, worktree and path.
    @ObservationIgnored private var fileFollows: [FileFollowKey: FileFollow] = [:]
    /// Run endpoint forwards, by peer and run. A forward lives while its run
    /// is `.running` and its peer stays online: a reconnect starts clean.
    @ObservationIgnored private var forwards: [ForwardKey: Forward] = [:]
    /// Told of each forward that stops, so a preview showing it can close.
    @ObservationIgnored var onForwardStopped: (@MainActor (ForwardKey) -> Void)?

    init(
        /// Sends over the channels this makes when none are passed.
        send: @escaping @MainActor (_ serverId: String, HostClientMessage) -> Void = { _, _ in },
        sendPortForward: @escaping @MainActor (_ serverId: String, PeerPortForwardRequest) -> Void = { _, _ in },
        supports: @escaping @MainActor (_ serverId: String, _ capability: String) -> Bool,
        confirm: @escaping @MainActor (PeerWorktreeRemoval.Confirmation, _ peerName: String) async -> Bool = { _, _ in false },
        showError: @escaping @MainActor (_ title: String, _ message: String) -> Void = { _, _ in },
        notice: @escaping @MainActor (_ serverId: String, HostNotice) -> Void = { _, _ in },
        worktreeNotice: @escaping @MainActor (_ serverId: String, HostWorktreeNotice) -> Void = { _, _ in },
        channels: PeerHostChannels? = nil,
        timeout: Duration = PeerHostChannel.defaultTimeout
    ) {
        self.sendPortForward = sendPortForward
        self.supports = supports
        self.confirm = confirm
        self.showError = showError
        self.notice = notice
        self.worktreeNotice = worktreeNotice
        self.channels = channels ?? PeerHostChannels(timeout: timeout, supports: supports, send: send)
        self.channels.onChannelMade = { [weak self] in self?.channelMade($0, $1) }
        self.channels.onChannelChanged = { [weak self] in self?.channelChanged($0, $1) }
        self.channels.onChannelDropped = { [weak self] in self?.onAvailabilityChanged?($0) }
    }

    /// Reconciles with the peers whose links currently carry sessions.
    func peersChanged(online: Set<String>) {
        channels.peersChanged(online: online)
        stopForwards { !online.contains($0.serverId) || !self.channels.serves($0.serverId) }
    }

    func receive(serverId: String, _ message: HostServerMessage) {
        channels.receive(serverId: serverId, message)
    }

    func stop() {
        channels.stop()
        worktrees = [:]
        archivedWorktrees = [:]
        runs = [:]
        shepherds = [:]
        delegatedFromNames = [:]
        reviewStatuses = [:]
        reviewRevisions = [:]
        subscribed = []
        gitFollowSent = false
        fileFollows = [:]
        stopForwards()
    }

    /// Whether `serverId`'s worktrees can be read over its host channel.
    func canRead(serverId: String) -> Bool {
        channels.channel(for: serverId)?.isSubscribed == true && supports(serverId, HostProtocolCapability.worktreesReadV1)
    }

    /// Whether `serverId` serves `HostWorktreeRead.fileBytes`, for previews.
    func servesFileBytes(serverId: String) -> Bool {
        canRead(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesFileBytesV1)
    }

    /// Whether `serverId`'s `fileBytes` also reads stash, checkpoint and range sides.
    func servesImageRevisions(serverId: String) -> Bool {
        servesFileBytes(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesFileBytesV2)
    }

    /// Whether `serverId`'s `fileBytes` also reads pull and merge request review sides.
    func servesProviderReviewImages(serverId: String) -> Bool {
        servesFileBytes(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesFileBytesV3)
    }

    /// Whether `serverId` serves `HostWorktreeRead.fileHistory`.
    func servesFileHistory(serverId: String) -> Bool {
        canRead(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesFileHistoryV1)
    }

    /// The reply a session in `worktree` would get for `read`. Nil when the
    /// host cannot be read, refused, or did not answer in time.
    func supportsTranscriptImages(serverId: String) -> Bool {
        canRead(serverId: serverId) && supports(serverId, HostProtocolCapability.transcriptImagesV1)
    }

    func read(_ read: HostWorktreeRead, in worktree: PeerHostWorktree, serverId: String) async -> RemoteServerMessage? {
        guard canRead(serverId: serverId), let channel = channels.channel(for: serverId) else { return nil }
        guard case .worktreeRead(let reply) = await channel.request(.readWorktree(worktree: Self.ref(worktree), read: read)) else {
            return nil
        }
        return reply
    }

    /// Whether `serverId` serves its worktrees' Run tab.
    func servesRuns(serverId: String) -> Bool {
        runs[serverId] != nil && supports(serverId, HostProtocolCapability.runsScriptsV1)
    }

    /// The scripts `worktree`'s Run tab lists on the host. Nil when the host
    /// does not serve runs, refused, or did not answer.
    func runScripts(in worktree: PeerHostWorktree, serverId: String) async -> [HostRunScript]? {
        guard servesRuns(serverId: serverId), let channel = channels.channel(for: serverId) else { return nil }
        guard case .runScripts(let scripts) = await channel.request(.listRunScripts(worktree: Self.ref(worktree))) else { return nil }
        return scripts
    }

    func perform(
        _ command: PeerRuns.Command, on row: PeerRuns.Row, in worktree: PeerHostWorktree, serverId: String
    ) async -> PeerRuns.Reply {
        guard servesRuns(serverId: serverId), let channel = channels.channel(for: serverId) else {
            return .refused(title: "Run Script Failed", message: FederatedSessionsProvider.peerUnavailableMessage)
        }
        return await PeerRuns.perform(command, on: row, in: Self.ref(worktree)) { await channel.request($0) }
    }

    /// Whether `serverId` forwards its runs' loopback endpoints to this Mac.
    func servesForward(serverId: String) -> Bool {
        servesRuns(serverId: serverId) && supports(serverId, PeerPortForwardCapability.v1)
    }

    /// The local URL that reaches `runID`'s loopback `endpoint` on the host,
    /// through its forward, started on first use. Nil, with the error shown,
    /// when the forward can't start.
    func forwardedEndpoint(_ endpoint: URL, runID: String, serverId: String) async -> URL? {
        guard servesForward(serverId: serverId), isRunning(runID, serverId: serverId) else {
            showError("Open Failed", "This run is no longer running on the host.")
            return nil
        }
        let key = ForwardKey(serverId: serverId, runID: runID)
        forwards[key]?.refusalShown = false
        let forward = forwards[key] ?? startForward(key, endpoint: endpoint)
        do {
            let url = try await forward.url.value
            // Stopped while starting: its run or its peer went away.
            guard forwards[key]?.token == forward.token else { return nil }
            return url
        } catch {
            if forwards[key]?.token == forward.token { stopForwards { $0 == key } }
            // A forward stopped while starting was stopped on purpose.
            switch error as? PeerPortForwarder.StartError {
            case .stopped: break
            case .invalidEndpoint: showError("Open Failed", "\(endpoint.absoluteString) names no port to forward.")
            case nil: showError("Open Failed", "Couldn't listen for \(endpoint.absoluteString) on this Mac: \(error.localizedDescription)")
            }
            return nil
        }
    }

    /// Hands a host's forward event to its forwards; each ignores streams it didn't open.
    func receive(serverId: String, _ event: PeerPortForwardEvent) {
        for (key, forward) in forwards where key.serverId == serverId {
            forward.forwarder.receive(event)
        }
    }

    /// Stops the forwards `matching` selects, every one by default.
    func stopForwards(matching: (ForwardKey) -> Bool = { _ in true }) {
        for (key, forward) in forwards where matching(key) {
            forwards[key] = nil
            forward.forwarder.stop()
            onForwardStopped?(key)
        }
    }

    func isRunning(_ runID: String, serverId: String) -> Bool {
        runs[serverId]?.contains { $0.id == runID && $0.status == .running } == true
    }

    /// Shows the first refusal since the last Open, as a browser opens
    /// several connections at once. A run the host no longer runs ends the
    /// forward, so the next Open starts afresh.
    private func forwardRefused(_ key: ForwardKey, message: String) {
        let first = forwards[key]?.refusalShown == false
        if message == PeerPortForwardHost.notRunningMessage {
            stopForwards { $0 == key }
        } else {
            forwards[key]?.refusalShown = true
        }
        if first { showError("Open Failed", message) }
    }

    private func startForward(_ key: ForwardKey, endpoint: URL) -> Forward {
        let token = UUID()
        let onRefused: @Sendable (String) -> Void = { [weak self] message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.forwards[key]?.token == token else { return }
                    self.forwardRefused(key, message: message)
                }
            }
        }
        let forwarder = PeerPortForwarder(runID: key.runID, endpoint: endpoint, onRefused: onRefused) { [weak self] request in
            // The main queue keeps the forwarder's order, and a stopped
            // forward's late requests never reach a newer connection.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.forwards[key]?.token == token else { return }
                    self.sendPortForward(key.serverId, request)
                }
            }
        }
        let forward = Forward(token: token, forwarder: forwarder, url: Task { try await forwarder.start() })
        forwards[key] = forward
        return forward
    }

    private static func ref(_ worktree: PeerHostWorktree) -> WorktreeRef {
        WorktreeRef(projectID: worktree.snapshot.worktree.projectId, path: worktree.snapshot.worktree.path.path)
    }

    /// Archive and Delete for `worktree`, only on a host that serves them.
    func controls(for worktree: PeerHostWorktree, serverId: String) -> PeerWorktreeControls {
        worktree.controls(lifecycleSupported: supports(serverId, HostProtocolCapability.worktreesLifecycleV1))
    }

    func archive(_ worktree: PeerHostWorktree, serverId: String, peerName: String) {
        remove(worktree, .archive, failureTitle: "Archive Failed", serverId: serverId, peerName: peerName)
    }

    func delete(_ worktree: PeerHostWorktree, keepBranch: Bool, deleteBranchIfMerged: Bool, serverId: String, peerName: String) {
        remove(
            worktree, .delete(keepBranch: keepBranch, deleteBranchIfMerged: deleteBranchIfMerged),
            failureTitle: "Delete Failed", serverId: serverId, peerName: peerName
        )
    }

    /// Whether `serverId` unarchives its archived worktrees.
    func canUnarchive(serverId: String) -> Bool {
        channels.channel(for: serverId) != nil && supports(serverId, HostProtocolCapability.worktreesLifecycleV1)
    }

    /// The host's events then move the row back; only a refusal is shown here.
    func unarchive(_ worktree: PeerHostWorktree, serverId: String) {
        guard canUnarchive(serverId: serverId), let channel = channels.channel(for: serverId) else { return }
        let showError = showError
        Task {
            if case .failure(let error) = await channel.request(.unarchiveWorktree(worktree: Self.ref(worktree))) {
                showError("Unarchive Failed", PeerWorktreeRemoval.message(for: error))
            }
        }
    }

    /// Whether `serverId` archives its sessions.
    func canArchiveSessions(serverId: String) -> Bool {
        channels.channel(for: serverId) != nil && supports(serverId, HostProtocolCapability.sessionsV1)
    }

    /// Archives host session `sessionID`. The host's next session list then
    /// drops its tab; only a refusal is shown here.
    func archiveSession(_ sessionID: String, serverId: String) {
        guard canArchiveSessions(serverId: serverId), let channel = channels.channel(for: serverId) else { return }
        let showError = showError
        Task {
            switch await channel.request(.archiveSession(sessionID: sessionID)) {
            case .done:
                break
            case .failure(.session(.notWriter)):
                showError("Archive Failed", "Another device is driving this session.")
            case .failure(.session(.notFound)):
                showError("Archive Failed", "The host no longer lists this session.")
            case .failure(let error):
                showError("Archive Failed", PeerWorktreeRemoval.message(for: error))
            default:
                showError("Archive Failed", "The host sent an unexpected reply.")
            }
        }
    }

    /// Whether `serverId` lists the files git ignores or excludes when a file listing asks for them.
    func servesIgnoredFiles(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.filesIgnoredV1)
    }

    /// Whether `serverId` pages a worktree's older commits.
    func servesCommitHistory(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.worktreesHistoryV1)
    }

    /// Whether `serverId` compares changes against a base branch a peer names.
    func servesComparisonBase(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.changesBaseV1)
    }

    /// Whether `serverId` answers a prompt once it has taken it, so a
    /// follow-up's delivery shows before the agent's turn ends.
    func canSubmitPrompts(serverId: String) -> Bool {
        channels.channel(for: serverId) != nil && supports(serverId, HostProtocolCapability.sessionsSubmitV1)
    }

    /// Sends `prompt` to host session `sessionID` as its next turn, or queues
    /// it behind the running one. True once the host has taken it.
    func submitPrompt(_ prompt: String, to sessionID: String, serverId: String) async -> Bool {
        guard canSubmitPrompts(serverId: serverId), let channel = channels.channel(for: serverId) else { return false }
        if case .done = await channel.request(.submitPrompt(sessionID: sessionID, prompt: prompt)) { return true }
        return false
    }

    func canShepherd(serverId: String) -> Bool {
        channels.channel(for: serverId) != nil && supports(serverId, HostProtocolCapability.shepherdsV1)
    }

    /// Ships, resumes or stops host session `sessionID`'s shepherd. The
    /// host's next session list then updates its pill; only a refusal is shown here.
    func shepherd(_ sessionID: String, action: HostShepherdAction, serverId: String) {
        guard canShepherd(serverId: serverId), let channel = channels.channel(for: serverId) else { return }
        let title = switch action {
        case .ship: "Ship Failed"
        case .resume: "Resume Failed"
        case .stop: "Stop Shepherding Failed"
        case .enableAutoFix, .disableAutoFix, .enableAutoMerge, .disableAutoMerge: "Shepherd Change Failed"
        }
        let showError = showError
        Task {
            switch await channel.request(.shepherdSession(sessionID: sessionID, action: action)) {
            case .done:
                break
            case .failure(.session(.notWriter)):
                showError(title, "Another device is driving this session.")
            case .failure(.session(.notFound)):
                showError(title, "The host no longer lists this session.")
            case .failure(let error):
                showError(title, PeerWorktreeRemoval.message(for: error))
            default:
                showError(title, "The host sent an unexpected reply.")
            }
        }
    }

    /// Project `projectId`'s gg mode on a host that lets a Mac change it; nil
    /// for a folder or SSH project, whose worktrees are never stacks.
    func ggMode(projectId: String, serverId: String) -> GGProjectMode? {
        guard channels.channel(for: serverId) != nil, supports(serverId, HostProtocolCapability.projectsGGModeV1),
              let project = worktrees[serverId]?.first(where: { $0.project.id == projectId })?.project,
              project.kind != .folder, project.host == nil else { return nil }
        return project.ggMode ?? .auto
    }

    /// Whether `worktree`'s creation failed on a host that retries it.
    func canRetryCreate(_ worktree: PeerHostWorktree, serverId: String) -> Bool {
        guard case .createFailed = worktree.snapshot.operation else { return false }
        return channels.channel(for: serverId) != nil && supports(serverId, HostProtocolCapability.worktreesRetryCreateV1)
    }

    /// Creates `worktree` again from what it failed with; the host's worktree
    /// events update its row, and only a refusal is shown here.
    func retryCreate(_ worktree: PeerHostWorktree, serverId: String) {
        guard let channel = channels.channel(for: serverId) else { return }
        let showError = showError
        Task {
            switch await channel.request(.retryCreateWorktree(worktree: Self.ref(worktree)), timeout: .seconds(300)) {
            case .worktree:
                break
            case .failure(let error):
                showError("Worktree Not Created", PeerWorktreeRemoval.message(for: error))
            default:
                showError("Worktree Not Created", "The host sent an unexpected reply.")
            }
        }
    }

    /// The host's next project event then updates the menu; only a refusal is shown here.
    func setGGMode(_ mode: GGProjectMode, projectId: String, serverId: String) {
        guard let channel = channels.channel(for: serverId) else { return }
        let showError = showError
        Task {
            switch await channel.request(.setProjectGGMode(projectID: projectId, mode: mode)) {
            case .done:
                break
            case .failure(let error):
                showError("Stacked Diffs Mode Not Changed", PeerWorktreeRemoval.message(for: error))
            default:
                showError("Stacked Diffs Mode Not Changed", "The host sent an unexpected reply.")
            }
        }
    }

    /// `worktree`'s own gg mode on a host that lets a Mac change it; nil
    /// where its project's mode can't be changed either.
    func ggMode(of worktree: PeerHostWorktree, serverId: String) -> GGWorktreeMode? {
        let listed = worktree.snapshot.worktree
        guard supports(serverId, HostProtocolCapability.worktreesGGModeV1),
              ggMode(projectId: listed.projectId, serverId: serverId) != nil,
              let project = worktrees[serverId]?.first(where: { $0.project.id == listed.projectId })?.project
        else { return nil }
        return project.ggWorktreeModes?[listed.id] ?? .inherit
    }

    /// The host's next project event then updates the menu; only a refusal is shown here.
    func setGGMode(_ mode: GGWorktreeMode, of worktree: PeerHostWorktree, serverId: String) {
        guard let channel = channels.channel(for: serverId) else { return }
        let showError = showError
        Task {
            switch await channel.request(.setWorktreeGGMode(worktree: Self.ref(worktree), mode: mode)) {
            case .done:
                break
            case .failure(let error):
                showError("Stacked Diffs Mode Not Changed", PeerWorktreeRemoval.message(for: error))
            default:
                showError("Stacked Diffs Mode Not Changed", "The host sent an unexpected reply.")
            }
        }
    }

    /// Whether `worktree`'s branch can be renamed, on a host that serves it.
    func canRenameBranch(_ worktree: PeerHostWorktree, serverId: String) -> Bool {
        channels.channel(for: serverId) != nil && supports(serverId, HostProtocolCapability.worktreesRenameBranchV1)
            && worktree.canRenameBranch
    }

    /// The error message for the rename sheet; nil once renamed. The host's
    /// events then relabel the row.
    func renameBranch(_ worktree: PeerHostWorktree, to branch: String, serverId: String) async -> String? {
        guard canRenameBranch(worktree, serverId: serverId), let channel = channels.channel(for: serverId) else {
            return FederatedSessionsProvider.peerUnavailableMessage
        }
        switch await channel.request(.renameBranch(worktree: Self.ref(worktree), from: worktree.snapshot.worktree.branch, to: branch)) {
        case .done: return nil
        case .failure(let error): return PeerWorktreeRemoval.message(for: error)
        default: return "The host sent an unexpected reply."
        }
    }

    /// Whether `serverId` stages, commits, pushes and pulls its worktrees.
    func servesGit(serverId: String) -> Bool {
        worktrees[serverId] != nil && channels.channel(for: serverId)?.isSubscribed == true
            && supports(serverId, HostProtocolCapability.worktreesGitV1)
    }

    /// The error message for `change`; nil once done.
    func mutate(_ change: HostWorktreeChange, in worktree: PeerHostWorktree, serverId: String) async -> String? {
        let served = servesGit(serverId: serverId) && change.capability.map { supports(serverId, $0) } != false
        // A pull is a fetch then a rebase, each bounded at 30 s on the host.
        let request = HostRequest.mutateWorktree(
            worktree: Self.ref(worktree), branch: worktree.snapshot.worktree.branch, change: change
        )
        let result = await answer(
            request, served: served, serverId: serverId, timeout: .seconds(120),
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            notFound: Self.checkpointGone
        ) { if case .done = $0 { () } else { nil } }
        switch result {
        case .success: return nil
        case .failure(let error): return error.message
        }
    }

    /// What the host suggests `worktree`'s commit message from; nil when it cannot say.
    func commitMessageInput(in worktree: PeerHostWorktree, serverId: String) async -> CommitMessageSuggestionInput? {
        guard servesGit(serverId: serverId), let channel = channels.channel(for: serverId),
              case .commitMessageInput(let input) = await channel.request(.commitMessageInput(worktree: Self.ref(worktree)))
        else { return nil }
        return input
    }

    /// `worktree`'s review status, read again on the host. Nil for none, and
    /// for a refusal or no answer.
    func reviewStatus(in worktree: PeerHostWorktree, serverId: String) async -> ReviewLoopSnapshot? {
        guard servesGit(serverId: serverId), let channel = channels.channel(for: serverId),
              case .reviewStatus(let snapshot) = await channel.request(.reviewStatus(worktree: Self.ref(worktree)))
        else { return nil }
        return snapshot
    }

    /// `worktree`'s gg stack by the host's settings, its pull requests read
    /// again with `refresh`. Nil from a host that doesn't serve it, or no answer.
    func ggStack(in worktree: PeerHostWorktree, refresh: Bool, serverId: String) async -> HostGGStackRead? {
        guard servesGit(serverId: serverId), supports(serverId, HostProtocolCapability.worktreesGGStackV1),
              let channel = channels.channel(for: serverId),
              case .ggStack(let read) = await channel.request(.ggStack(worktree: Self.ref(worktree), refresh: refresh))
        else { return nil }
        return read
    }

    /// Whether `serverId` runs Sync, Rebase, Continue and Abort on its worktrees' gg stacks.
    func servesGGStackActions(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesGGStackActionsV1)
    }

    /// Runs `action` on the stack named `stackName`. Nil once it ran, else
    /// why not, which is shown as an alert unless `alertsOnFailure` is false.
    func runGGStackAction(
        _ action: HostGGStackAction, stackName: String, in worktree: PeerHostWorktree, serverId: String,
        alertsOnFailure: Bool = true
    ) async -> String? {
        guard servesGGStackActions(serverId: serverId) else { return "The host doesn't run gg actions." }
        let title = switch action {
        case .sync: "Sync Failed"
        case .rebase: "Rebase Failed"
        case .continueOperation: "Continue Failed"
        case .abortOperation: "Abort Failed"
        case .amendCurrent: "Amend Failed"
        case .absorbStaged: "Absorb Failed"
        }
        return await ggStackRequestFailure(
            .ggStackAction(worktree: Self.ref(worktree), stackName: stackName, action: action),
            title: title, alerts: alertsOnFailure, serverId: serverId
        )
    }

    /// Whether `serverId` amends and absorbs staged changes into its worktrees' gg stacks.
    func servesGGStackStaged(serverId: String) -> Bool {
        servesGGStackActions(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesGGStackStagedV1)
    }

    /// Whether `serverId` lands and reorders its worktrees' gg stacks.
    func servesGGStackLand(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesGGStackLandV1)
    }

    /// Lands the stack named `stackName` up to and including the entry
    /// `through`, while the entries it merges are still `scope`.
    func landGGStack(
        stackName: String, through: String, scope: [String], in worktree: PeerHostWorktree, serverId: String
    ) async -> Bool {
        guard servesGGStackLand(serverId: serverId) else { return false }
        let request = HostRequest.ggStackLand(worktree: Self.ref(worktree), stackName: stackName, through: through, scope: scope)
        return await runGGStackRequest(request, title: "Land Failed", serverId: serverId)
    }

    /// Reorders the stack named `stackName` to `order`, GG IDs bottom first.
    func reorderGGStack(stackName: String, order: [String], in worktree: PeerHostWorktree, serverId: String) async -> Bool {
        guard servesGGStackLand(serverId: serverId) else { return false }
        return await runGGStackRequest(
            .ggStackReorder(worktree: Self.ref(worktree), stackName: stackName, order: order), title: "Reorder Failed", serverId: serverId
        )
    }

    private func runGGStackRequest(_ request: HostRequest, title: String, serverId: String) async -> Bool {
        await ggStackRequestFailure(request, title: title, alerts: true, serverId: serverId) == nil
    }

    /// Nil once `request` ran, else why not, shown as an alert under `title` when `alerts`.
    private func ggStackRequestFailure(_ request: HostRequest, title: String, alerts: Bool, serverId: String) async -> String? {
        guard let channel = channels.channel(for: serverId) else { return "The host is offline." }
        // gg pushes, merges and talks to the code host: far longer than a read.
        let message: String
        switch await channel.request(request, timeout: .seconds(600)) {
        case .done:
            return nil
        case .failure(let error):
            message = PeerWorktreeRemoval.message(for: error)
        default:
            message = "The host sent an unexpected reply."
        }
        if alerts { showError(title, message) }
        return message
    }

    /// Whether `serverId` lists, shows and changes its worktrees' stashes.
    func servesStash(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesStashV1)
    }

    /// Whether `serverId` continues, skips and aborts its worktrees' git
    /// operations, resolves their conflicts, and cherry-picks and reverts.
    func servesOperations(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesOperationsV1)
    }

    /// Whether `serverId` merges a branch into its worktrees and rebases them onto one.
    func servesIntegrate(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesIntegrateV1)
    }

    /// Whether `serverId` reads its worktrees' branches against their upstreams.
    func servesUpstream(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesUpstreamV1)
    }

    /// `worktree`'s branch against its upstream, in a local row's shape:
    /// `.some(nil)` for a branch without one, nil for a refusal or no answer.
    func upstreamStatus(of worktree: PeerHostWorktree, serverId: String) async -> WorktreeUpstreamStatus?? {
        guard servesUpstream(serverId: serverId), let channel = channels.channel(for: serverId),
              case .upstreamStatus(let status) = await channel.request(.upstreamStatus(worktree: Self.ref(worktree)))
        else { return nil }
        return .some(status.map { WorktreeUpstreamStatus(ahead: $0.ahead, behind: $0.behind, upstreamRef: $0.ref) })
    }

    /// Whether `serverId` searches its worktrees' files for the search dialog.
    func servesSearch(serverId: String) -> Bool {
        canRead(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesSearchV1)
    }

    /// Up to `count` of `worktree`'s commits before `before`, newest first, and with `comparisonRef`
    /// how many of them, first, are still ahead of it. Nil for a refusal or no answer.
    func olderCommits(
        before: String, count: Int, comparisonRef: String? = nil, skip: Int? = nil,
        in worktree: PeerHostWorktree, serverId: String
    ) async -> (commits: [CommitInfo], aheadCount: Int)? {
        guard servesCommitHistory(serverId: serverId), let channel = channels.channel(for: serverId),
              case .commits(let commits, let aheadCount) = await channel.request(
                  .olderCommits(
                      worktree: Self.ref(worktree), before: before, count: count, comparisonRef: comparisonRef, skip: skip))
        else { return nil }
        return (commits, aheadCount ?? 0)
    }

    /// `worktree`'s files best matching `query`, ranked by the host. Nil for a refusal or no answer.
    func searchFiles(_ query: String, in worktree: PeerHostWorktree, serverId: String) async -> [HostFileMatch]? {
        guard servesSearch(serverId: serverId), let channel = channels.channel(for: serverId),
              case .fileMatches(let matches) = await channel.request(.searchFiles(worktree: Self.ref(worktree), query: query))
        else { return nil }
        return matches
    }

    /// `worktree`'s lines matching `query`, and why the search stopped short. Nil for a refusal or no answer.
    func searchContent(
        _ query: String, options: HostContentSearchOptions, in worktree: PeerHostWorktree, serverId: String
    ) async -> (matches: [HostContentMatch], failure: HostContentSearchFailure?)? {
        guard servesSearch(serverId: serverId), let channel = channels.channel(for: serverId),
              case .contentMatches(let matches, let failure) = await channel.request(
                  .searchContent(worktree: Self.ref(worktree), query: query, options: options))
        else { return nil }
        return (matches, failure)
    }

    /// The repository's stashes as `worktree` lists them. Nil for a refusal or no answer.
    func stashes(in worktree: PeerHostWorktree, serverId: String) async -> [GitStash]? {
        guard servesStash(serverId: serverId), let channel = channels.channel(for: serverId),
              case .stashes(let stashes) = await channel.request(.listStashes(worktree: Self.ref(worktree)))
        else { return nil }
        return stashes
    }

    func stashFiles(
        _ stash: GitStash, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<[GitStashFile], NativePeerReviewGitClientError> {
        await answer(
            .stashFiles(worktree: Self.ref(worktree), stash: HostStashRef(stash)),
            served: servesStash(serverId: serverId), serverId: serverId, showsInvalidRequest: true
        ) { if case .stashFiles(let files) = $0 { files } else { nil } }
    }

    func stashDiff(
        _ stash: HostStashRef, path: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<HostDiff, NativePeerReviewGitClientError> {
        await answer(
            .stashDiff(worktree: Self.ref(worktree), stash: stash, path: path),
            served: servesStash(serverId: serverId), serverId: serverId, showsInvalidRequest: true
        ) { if case .diff(let diff) = $0 { diff } else { nil } }
    }

    /// Whether `serverId` shows its worktrees' commits and edits them as the commit editor does.
    func servesCommitEdit(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesCommitEditV1)
    }

    /// Commit `sha` as its editor shows it, its files capped.
    func commitDetails(
        _ sha: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<CommitDetails, NativePeerReviewGitClientError> {
        await answer(
            .commitDetails(worktree: Self.ref(worktree), sha: sha),
            served: servesCommitEdit(serverId: serverId), serverId: serverId,
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            showsInvalidRequest: true, notFound: Self.commitGone
        ) { if case .commitDetails(let details) = $0 { details } else { nil } }
    }

    /// The commit editor's copy for a commit the host no longer has.
    private static let commitGone = (what: "commit ", message: "This commit is no longer on the host. Refresh and try again.")

    /// Rewrites commit `sha` above the fold of `comparisonMode`, as the commit editor does.
    func editCommit(
        _ sha: String, _ edit: HostCommitEdit, comparisonMode: AppConfig.Changes.ChangesComparisonMode,
        in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<CommitEditResult, NativePeerReviewGitClientError> {
        let request = HostRequest.mutateWorktree(
            worktree: Self.ref(worktree), branch: worktree.snapshot.worktree.branch,
            change: .editCommit(sha: sha, edit: edit, comparisonMode: comparisonMode)
        )
        // The commits above it are replayed, each a git call on the host.
        return await answer(
            request, served: servesCommitEdit(serverId: serverId), serverId: serverId, timeout: .seconds(120),
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            notFound: Self.commitGone
        ) { if case .commitEdited(let result) = $0 { result } else { nil } }
    }

    /// Whether `serverId` stages, unstages and discards single hunks of its worktrees' diffs.
    func servesHunks(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesHunksV1)
    }

    /// Whether `serverId` lists its projects' symbols among `@` candidates.
    func listsSymbolMentions(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.mentionsSymbolsV1)
    }

    /// Whether `serverId` sends its sessions' artifact Versions to their cards.
    func servesArtifacts(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.artifacts)
    }

    /// Whether `serverId` lists, inspects, takes, deletes and restores its worktrees' checkpoints.
    func servesCheckpoints(serverId: String) -> Bool {
        servesGit(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesCheckpointsV1)
    }

    /// Whether `serverId` saves its worktrees' files, makes folders in them and reports their changes.
    func servesFiles(serverId: String) -> Bool {
        worktrees[serverId] != nil && channels.channel(for: serverId)?.isSubscribed == true
            && supports(serverId, HostProtocolCapability.worktreesFilesV1)
    }

    /// The version written. A stale version throws RemoteFileAccessError.saveConflict(current == nil ? .deleted : .changed);
    /// any other refusal throws NativePeerReviewGitClientError with the host's message.
    /// Whether `serverId` renames its worktrees' files.
    func servesFileMove(serverId: String) -> Bool {
        servesFiles(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesFilesMoveV1)
    }

    /// Moves `path` to `destination` in `worktree`, as Rename File does; the error message, nil once moved.
    func moveFile(_ path: String, to destination: String, in worktree: PeerHostWorktree, serverId: String) async -> String? {
        let result = await answer(
            .moveFile(worktree: Self.ref(worktree), path: path, destination: destination),
            served: servesFileMove(serverId: serverId), serverId: serverId, showsInvalidRequest: true
        ) { if case .done = $0 { () } else { nil } }
        if case .failure(let error) = result { return error.message }
        return nil
    }

    func writeFile(
        _ path: String, text: String, expected: WorktreeFileVersion?, in worktree: PeerHostWorktree, serverId: String
    ) async throws -> WorktreeFileVersion {
        guard servesFiles(serverId: serverId), let channel = channels.channel(for: serverId) else {
            throw NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage)
        }
        switch await channel.request(.writeFile(worktree: Self.ref(worktree), path: path, text: text, expected: expected)) {
        case .fileWritten(let version):
            return version
        case .failure(.fileChanged(let current)):
            throw RemoteFileAccessError.saveConflict(current == nil ? .deleted : .changed)
        case .failure(.invalidRequest(let reason)):
            throw NativePeerReviewGitClientError(message: reason)
        case .failure(let error):
            throw NativePeerReviewGitClientError(message: PeerWorktreeRemoval.message(for: error))
        default:
            throw NativePeerReviewGitClientError(message: "The host sent an unexpected reply.")
        }
    }

    /// The error message; nil once done.
    func createFolder(_ path: String, in worktree: PeerHostWorktree, serverId: String) async -> String? {
        let result = await answer(
            .createFolder(worktree: Self.ref(worktree), path: path), served: servesFiles(serverId: serverId), serverId: serverId,
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            showsInvalidRequest: true
        ) { if case .done = $0 { () } else { nil } }
        if case .failure(let error) = result { return error.message }
        return nil
    }

    /// Calls `onChange` with each version of `path` the host sends, and with nil after a resubscription
    /// (look again), until the returned stop runs. Returns once the host follows the file, or could not.
    /// The first follow of a file sends followFile, the last stop unfollowFile. `onRefused` hears
    /// why the host refused that follow: it would not save the file.
    func followFile(
        _ path: String, in worktree: PeerHostWorktree, serverId: String,
        onChange: @escaping @MainActor (WorktreeFileVersion?) -> Void,
        onRefused: @MainActor (String) -> Void = { _ in }
    ) async -> @MainActor () -> Void {
        // The host names the file by its normalized path in `fileChanged`.
        let key = FileFollowKey(
            serverId: serverId, worktreeID: worktree.snapshot.worktree.id,
            path: RemoteWorktreeFileAccess.normalizedRelativePath(path) ?? path
        )
        let follow = fileFollows[key] ?? FileFollow(worktree: Self.ref(worktree))
        fileFollows[key] = follow
        let id = UUID()
        follow.handlers[id] = onChange
        sendFileFollow(key, follow, nudge: false)
        if let refusal = await follow.sent?.value ?? nil { onRefused(refusal) }
        return { [weak self, weak follow] in
            guard let self, let follow, follow.handlers.removeValue(forKey: id) != nil, follow.handlers.isEmpty,
                  fileFollows[key] === follow
            else { return }
            fileFollows[key] = nil
            guard let sent = follow.sent, let channel = channels.channel(for: serverId) else { return }
            Task {
                await sent.value // an unfollow overtaking its follow would leave the file followed
                // A re-follow since then owns the host's follow (a set, not a count); its stop unfollows.
                guard self.fileFollows[key] == nil else { return }
                _ = await channel.request(.unfollowFile(worktree: follow.worktree, path: key.path))
            }
        }
    }

    /// `.peer` over `read`, `writeFile` and `followFile`; `onFollowRefused` as `followFile`'s `onRefused`.
    func hostFileBackend(
        in worktree: PeerHostWorktree, serverId: String,
        onFollowRefused: @escaping @MainActor (String) -> Void = { _ in }
    ) -> EditorRemoteBackend {
        .peer(
            read: { [weak self] path in await self?.read(.file(path: path), in: worktree, serverId: serverId) },
            write: { [weak self] path, text, expected in
                guard let self else { throw NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage) }
                return try await writeFile(path, text: text, expected: expected, in: worktree, serverId: serverId)
            },
            follow: { [weak self] path, onChange in
                await self?.followFile(path, in: worktree, serverId: serverId, onChange: onChange, onRefused: onFollowRefused) ?? {}
            }
        )
    }

    private struct FileFollowKey: Hashable {
        let serverId: String
        let worktreeID: String
        let path: String
    }

    @MainActor
    private final class FileFollow {
        let worktree: WorktreeRef
        var handlers: [UUID: @MainActor (WorktreeFileVersion?) -> Void] = [:]
        /// The current subscription's followFile, once sent; answers the host's refusal, if any.
        var sent: Task<String?, Never>?

        init(worktree: WorktreeRef) {
            self.worktree = worktree
        }
    }

    /// Host-side follows end with the subscription, so each one is sent the follow. After a
    /// resubscription (`nudge`) the followers look again, since changes in between were not sent.
    private func sendFileFollow(_ key: FileFollowKey, _ follow: FileFollow, nudge: Bool) {
        guard follow.sent == nil, servesFiles(serverId: key.serverId), let channel = channels.channel(for: key.serverId) else { return }
        let worktree = follow.worktree
        follow.sent = Task { [weak follow] in
            let reply = await channel.request(.followFile(worktree: worktree, path: key.path))
            let refusal: String? = switch reply {
            case .failure(.invalidRequest(let reason)): reason
            case .failure(let error): PeerWorktreeRemoval.message(for: error)
            default: nil
            }
            if nudge, let handlers = follow?.handlers.values {
                for handler in handlers { handler(nil) }
            }
            return refusal
        }
    }

    /// The copy for a checkpoint the host no longer lists.
    private static let checkpointGone = (what: "checkpoint ", message: "This checkpoint is no longer on the host. Refresh and try again.")

    /// `worktree`'s checkpoints, newest first, and whether a restore there
    /// awaits recovery that this host serves. Nil for a refusal or no answer.
    func checkpoints(
        in worktree: PeerHostWorktree, serverId: String
    ) async -> (catalog: CheckpointCatalogSnapshot, interruptedRestore: Bool)? {
        guard servesCheckpoints(serverId: serverId), let channel = channels.channel(for: serverId),
              case .checkpoints(let catalog, let interrupted) = await channel.request(.listCheckpoints(worktree: Self.ref(worktree)))
        else { return nil }
        return (catalog, interrupted == true && supports(serverId, HostProtocolCapability.worktreesCheckpointRecoveryV1))
    }

    func checkpointManifest(
        _ id: CheckpointID, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<WorktreeCheckpointManifest, NativePeerReviewGitClientError> {
        await answer(
            .checkpointManifest(worktree: Self.ref(worktree), id: id),
            served: servesCheckpoints(serverId: serverId), serverId: serverId,
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            notFound: Self.checkpointGone
        ) { if case .checkpointManifest(let manifest) = $0 { manifest } else { nil } }
    }

    func checkpointDiff(
        _ id: CheckpointID, path: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<HostDiff, NativePeerReviewGitClientError> {
        await answer(
            .checkpointDiff(worktree: Self.ref(worktree), id: id, path: path),
            served: servesCheckpoints(serverId: serverId), serverId: serverId,
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            showsInvalidRequest: true, notFound: Self.checkpointGone
        ) { if case .diff(let diff) = $0 { diff } else { nil } }
    }

    /// What restoring `groupIDs` of checkpoint `id` would change; nil `groupIDs` selects every group.
    func checkpointRestorePreview(
        _ id: CheckpointID, groupIDs: Set<UUID>?, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<CheckpointRestorePreview, NativePeerReviewGitClientError> {
        await answer(
            .checkpointRestorePreview(worktree: Self.ref(worktree), id: id, groupIDs: groupIDs),
            served: servesCheckpoints(serverId: serverId), serverId: serverId,
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            notFound: Self.checkpointGone
        ) { if case .checkpointRestorePreview(let preview) = $0 { preview } else { nil } }
    }

    /// Takes a manual checkpoint named `label`. Deleting and restoring one go through `mutate`.
    func createCheckpoint(
        label: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<WorktreeCheckpointManifest, NativePeerReviewGitClientError> {
        let request = HostRequest.mutateWorktree(
            worktree: Self.ref(worktree), branch: worktree.snapshot.worktree.branch, change: .createCheckpoint(label: label)
        )
        // Capturing reads every changed file on the host.
        return await answer(
            request, served: servesCheckpoints(serverId: serverId), serverId: serverId, timeout: .seconds(120),
            unavailable: NativePeerReviewGitClientError(message: FederatedSessionsProvider.peerUnavailableMessage),
            showsInvalidRequest: true
        ) { if case .checkpointManifest(let manifest) = $0 { manifest } else { nil } }
    }

    /// Whether `serverId` lists, reads and changes its worktrees' draft reviews.
    func servesReviews(serverId: String) -> Bool {
        channels.channel(for: serverId)?.isSubscribed == true && supports(serverId, HostProtocolCapability.reviewsV1)
    }

    /// `worktree`'s draft reviews, newest first. Nil for a refusal or no answer.
    func reviews(in worktree: PeerHostWorktree, serverId: String) async -> [HostReviewSummary]? {
        guard servesReviews(serverId: serverId), let channel = channels.channel(for: serverId),
              case .reviews(let reviews) = await channel.request(.listReviews(worktree: Self.ref(worktree)))
        else { return nil }
        return reviews
    }

    /// Review `sessionID` of `worktree` with every comment. Nil for a refusal or no answer.
    func review(_ sessionID: String, in worktree: PeerHostWorktree, serverId: String) async -> HostReview? {
        guard servesReviews(serverId: serverId), let channel = channels.channel(for: serverId),
              case .review(let review) = await channel.request(.readReview(worktree: Self.ref(worktree), sessionID: sessionID))
        else { return nil }
        return review
    }

    /// The error message for `mutation`; nil once done. The host's
    /// `reviewsChanged` then bumps `reviewRevisions`.
    func mutateReview(
        _ mutation: HostReviewMutation, sessionID: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> String? {
        guard servesReviews(serverId: serverId), let channel = channels.channel(for: serverId) else {
            return FederatedSessionsProvider.peerUnavailableMessage
        }
        switch await channel.request(.mutateReview(worktree: Self.ref(worktree), sessionID: sessionID, mutation: mutation)) {
        case .done: return nil
        case .failure(let error): return PeerWorktreeRemoval.message(for: error)
        default: return "The host sent an unexpected reply."
        }
    }

    /// Whether `serverId` serves the merge editor for its worktrees' conflicted files.
    func servesMergeEditor(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.worktreesMergeEditorV1)
    }

    /// The merge editor's reads and writes of `path` in `worktree`, on its host.
    func mergeConflictSource(_ path: String, in worktree: PeerHostWorktree, serverId: String) -> MergeConflictSource {
        MergeConflictSource(
            load: { [weak self] in
                guard let self else { throw NativePeerReviewGitClientError.unavailable }
                let file = try await answer(
                    .conflictedFile(worktree: Self.ref(worktree), path: path),
                    served: servesMergeEditor(serverId: serverId), serverId: serverId
                ) { if case .conflictedFile(let file) = $0 { Optional(file) } else { nil } }.get()
                guard let file else { throw ConflictedFileError.notConflicted(path: path) }
                return file
            },
            resolve: { [weak self] text in
                guard let self else { throw NativePeerReviewGitClientError.unavailable }
                try await answer(
                    .resolveConflict(worktree: Self.ref(worktree), path: path, content: text),
                    served: servesMergeEditor(serverId: serverId), serverId: serverId
                ) { if case .done = $0 { () } else { nil } }.get()
            },
            propose: conflictProposal(path, in: worktree, serverId: serverId)
        )
    }

    /// The merge editor's Ask Agent, answered by the host's AI tool; nil when
    /// the host can't run it for the editor.
    private func conflictProposal(
        _ path: String, in worktree: PeerHostWorktree, serverId: String
    ) -> (@MainActor (String) async throws -> String)? {
        guard supports(serverId, HostProtocolCapability.worktreesMergeEditorAgentV1) else { return nil }
        return { [weak self] merged in
            guard let self else { throw NativePeerReviewGitClientError.unavailable }
            let result: Result<String, NativePeerReviewGitClientError> = await answer(
                .proposeConflictResolution(worktree: Self.ref(worktree), path: path, merged: merged),
                served: true, serverId: serverId, timeout: .seconds(120), showsInvalidRequest: true
            ) { response in
                guard case .conflictResolution(let text) = response else { return nil }
                return text
            }
            return try result.get()
        }
    }

    /// Whether `serverId` runs the Conflicts list's Resolve all with agent.
    func servesResolveAll(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.worktreesResolveAllV1)
    }

    /// Has the host's AI tool resolve and stage every conflict in `worktree`; what it printed.
    func resolveAllConflicts(in worktree: PeerHostWorktree, serverId: String) async -> Result<String, NativePeerReviewGitClientError> {
        let request = HostRequest.resolveAllConflicts(worktree: Self.ref(worktree), branch: worktree.snapshot.worktree.branch)
        // The agent's own limit is 600 s.
        return await answer(
            request, served: servesResolveAll(serverId: serverId), serverId: serverId, timeout: .seconds(660),
            showsInvalidRequest: true
        ) { if case .conflictsResolvedByAgent(let output) = $0 { output } else { nil } }
    }

    /// Stops `worktree`'s Resolve all with agent on the host.
    func cancelResolveAllConflicts(in worktree: PeerHostWorktree, serverId: String) async {
        _ = await answer(
            .cancelResolveAllConflicts(worktree: Self.ref(worktree)),
            served: servesResolveAll(serverId: serverId), serverId: serverId
        ) { if case .done = $0 { () } else { nil } }
    }

    /// Whether `serverId` lists and publishes its worktrees' artifacts.
    func servesWorktreeArtifacts(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.worktreesArtifactsV1)
    }

    /// Whether `serverId` keeps, unkeeps and deletes its worktrees' artifacts.
    func servesArtifactChanges(serverId: String) -> Bool {
        servesWorktreeArtifacts(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesArtifactsEditV1)
    }

    /// Keeps, unkeeps or deletes `path` of `worktree`'s artifacts; the error message, nil once done.
    func changeArtifact(
        _ path: String, change: HostArtifactChange, in worktree: PeerHostWorktree, serverId: String
    ) async -> String? {
        let result = await answer(
            .changeArtifact(worktree: Self.ref(worktree), path: path, change: change),
            served: servesArtifactChanges(serverId: serverId), serverId: serverId
        ) { if case .done = $0 { () } else { nil } }
        if case .failure(let error) = result { return error.message }
        return nil
    }

    /// `worktree`'s Artifacts tab, its folder listed again.
    func artifactRail(in worktree: PeerHostWorktree, serverId: String) async -> Result<HostArtifactRail, NativePeerReviewGitClientError> {
        await answer(
            .artifactRail(worktree: Self.ref(worktree)), served: servesWorktreeArtifacts(serverId: serverId), serverId: serverId
        ) { if case .artifactRail(let rail) = $0 { rail } else { nil } }
    }

    /// Whether `serverId` reads its worktrees' artifacts' past Versions.
    func servesArtifactVersions(serverId: String) -> Bool {
        servesWorktreeArtifacts(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesArtifactVersionsV1)
    }

    /// Version `number` of `worktree`'s published artifact `path`, its latest
    /// when nil; from `kept`'s store, as the worktree's Kept list names it.
    func artifactVersion(
        _ path: String, number: Int?, kept: ArtifactKeptItem.Source?, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<HostArtifactVersionRead, NativePeerReviewGitClientError> {
        await answer(
            .artifactVersion(worktree: Self.ref(worktree), path: path, version: number, kept: kept),
            served: kept == nil ? servesArtifactVersions(serverId: serverId) : servesKeptArtifacts(serverId: serverId),
            serverId: serverId
        ) { if case .artifactVersion(let read) = $0 { read } else { nil } }
    }

    /// Whether `serverId` lists, reads and removes its worktrees' Kept artifacts of other owners.
    func servesKeptArtifacts(serverId: String) -> Bool {
        servesArtifactVersions(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesArtifactsKeptV1)
    }

    /// Removes `item`, another owner's, from `worktree`'s Kept list; the error message, nil once done.
    func removeKeptArtifact(_ item: ArtifactKeptItem, in worktree: PeerHostWorktree, serverId: String) async -> String? {
        let result = await answer(
            .removeKeptArtifact(worktree: Self.ref(worktree), kept: item.source, path: item.artifact.path),
            served: servesKeptArtifacts(serverId: serverId), serverId: serverId
        ) { if case .done = $0 { () } else { nil } }
        if case .failure(let error) = result { return error.message }
        return nil
    }

    /// Publishes `path` of `worktree`'s artifacts folder as a new Version; the error message, nil once published.
    func publishArtifact(_ path: String, in worktree: PeerHostWorktree, serverId: String) async -> String? {
        let result = await answer(
            .publishArtifact(worktree: Self.ref(worktree), path: path), served: servesWorktreeArtifacts(serverId: serverId),
            serverId: serverId
        ) { if case .done = $0 { () } else { nil } }
        if case .failure(let error) = result { return error.message }
        return nil
    }

    /// Whether `serverId` opens its worktrees' pull and merge requests from the Create PR editor.
    func servesReviewCreation(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.worktreesReviewCreateV1)
    }

    /// Whether `serverId` writes a request's title and description with its own AI tool.
    func servesReviewRequestMessage(serverId: String) -> Bool {
        servesReviewCreation(serverId: serverId) && supports(serverId, HostProtocolCapability.worktreesReviewCreateMessageV1)
    }

    /// A title and description for `worktree`'s request, written on the host, as Generate does.
    func writeReviewRequestMessage(
        in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<(title: String, body: String), NativePeerReviewGitClientError> {
        // An AI tool can take a while over a long branch.
        await answer(
            .writeReviewRequestMessage(worktree: Self.ref(worktree)),
            served: servesReviewRequestMessage(serverId: serverId), serverId: serverId, timeout: .seconds(300)
        ) { if case .reviewRequestMessage(let title, let body) = $0 { (title, body) } else { nil } }
    }

    /// What the Create PR editor starts from for `worktree`: its commits since its base.
    func reviewRequestDraft(
        in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<HostReviewRequestDraft, NativePeerReviewGitClientError> {
        await answer(
            .reviewRequestDraft(worktree: Self.ref(worktree)), served: servesReviewCreation(serverId: serverId),
            serverId: serverId, timeout: .seconds(60)
        ) { if case .reviewRequestDraft(let draft) = $0 { draft } else { nil } }
    }

    /// Opens `worktree`'s pull or merge request as the host's user, while HEAD and the base are still the drafted ones.
    func createReviewRequest(
        title: String, body: String, isDraft: Bool, headSHA: String, baseBranch: String,
        in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<URL, NativePeerReviewGitClientError> {
        let request = HostRequest.createReviewRequest(
            worktree: Self.ref(worktree), title: title, body: body, isDraft: isDraft, headSHA: headSHA, baseBranch: baseBranch
        )
        return await answer(request, served: servesReviewCreation(serverId: serverId), serverId: serverId, timeout: .seconds(120)) {
            if case .reviewRequestCreated(let url) = $0 { url } else { nil }
        }
    }

    /// Whether `serverId` serves the commit editor's Commit & push.
    func servesCommitPublish(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.worktreesCommitPublishV1)
    }

    /// Commits, pushes and opens the branch's request on the host, as the
    /// local Commit & push, while HEAD is still `headSHA`; the request's URL,
    /// nil when the host could not read it back.
    func publishCommit(
        subject: String, body: String, amend: Bool, isDraft: Bool, headSHA: String,
        in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<URL?, NativePeerReviewGitClientError> {
        let request = HostRequest.publishCommit(
            worktree: Self.ref(worktree), branch: worktree.snapshot.worktree.branch,
            subject: subject, body: body, amend: amend, isDraft: isDraft, headSHA: headSHA
        )
        let reply: (HostResponse) -> URL?? = { response in
            guard case .commitPublished(let url) = response else { return nil }
            return .some(url)
        }
        // A push and the code host's request, each as slow as they are locally.
        return await answer(
            request, served: servesCommitPublish(serverId: serverId), serverId: serverId, timeout: .seconds(300),
            showsInvalidRequest: true, reply: reply
        )
    }

    /// Whether `serverId` reads, opens and publishes its worktrees' pull and merge request reviews.
    func servesProviderReviews(serverId: String) -> Bool {
        servesReviews(serverId: serverId) && supports(serverId, HostProtocolCapability.reviewsProviderV1)
    }

    /// Pull or merge request review `sessionID` as the host's provider shows
    /// it, with its raw diff when `withDiff`.
    func providerReview(
        _ sessionID: String, in worktree: PeerHostWorktree, serverId: String, withDiff: Bool
    ) async -> Result<HostProviderReview, NativePeerReviewGitClientError> {
        // A large provider diff can take a while to fetch on the host.
        await providerRequest(
            .readProviderReview(worktree: Self.ref(worktree), sessionID: sessionID, withDiff: withDiff),
            serverId: serverId, timeout: withDiff ? .seconds(120) : nil
        ) { if case .providerReview(let review) = $0 { review } else { nil } }
    }

    /// Whether `serverId` merges a branch's pull request and reruns its failed checks.
    func servesReviewActions(serverId: String) -> Bool {
        supports(serverId, HostProtocolCapability.worktreesReviewActionsV1)
    }

    /// Squash-merges `worktree`'s pull request `requestID` at `headSHA`, as the host's user: true
    /// when it went into a merge queue instead.
    func mergeReviewRequest(
        _ requestID: String, headSHA: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<Bool, NativePeerReviewGitClientError> {
        let request = HostRequest.mergeReviewRequest(worktree: Self.ref(worktree), requestID: requestID, headSHA: headSHA)
        // The host reads the request and its checks again before merging.
        return await answer(request, served: servesReviewActions(serverId: serverId), serverId: serverId, timeout: .seconds(180)) {
            if case .reviewRequestMerged(let queued) = $0 { queued } else { nil }
        }
    }

    /// Reruns `worktree`'s branch's failed checks, as the host's user.
    func rerunFailedChecks(in worktree: PeerHostWorktree, serverId: String) async -> Result<Void, NativePeerReviewGitClientError> {
        await answer(
            .rerunFailedChecks(worktree: Self.ref(worktree)), served: servesReviewActions(serverId: serverId),
            serverId: serverId, timeout: .seconds(120)
        ) {
            if case .done = $0 { () } else { nil }
        }
    }

    /// Whether `serverId` opens its worktrees' commits as reviews.
    func servesCommitReviews(serverId: String) -> Bool {
        servesReviews(serverId: serverId) && supports(serverId, HostProtocolCapability.reviewsCommitV1)
    }

    /// Opens, or reuses, the host's review of commit `sha`, titled by its `subject`.
    func openCommitReview(
        _ sha: String, subject: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<HostReview, NativePeerReviewGitClientError> {
        await answer(
            .openCommitReview(worktree: Self.ref(worktree), sha: sha, subject: subject),
            served: servesCommitReviews(serverId: serverId), serverId: serverId
        ) { if case .review(let review) = $0 { review } else { nil } }
    }

    /// Whether `serverId` opens a draft's branch review, the Create PR editor's Review Branch Diff.
    func servesReviewRequestDiff(serverId: String) -> Bool {
        servesReviews(serverId: serverId) && supports(serverId, HostProtocolCapability.reviewsReviewRequestDiffV1)
    }

    /// Opens, or reuses, the host's review of `worktree`'s branch since `baseBranch`, at the drafted `headSHA`.
    func openReviewRequestDiff(
        headSHA: String, baseBranch: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<HostReview, NativePeerReviewGitClientError> {
        await answer(
            .openReviewRequestDiff(worktree: Self.ref(worktree), headSHA: headSHA, baseBranch: baseBranch),
            served: servesReviewRequestDiff(serverId: serverId), serverId: serverId
        ) { if case .review(let review) = $0 { review } else { nil } }
    }

    /// Opens, or reuses, the host's review of `worktree`'s pull or merge request `number`.
    func openProviderReview(
        number: Int, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<HostReview, NativePeerReviewGitClientError> {
        await providerRequest(.openProviderReview(worktree: Self.ref(worktree), number: number), serverId: serverId) {
            if case .review(let review) = $0 { review } else { nil }
        }
    }

    /// Replies to, resolves or unresolves a provider thread, as the host's user.
    func mutateReviewThread(
        _ threadID: String, kind: ProviderThreadMutationKind, body: String?, sessionID: String,
        in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<ProviderThreadMutationResult, NativePeerReviewGitClientError> {
        let request = HostRequest.mutateReviewThread(
            worktree: Self.ref(worktree), sessionID: sessionID, threadID: threadID, kind: kind, body: body
        )
        return await providerRequest(request, serverId: serverId) {
            if case .reviewThreadMutated(let result) = $0 { result } else { nil }
        }
    }

    /// Publishes the review on its provider, as the host's user.
    func publishReview(
        _ publish: HostReviewPublish, sessionID: String, in worktree: PeerHostWorktree, serverId: String
    ) async -> Result<ProviderReviewPublishResult, NativePeerReviewGitClientError> {
        // A GitLab publish posts one discussion per draft.
        await providerRequest(
            .publishReview(worktree: Self.ref(worktree), sessionID: sessionID, publish: publish),
            serverId: serverId, timeout: .seconds(120)
        ) { if case .reviewPublished(let result) = $0 { result } else { nil } }
    }

    private func providerRequest<Value>(
        _ request: HostRequest, serverId: String, timeout: Duration? = nil, reply: (HostResponse) -> Value?
    ) async -> Result<Value, NativePeerReviewGitClientError> {
        await answer(request, served: servesProviderReviews(serverId: serverId), serverId: serverId, timeout: timeout, reply: reply)
    }

    /// `request`'s reply as `reply` reads it, or the host's refusal;
    /// `unavailable` unless `served`. `showsInvalidRequest` shows an invalid
    /// request's reason, for verbs whose reasons are all written for people.
    private func answer<Value>(
        _ request: HostRequest, served: Bool, serverId: String, timeout: Duration? = nil,
        unavailable: NativePeerReviewGitClientError = .unavailable, showsInvalidRequest: Bool = false,
        notFound: (what: String, message: String)? = nil, reply: (HostResponse) -> Value?
    ) async -> Result<Value, NativePeerReviewGitClientError> {
        guard served, let channel = channels.channel(for: serverId) else { return .failure(unavailable) }
        let response = await channel.request(request, timeout: timeout)
        if case .failure(let error) = response {
            // Only the missing item: a missing worktree keeps its own message.
            if let notFound, case .notFound(let what) = error, what.hasPrefix(notFound.what) {
                return .failure(NativePeerReviewGitClientError(message: notFound.message))
            }
            if showsInvalidRequest, case .invalidRequest(let reason) = error {
                return .failure(NativePeerReviewGitClientError(message: reason))
            }
            return .failure(NativePeerReviewGitClientError(message: PeerWorktreeRemoval.message(for: error)))
        }
        if let value = reply(response) { return .success(value) }
        return .failure(NativePeerReviewGitClientError(message: "The host sent an unexpected reply."))
    }

    /// Follows `worktree`'s review status in place of the previous target's.
    func followGit(_ worktree: PeerHostWorktree?, serverId: String?) {
        let next = worktree.flatMap { worktree in
            serverId.map { GitFollow(serverId: $0, worktreeID: worktree.snapshot.worktree.id) }
        }
        guard next != gitFollow else { return }
        let old = gitFollow, oldSent = gitFollowSent
        gitFollow = next
        gitFollowSent = false
        gitFollowKey = nil
        if let old, let channel = channels.channel(for: old.serverId) {
            if oldSent { Task { _ = await channel.request(.unfollowWorktree(worktreeID: old.worktreeID)) } }
            // Its status goes stale unfollowed; its onChange may send the new follow.
            channel.forgetReviewStatus(worktreeID: old.worktreeID)
        }
        sendGitFollow()
    }

    private struct GitFollow: Equatable {
        let serverId: String
        let worktreeID: String
    }

    /// Host-side follows end with the subscription, so each one is sent the follow.
    private func sendGitFollow() {
        guard let follow = gitFollow, !gitFollowSent, servesGit(serverId: follow.serverId),
              let channel = channels.channel(for: follow.serverId)
        else { return }
        gitFollowSent = true
        gitFollowSends += 1
        gitFollowKey = "\(follow.serverId)/\(follow.worktreeID)#\(gitFollowSends)"
        Task { _ = await channel.request(.followWorktree(worktreeID: follow.worktreeID)) }
    }

    /// The host's events then update or drop the row; only a refusal is shown here.
    private func remove(
        _ worktree: PeerHostWorktree, _ action: PeerWorktreeRemoval.Action, failureTitle: String,
        serverId: String, peerName: String
    ) {
        guard controls(for: worktree, serverId: serverId) == .available, let channel = channels.channel(for: serverId) else { return }
        let confirm = confirm, showError = showError
        Task {
            let outcome = await PeerWorktreeRemoval.run(
                action, on: worktree.snapshot,
                request: { await channel.request($0, timeout: $1) },
                confirm: { await confirm($0, peerName) }
            )
            if case .refused(let message) = outcome { showError(failureTitle, message) }
        }
    }

    struct ForwardKey: Hashable {
        let serverId: String
        let runID: String
    }

    private struct Forward {
        let token: UUID
        let forwarder: PeerPortForwarder
        let url: Task<URL, any Error>
        /// A refusal was shown since the last Open.
        var refusalShown = false
    }

    /// The peer's channel, if one exists, for requests that are not tied to a view.
    func channel(for serverId: String) -> PeerHostChannel? {
        channels.channel(for: serverId)
    }

    private func channelChanged(_ serverId: String, _ channel: PeerHostChannel) {
        worktrees[serverId] = channel.state?.visibleWorktrees()
        archivedWorktrees[serverId] = channel.state?.archivedWorktrees()
        let newRuns = channel.state?.runs
        let runsChanged = runs[serverId] != newRuns
        runs[serverId] = newRuns
        shepherds[serverId] = channel.state?.shepherds
        delegatedFromNames[serverId] = channel.state?.delegatedFromNames
        reviewStatuses[serverId] = channel.state?.reviewStatuses
        reviewRevisions[serverId] = channel.state?.reviewRevisions
        if !channel.isSubscribed {
            subscribed.remove(serverId)
        } else if subscribed.insert(serverId).inserted {
            subscriptions[serverId, default: 0] += 1
            onAvailabilityChanged?(serverId)
        }
        if !channel.isSubscribed, gitFollow?.serverId == serverId { gitFollowSent = false }
        sendGitFollow()
        for (key, follow) in fileFollows where key.serverId == serverId {
            if !channel.isSubscribed { follow.sent = nil }
            sendFileFollow(key, follow, nudge: true)
        }
        onChange?()
        if runsChanged {
            stopForwards { $0.serverId == serverId && !self.isRunning($0.runID, serverId: serverId) }
            onRunsChanged?(serverId)
        }
    }

    private func channelMade(_ serverId: String, _ channel: PeerHostChannel) {
        channel.onDelegationOutboxChanged = { [weak self] in self?.onDelegationOutboxChanged?(serverId) }
        channel.onNotice = { [notice] in notice(serverId, $0) }
        channel.onWorktreeNotice = { [worktreeNotice] in worktreeNotice(serverId, $0) }
        channel.onFileChanged = { [weak self] worktreeID, path, version in
            let key = FileFollowKey(serverId: serverId, worktreeID: worktreeID, path: path)
            guard let handlers = self?.fileFollows[key]?.handlers.values else { return }
            for handler in handlers { handler(version) }
        }
    }
}
