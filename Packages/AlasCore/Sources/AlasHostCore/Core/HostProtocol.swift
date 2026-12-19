import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents
import AlasIntegrations
import AlasACP
import AlasSessions

/// The host protocol: the messages a client exchanges with `AlasHost` over
/// any transport. A client sends `HostClientMessage`s and receives
/// `HostServerMessage`s: one response per request, matched by id, and the
/// events of its subscription in between. Who the client is comes from the
/// transport, never from a message.
public enum HostProtocolVersion {
    public static let current = 1
}

/// A worktree named the way the host keys its claims: a path can be listed
/// under more than one host's project.
public struct WorktreeRef: Codable, Hashable, Sendable {
    public var projectID: String
    public var path: String

    public init(projectID: String, path: String) {
        self.projectID = projectID
        self.path = path
    }
}

public struct HostClientMessage: Codable, Equatable, Sendable {
    public var version: Int
    /// Echoed on the response, so a client can match it.
    public var id: Int
    public var request: HostRequest

    public init(version: Int = HostProtocolVersion.current, id: Int, request: HostRequest) {
        self.version = version
        self.id = id
        self.request = request
    }
}

public enum HostRequest: Codable, Equatable, Sendable {
    case snapshot
    /// Starts the connection's subscription with the events after `after`,
    /// a cursor from a snapshot. A second subscribe replaces the first.
    case subscribe(after: HostCursor)
    case unsubscribe
    case listSessions
    case addProject(path: String, displayName: String, host: String?, kind: ProjectKind)
    /// Forgets a project. A host before it answers `invalidRequest`.
    case removeProject(projectID: String)
    /// Sets whether a project's worktrees are gg stacks
    /// (`host.projects.ggMode.v1`).
    case setProjectGGMode(projectID: String, mode: GGProjectMode)
    /// Sets whether one listed worktree is a gg stack, or follows its
    /// project, as its row's Stacked Diffs Mode menu does
    /// (`host.worktrees.ggMode.v1`).
    case setWorktreeGGMode(worktree: WorktreeRef, mode: GGWorktreeMode)
    case createWorktree(projectID: String, base: String, branch: String, destination: String)
    /// Creates a worktree whose creation failed again, from the base and
    /// settings it failed with, as its row's Retry Create does
    /// (`host.worktrees.retryCreate.v1`).
    case retryCreateWorktree(worktree: WorktreeRef)
    /// `lineageID` and `branch` are the worktree's as the client last saw
    /// it: a checkout replaced or switched since is refused as changed.
    /// `discardUnsavedEdits`: whether the user agreed to discard unsaved
    /// editor changes on the host (`host.worktrees.lifecycle.v1`). Nil from an
    /// older client, refused like false with an untyped message.
    case deleteWorktree(
        worktree: WorktreeRef, lineageID: String?, branch: String, force: Bool, deleteBranchIfMerged: Bool,
        discardUnsavedEdits: Bool? = nil
    )
    /// Like a delete, names the lineage and branch the client last saw, and
    /// acknowledges discarding unsaved editor changes.
    case archiveWorktree(worktree: WorktreeRef, lineageID: String?, branch: String, discardUnsavedEdits: Bool? = nil)
    case unarchiveWorktree(worktree: WorktreeRef)
    /// Renames a listed worktree's branch `from`, the one the client last
    /// saw, to `to`, or a numbered variant when taken, under the local menu's
    /// rules (`host.worktrees.renameBranch.v1`).
    case renameBranch(worktree: WorktreeRef, from: String, to: String)
    case listWorkspaceCheckouts
    case workspaceCheckout(id: UUID)
    case startRun(scriptKey: String, worktree: WorktreeRef)
    case stopRun(scriptKey: String, worktree: WorktreeRef)
    /// The scripts a listed worktree's Run tab lists (`host.runs.scripts.v1`).
    case listRunScripts(worktree: WorktreeRef)
    /// Stops whatever the script's slot holds, then starts it again
    /// (`host.runs.scripts.v1`).
    case restartRun(scriptKey: String, worktree: WorktreeRef)
    case createSession(target: SessionTarget, agentID: String, modelID: String?, autoRun: Bool)
    case sendPrompt(sessionID: String, prompt: String)
    /// Sends a prompt as the session's next user turn, or queues it behind
    /// the running one, and answers once the host has taken it rather than
    /// when its turn ends (`host.sessions.submit.v1`). Only the session's writer can.
    case submitPrompt(sessionID: String, prompt: String)
    case stopSession(sessionID: String)
    case renameSession(sessionID: String, title: String)
    case archiveSession(sessionID: String)
    case setSessionModel(sessionID: String, modelID: String)
    case setSessionMode(sessionID: String, modeID: String)
    case setSessionConfigOption(sessionID: String, configID: String, value: ACPConfigValue)
    /// Answers the request the subscription announced under `requestID`.
    case answerPermission(sessionID: String, requestID: JSONRPCID, optionID: String, scope: ACPRequestAnswers.PermissionScope)
    case answerQuestion(sessionID: String, requestID: JSONRPCID, answers: [ACPQuestionAnswer])
    case respondToPlan(sessionID: String, requestID: JSONRPCID, action: ACPRequestAnswers.PlanAction)
    case respondToUserInput(sessionID: String, requestID: UUID, answer: ACPRequestAnswers.UserInputAnswer)
    /// Streams the session's transcript and pending requests on the
    /// connection's subscription, which must exist: a new subscription
    /// follows nothing until asked.
    case followSession(sessionID: String, from: TranscriptRevision?)
    case unfollowSession(sessionID: String)
    /// Keeps the worktree's review status refreshed while the connection's
    /// subscription follows it (`host.worktrees.follow.v1`).
    case followWorktree(worktreeID: String)
    case unfollowWorktree(worktreeID: String)
    /// The optional features this host serves, for clients without Remote's
    /// `hello`. A host before them cannot decode it and answers
    /// `invalidRequest`, which a client takes as no extensions.
    case capabilities
    /// Subscribes as `subscribe` does, also sending the event kinds in
    /// `events` that a version 1 client cannot decode (`host.events.v1`).
    case subscribeAccepting(after: HostCursor, events: [String])
    /// What run `runID` of project `projectID` printed, once it finished
    /// (`host.runs.output.v1`).
    case runOutput(runID: String, projectID: String)
    /// A new code a device redeems at the Remote server's `POST /pair`, from
    /// a host that serves Remote headlessly and to a local client only. A
    /// host that serves no Remote, or the app, refuses it.
    case remotePairingCode
    /// The Macs paired with a host that serves Remote headlessly, to a local
    /// client only. A host that serves no Remote, or the app, refuses it.
    case listPeers
    /// Forgets a paired Mac and revokes its token; local client only.
    case forgetPeer(peerID: String)
    /// Pairs this host with the Mac a pairing link names, so its agents can
    /// delegate there; local client only. Answers once the Mac paired back,
    /// which takes up to `RemotePeerManager`'s confirmation wait.
    case addPeer(link: String)
    /// Sets what agents on a paired Mac may do on this one; local client only.
    case setPeerAgentAccess(peerID: String, access: RemoteDeviceAgentAccess)
    /// The browsers paired with a host that serves Remote headlessly; local
    /// client only, as `listPeers`.
    case listBrowsers
    /// Lets a paired browser open terminals, or stops it, and disconnects it
    /// so it reconnects with the change; local client only.
    case setBrowserTerminals(deviceID: String, allowed: Bool)
    /// Forgets a paired browser and revokes its token; local client only.
    case forgetBrowser(deviceID: String)
    /// Upgrades the Homebrew cask this host runs from and restarts it on the
    /// new version (`host.update.v1`). The connection usually drops before
    /// the answer, when the upgrade replaces the running executable.
    case updateHost
    /// Ships, resumes or stops session `sessionID`'s shepherd
    /// (`host.shepherds.v1`). `requestNumber` picks one of the session's
    /// ships (`host.shepherds.ships.v1`); a host before it ignores it and
    /// acts on the session's own, so clients send it only to one that lists it.
    case shepherdSession(sessionID: String, action: HostShepherdAction, requestNumber: Int? = nil)
    /// The open items of this Mac's attention inbox, but for agent waits,
    /// which the phone lists as sessions (`host.attention.phone.v1`).
    case attention
    /// Dismisses those items, as the Mac's inbox does (`host.attention.phone.v1`).
    case dismissAttention(eventIDs: [UUID])
    /// Reads a listed worktree's code as a session in it would
    /// (`host.worktrees.read.v1`).
    case readWorktree(worktree: WorktreeRef, read: HostWorktreeRead)
    /// Changes a listed worktree on `branch`, the one the client last saw,
    /// as its Changes tab would (`host.worktrees.git.v1`).
    case mutateWorktree(worktree: WorktreeRef, branch: String, change: HostWorktreeChange)
    /// What a commit message is suggested from, for the client's own model
    /// (`host.worktrees.git.v1`).
    case commitMessageInput(worktree: WorktreeRef)
    /// A commit message for what is staged, written by the AI tool the
    /// host's Settings → Changes picks (`host.commitMessage.agent.phone.v1`).
    case writeCommitMessage(worktree: WorktreeRef)
    /// What the Create PR editor starts from: the branch's commits since its
    /// base (`host.worktrees.reviewCreate.v1`).
    case reviewRequestDraft(worktree: WorktreeRef)
    /// A title and description for the branch's request, written by the AI
    /// tool the host's Settings → Changes picks, as the Create PR editor's
    /// Generate does; answered as `.reviewRequestMessage`
    /// (`host.worktrees.reviewCreate.message.v1`).
    case writeReviewRequestMessage(worktree: WorktreeRef)
    /// Opens the branch's pull or merge request, as the Create PR editor
    /// does, while HEAD is still `headSHA` and the base still `baseBranch`,
    /// the ones the peer drafted it on;
    /// answered with its URL (`host.worktrees.reviewCreate.v1`).
    case createReviewRequest(worktree: WorktreeRef, title: String, body: String, isDraft: Bool, headSHA: String, baseBranch: String)
    /// The commit editor's Commit & push on `branch`, while HEAD is still
    /// `headSHA`: commits the staged changes, pushes the branch and opens its
    /// request, a draft with `isDraft`, when it has none; answered with
    /// `commitPublished` (`host.worktrees.commitPublish.v1`).
    case publishCommit(
        worktree: WorktreeRef, branch: String, subject: String, body: String, amend: Bool, isDraft: Bool, headSHA: String
    )
    /// A listed worktree's branch sync and pull request status, read again
    /// first (`host.worktrees.git.v1`).
    case reviewStatus(worktree: WorktreeRef)
    /// A conflicted file's three sides and its merged text, for the merge
    /// editor; answered with nil once it is no longer conflicted
    /// (`host.worktrees.mergeEditor.v1`).
    case conflictedFile(worktree: WorktreeRef, path: String)
    /// Writes `content`, the merge editor's result, over a conflicted file and
    /// stages it; nil stages what is there, a binary or deleted side
    /// (`host.worktrees.mergeEditor.v1`).
    case resolveConflict(worktree: WorktreeRef, path: String, content: String?)
    /// The merge editor's Ask Agent: a whole-file resolution of a conflicted
    /// file proposed by the AI tool the host's Settings → Changes picks, from
    /// its three sides and `merged`, the editor's result so far; answered
    /// with the proposal, which nothing writes until the peer applies it and
    /// marks the file resolved (`host.worktrees.mergeEditor.agent.v1`).
    case proposeConflictResolution(worktree: WorktreeRef, path: String, merged: String)
    /// The Conflicts list's Resolve all with agent on `branch`: the host's AI
    /// tool resolves and stages every conflicted file; answered with
    /// `conflictsResolvedByAgent` (`host.worktrees.resolveAll.v1`).
    case resolveAllConflicts(worktree: WorktreeRef, branch: String)
    /// Stops the worktree's running Resolve all with agent (`host.worktrees.resolveAll.v1`).
    case cancelResolveAllConflicts(worktree: WorktreeRef)
    /// The Artifacts tab's lists for a listed worktree: its published
    /// artifacts and its folder's unpublished files, read again first
    /// (`host.worktrees.artifacts.v1`).
    case artifactRail(worktree: WorktreeRef)
    /// Publishes `path`, as the Artifacts tab lists it, as a new Version
    /// (`host.worktrees.artifacts.v1`).
    case publishArtifact(worktree: WorktreeRef, path: String)
    /// Version `version` of the published artifact `path`, its latest when
    /// nil, with the Versions the host keeps; answered as `.artifactVersion`
    /// (`host.worktrees.artifacts.versions.v1`). `kept` reads it from another
    /// owner's store, as the worktree's Kept list names it
    /// (`host.worktrees.artifacts.kept.v1`).
    case artifactVersion(worktree: WorktreeRef, path: String, version: Int?, kept: ArtifactKeptItem.Source? = nil)
    /// Removes `path` of another owner from the worktree's Kept list: a live
    /// owner's loses its Keep, a gone owner's is deleted
    /// (`host.worktrees.artifacts.kept.v1`).
    case removeKeptArtifact(worktree: WorktreeRef, kept: ArtifactKeptItem.Source, path: String)
    /// Keeps, unkeeps or deletes `path`, as the Artifacts tab's row menu does
    /// (`host.worktrees.artifacts.edit.v1`).
    case changeArtifact(worktree: WorktreeRef, path: String, change: HostArtifactChange)
    /// Squash-merges the worktree's pull request and deletes its branch, as
    /// the review drawer's Merge does, while it is still `requestID` at
    /// `headSHA`, as the peer confirmed it; answered as `.reviewRequestMerged`
    /// (`host.worktrees.reviewActions.v1`).
    case mergeReviewRequest(worktree: WorktreeRef, requestID: String, headSHA: String)
    /// Reruns the branch's failed checks (`host.worktrees.reviewActions.v1`).
    case rerunFailedChecks(worktree: WorktreeRef)
    /// A listed worktree's gg stack by the host's gg settings, its pull
    /// requests read again with `refresh` (`host.worktrees.ggStack.v1`).
    case ggStack(worktree: WorktreeRef, refresh: Bool)
    /// Runs `action` on a listed worktree's gg stack, named `stackName` as the
    /// client last saw it (`host.worktrees.ggStackActions.v1`).
    case ggStackAction(worktree: WorktreeRef, stackName: String, action: HostGGStackAction)
    /// `gg land` on the stack named `stackName`, up to and including the
    /// entry whose id is `through`, while the entries it merges are still
    /// `scope`, the ids the client confirmed, bottom first
    /// (`host.worktrees.ggStackLand.v1`).
    case ggStackLand(worktree: WorktreeRef, stackName: String, through: String, scope: [String])
    /// Reorders the stack named `stackName` to `order`, its entries' GG IDs
    /// bottom first (`host.worktrees.ggStackLand.v1`).
    case ggStackReorder(worktree: WorktreeRef, stackName: String, order: [String])
    /// A listed worktree's draft reviews, newest first (`host.reviews.v1`).
    case listReviews(worktree: WorktreeRef)
    /// One of them, `sessionID` as listed, with every comment (`host.reviews.v1`).
    case readReview(worktree: WorktreeRef, sessionID: String)
    /// Changes a comment of review `sessionID` (`host.reviews.v1`).
    case mutateReview(worktree: WorktreeRef, sessionID: String, mutation: HostReviewMutation)
    /// Pull or merge request review `sessionID` as its provider shows it to
    /// the host's user, with its raw diff when `withDiff` (`host.reviews.provider.v1`).
    case readProviderReview(worktree: WorktreeRef, sessionID: String, withDiff: Bool)
    /// Opens the review of the worktree's pull or merge request `number`,
    /// reusing the open one, as an agent would (`host.reviews.provider.v1`).
    case openProviderReview(worktree: WorktreeRef, number: Int)
    /// Opens, or reuses, the review of commit `sha`, as Review Commit… does,
    /// titled by its `subject`; answered as `.review` (`host.reviews.commit.v1`).
    case openCommitReview(worktree: WorktreeRef, sha: String, subject: String)
    /// Opens, or reuses, the review of the branch's commits since
    /// `baseBranch`, as the Create PR editor's Review Branch Diff does, while
    /// HEAD is still the drafted `headSHA`; answered as `.review`
    /// (`host.reviews.reviewRequestDiff.v1`).
    case openReviewRequestDiff(worktree: WorktreeRef, headSHA: String, baseBranch: String)
    /// Replies to, resolves or unresolves thread `threadID` of pull or merge
    /// request review `sessionID` on its provider, as the host's user
    /// (`host.reviews.provider.v1`).
    case mutateReviewThread(
        worktree: WorktreeRef, sessionID: String, threadID: String, kind: ProviderThreadMutationKind, body: String?
    )
    /// Publishes pull or merge request review `sessionID` on its provider, as
    /// the host's user (`host.reviews.provider.v1`).
    case publishReview(worktree: WorktreeRef, sessionID: String, publish: HostReviewPublish)
    /// Summarize Session for agent session `sessionID`: the goal, what's
    /// done, what blocks and what's next (`host.sessions.recap.v1`).
    case sessionRecap(sessionID: String)
    /// The agent chats review `sessionID`'s draft comments can go to
    /// (`host.reviews.agent.phone.v1`).
    case reviewAgentTargets(worktree: WorktreeRef, sessionID: String)
    /// Sends review `sessionID`'s open draft comments to `target`, as the
    /// review pane's Send to agent does (`host.reviews.agent.phone.v1`).
    case sendReviewToAgent(worktree: WorktreeRef, sessionID: String, target: ReviewFeedbackAgentTarget)
    /// The repository's stashes, as a worktree's Stashes list shows them
    /// (`host.worktrees.stash.v1`).
    case listStashes(worktree: WorktreeRef)
    /// The files of `stash`, as listed (`host.worktrees.stash.v1`).
    case stashFiles(worktree: WorktreeRef, stash: HostStashRef)
    /// The worktree's branch against its upstream, from the remote-tracking
    /// ref as last fetched; never fetches (`host.worktrees.upstream.v1`).
    case upstreamStatus(worktree: WorktreeRef)
    /// One file's diff in `stash`, as listed (`host.worktrees.stash.v1`).
    case stashDiff(worktree: WorktreeRef, stash: HostStashRef, path: String)
    /// A commit as its editor shows it, named by its SHA (`host.worktrees.commitEdit.v1`).
    case commitDetails(worktree: WorktreeRef, sha: String)
    /// The worktree's files whose paths best match `query`, ranked as the
    /// search dialog ranks them (`host.worktrees.search.v1`).
    case searchFiles(worktree: WorktreeRef, query: String)
    /// The worktree's lines matching `query`, as the search dialog's content
    /// search finds them (`host.worktrees.search.v1`).
    case searchContent(worktree: WorktreeRef, query: String, options: HostContentSearchOptions)
    /// Up to `count` commits before `before` (a commit SHA, or `HEAD` for
    /// the branch's own), following first parents, as the Commits section's
    /// "Load older" pages them; answered as `.commits` (`host.worktrees.history.v1`).
    /// With `comparisonRef`, the change list's commits were cut short: the page
    /// continues them instead, as the change list lists them, after the first
    /// `skip`, then once they run out the history from where the branch left
    /// `comparisonRef`. The answer says how many of the page are still ahead.
    case olderCommits(worktree: WorktreeRef, before: String, count: Int, comparisonRef: String? = nil, skip: Int? = nil)
    /// The worktree's checkpoints, newest first (`host.worktrees.checkpoints.v1`).
    case listCheckpoints(worktree: WorktreeRef)
    /// One of them, as listed (`host.worktrees.checkpoints.v1`).
    case checkpointManifest(worktree: WorktreeRef, id: CheckpointID)
    /// How `path` changed since checkpoint `id`, as listed (`host.worktrees.checkpoints.v1`).
    case checkpointDiff(worktree: WorktreeRef, id: CheckpointID, path: String)
    /// What restoring checkpoint `id` would change, and what blocks it on the
    /// host; nil `groupIDs` selects every group (`host.worktrees.checkpoints.v1`).
    case checkpointRestorePreview(worktree: WorktreeRef, id: CheckpointID, groupIDs: Set<UUID>?)
    /// Replaces `path`'s text if the file is still at `expected`; nil `expected` creates it, refusing if anything is there
    /// (`host.worktrees.files.v1`).
    case writeFile(worktree: WorktreeRef, path: String, text: String, expected: WorktreeFileVersion?)
    /// Makes folder `path` in a folder that exists (`host.worktrees.files.v1`).
    case createFolder(worktree: WorktreeRef, path: String)
    /// Moves file `path` to `destination`, as Rename File does, refusing a
    /// destination that exists (`host.worktrees.files.move.v1`).
    case moveFile(worktree: WorktreeRef, path: String, destination: String)
    /// Sends `fileChanged` for `path` on the connection's subscription while it
    /// follows the file (`host.worktrees.files.v1`).
    case followFile(worktree: WorktreeRef, path: String)
    case unfollowFile(worktree: WorktreeRef, path: String)
    /// What a paired Mac's agents ask of this one (`host.delegation.v1`).
    case delegation(HostDelegationRequest)

    private enum DelegationCodingKeys: String, CodingKey { case _0 = "request" }
}

/// One thing an agent on a paired Mac asks of this one. Every request needs the
/// caller to be a paired Mac; see `PeerDelegationGate` for which need consent.
public enum HostDelegationRequest: Codable, Equatable, Sendable {
    /// The caller's access, projects matching `repository` (a `GitRemoteIdentity`,
    /// or nil for all), their worktrees, and agents.
    case discover(repository: String?)
    /// Records a child and starts it, answering once the row exists. A repeat
    /// with the same id answers with the existing child.
    case start(HostDelegationStart)
    /// Queues a prompt for a child of this peer.
    case send(sessionID: String, prompt: String)
    /// One transcript page, in the shape `session_read` returns.
    case read(sessionID: String, offset: Int?, limit: Int?, maxChars: Int?)
    /// Each child's state, in the shape `session_wait` returns; an id that is
    /// not this peer's child has `ACPOrchestrationWaitResponse.Session.goneState`.
    case status(sessionIDs: [String])
    /// Cancels a child's running turn, as `session_interrupt` does.
    case interrupt(sessionID: String)
    /// Outbox entries after `seq`, a page at a time. Asking also acknowledges
    /// everything up to `after`. `store` is the store the caller's cursor
    /// counts in, from an earlier answer: a store that is not this host's
    /// any more is answered from the start, acknowledging nothing. Nil from
    /// a caller that knows none, or an older build.
    case outbox(after: Int64, store: String? = nil)

    private enum StartCodingKeys: String, CodingKey { case _0 = "start" }
}

public struct HostDelegationStart: Codable, Equatable, Sendable {
    /// Minted by the source; repeats are idempotent.
    public var childID: String
    public var target: HostDelegationTarget
    public var agentID: String
    public var modelID: String?
    public var reasoning: String?
    public var role: String?
    /// The parent's state; this Mac can only lower it.
    public var autoRun: Bool
    public var prompt: String

    public init(
        childID: String, target: HostDelegationTarget, agentID: String, modelID: String?, reasoning: String?,
        role: String?, autoRun: Bool, prompt: String
    ) {
        self.childID = childID
        self.target = target
        self.agentID = agentID
        self.modelID = modelID
        self.reasoning = reasoning
        self.role = role
        self.autoRun = autoRun
        self.prompt = prompt
    }
}

public enum HostDelegationTarget: Codable, Equatable, Sendable {
    case worktree(WorktreeRef)
    /// This Mac picks where the new worktree goes.
    case newWorktree(projectID: String, branch: String, base: String, expectedBaseSHA: String?)

    private enum WorktreeCodingKeys: String, CodingKey { case _0 = "worktree" }
}

/// The answer to `HostDelegationRequest.discover`.
public struct HostDelegationDiscovery: Codable, Equatable, Sendable {
    public var access: RemoteDeviceAgentAccess
    public var projects: [ProjectSnapshot]
    public var worktrees: [WorktreeSnapshot]
    public var agents: [RemoteAgentOption]

    public init(access: RemoteDeviceAgentAccess, projects: [ProjectSnapshot], worktrees: [WorktreeSnapshot], agents: [RemoteAgentOption]) {
        self.access = access
        self.projects = projects
        self.worktrees = worktrees
        self.agents = agents
    }
}

/// The answers to `HostDelegationRequest`s.
public enum HostDelegationResponse: Codable, Equatable, Sendable {
    case discovered(HostDelegationDiscovery)
    /// `state` is an `ACPOrchestrationPublicState` raw value.
    case started(sessionID: String, state: String)
    /// When the prompt was accepted, epoch milliseconds by this host's clock,
    /// which is what its outcomes' turn starts are measured against.
    case sent(acceptedAt: Int64)
    /// `ACPOrchestrationReadResponse`, encoded.
    case read(data: Data)
    /// `ACPOrchestrationWaitResponse`, encoded.
    case status(data: Data)
    case interrupted(cancelRequested: Bool)
    /// `store` identifies the database the entries' `seq` counts in; nil
    /// from an older build.
    case outbox(entries: [ACPPeerOutboxEntry], hasMore: Bool, store: String? = nil)

    private enum DiscoveredCodingKeys: String, CodingKey { case _0 = "discovery" }
}

/// One git action on a worktree. Paths are relative to the worktree, as its
/// changes list them.
public enum HostWorktreeChange: Codable, Equatable, Sendable {
    case stage(paths: [String]), unstage(paths: [String]), discard(paths: [String])
    case commit(subject: String, body: String, amend: Bool)
    case push(forceWithLease: Bool), pull, fetch
    /// Stashes the worktree's changes (`host.worktrees.stash.v1`).
    case stash(message: String, includeUntracked: Bool)
    /// Act on a stash as listed (`host.worktrees.stash.v1`).
    case applyStash(HostStashRef), popStash(HostStashRef), dropStash(HostStashRef)
    /// Leave the in-progress operation of `kind`, the one the client saw
    /// (`host.worktrees.operations.v1`).
    case continueOperation(kind: HostOperationKind), skipOperation(kind: HostOperationKind), abortOperation(kind: HostOperationKind)
    /// Resolve a conflicted path, with or without an operation in progress
    /// (`host.worktrees.operations.v1`).
    case useOurs(path: String), useTheirs(path: String), keepDeleted(path: String), markResolved(path: String)
    /// Apply or undo one of the repository's commits, named by its SHA; a
    /// conflict leaves the operation in place (`host.worktrees.operations.v1`).
    case cherryPick(sha: String), revert(sha: String)
    /// Merge a listed branch into the worktree's, or rebase its branch onto
    /// one; a conflict leaves the operation in place (`host.worktrees.integrate.v1`).
    case merge(branch: String), rebase(onto: String)
    /// Edit a commit above the fold of `comparisonMode`, nil for the host's,
    /// replaying the commits above it, as its editor does
    /// (`host.worktrees.commitEdit.v1`).
    case editCommit(sha: String, edit: HostCommitEdit, comparisonMode: AppConfig.Changes.ChangesComparisonMode?)
    /// Take a manual checkpoint named `label`; answers `checkpointManifest`
    /// (`host.worktrees.checkpoints.v1`).
    case createCheckpoint(label: String)
    /// Delete a listed checkpoint (`host.worktrees.checkpoints.v1`).
    case deleteCheckpoint(id: CheckpointID)
    /// Restore the groups `groupIDs` of a listed checkpoint, as previewed at
    /// `fingerprint`, after a recovery checkpoint (`host.worktrees.checkpoints.v1`).
    case restoreCheckpoint(id: CheckpointID, groupIDs: Set<UUID>, fingerprint: String)
    /// Recover the worktree's interrupted checkpoint restores, back to the
    /// state each saved first; the one change a pending recovery lets through
    /// (`host.worktrees.checkpointRecovery.v1`).
    case recoverCheckpointRestore
    /// Stage, unstage or discard the `index`th hunk of `path`'s `stage` diff
    /// as the Mac was shown it, with `header` and `RemoteDiffHunk.linesHash`
    /// `linesHash` (`host.worktrees.hunks.v1`). Unstage takes the staged diff,
    /// stage and discard the unstaged one.
    case hunk(path: String, stage: ChangeStage, index: Int, header: String, linesHash: String, action: HostHunkAction)

    /// The capability beyond host.worktrees.git.v1 a change needs; nil for the original seven.
    public var capability: String? {
        switch self {
        case .stage, .unstage, .discard, .commit, .push, .pull, .fetch: nil
        case .stash, .applyStash, .popStash, .dropStash: HostProtocolCapability.worktreesStashV1
        case .continueOperation, .skipOperation, .abortOperation, .useOurs, .useTheirs, .keepDeleted, .markResolved, .cherryPick,
             .revert:
            HostProtocolCapability.worktreesOperationsV1
        case .editCommit: HostProtocolCapability.worktreesCommitEditV1
        case .merge, .rebase: HostProtocolCapability.worktreesIntegrateV1
        case .createCheckpoint, .deleteCheckpoint, .restoreCheckpoint: HostProtocolCapability.worktreesCheckpointsV1
        case .recoverCheckpointRestore: HostProtocolCapability.worktreesCheckpointRecoveryV1
        case .hunk: HostProtocolCapability.worktreesHunksV1
        }
    }

    /// The changes that leave or resolve an operation: the rebase gate lets only these through.
    public var leavesAnOperation: Bool {
        switch self {
        case .continueOperation, .skipOperation, .abortOperation, .useOurs, .useTheirs, .keepDeleted, .markResolved: true
        default: false
        }
    }
}

/// What `HostWorktreeChange.hunk` does with its hunk.
public enum HostHunkAction: String, Codable, Sendable {
    case stage, unstage, discard
}

/// One edit of a commit, as a paired Mac asks it.
public enum HostCommitEdit: Codable, Equatable, Sendable {
    case message(subject: String, body: String)
    case dropFile(path: String)
    /// The `index`th hunk of the commit's diff of `path`, which must have `header`.
    case dropHunk(path: String, index: Int, header: String)
}

/// The kind of a worktree's in-progress git operation, as a client names it.
public enum HostOperationKind: String, Codable, Sendable {
    case merge, rebase, cherryPick, revert

    public init(_ operation: MergeOperation) {
        switch operation {
        case .merge: self = .merge
        case .rebase: self = .rebase
        case .cherryPick: self = .cherryPick
        case .revert: self = .revert
        }
    }
}

/// One read of a worktree's code, as the Remote session requests of the same name.
public enum HostWorktreeRead: Codable, Equatable, Sendable {
    /// `base`, on these three reads, compares against that branch in place
    /// of the host's base branch; see `HostProtocolCapability.changesBaseV1`.
    case changes(comparisonMode: AppConfig.Changes.ChangesComparisonMode?, base: String? = nil)
    case fileDiff(path: String, stage: String?, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, base: String? = nil)
    /// `includeIgnored` also lists the nodes git ignores or excludes; see
    /// `HostProtocolCapability.filesIgnoredV1`. Nil reads as false.
    case files(
        path: String?, comparisonMode: AppConfig.Changes.ChangesComparisonMode?, includeIgnored: Bool? = nil, base: String? = nil
    )
    case commitFiles(sha: String)
    case commitDiff(sha: String, path: String)
    /// A range's files, answered as `.commitFiles` / `.commitFilesFailed`
    /// whose `sha` is `rangeSpec(base:head:threeDot:)`. Both ends are commit
    /// SHAs; `base` may also be `<sha>^`, a root commit's missing parent.
    case rangeFiles(base: String, head: String, threeDot: Bool)
    /// One file's diff across a range, answered as `.commitDiffResult` /
    /// `.commitDiffFailed` named by `rangeSpec(base:head:threeDot:)`.
    case rangeDiff(base: String, head: String, threeDot: Bool, path: String, originalPath: String?)
    case file(path: String)
    /// A file's raw bytes, for a preview: the working tree's when `revision`
    /// is nil. Answered as `.fileBytes` or `.fileUnavailable`.
    case fileBytes(path: String, revision: HostFileRevision?)
    /// An image referenced by a transcript, including screenshots outside the worktree.
    /// Answered as `.fileBytes` or `.fileUnavailable`.
    case transcriptImage(path: String)
    /// The commits that touched a file, newest first and following renames,
    /// up to `RemoteWorktreeFileAccess.maxHistoryEntries`. Answered as
    /// `.fileHistory` or `.fileHistoryFailed`.
    case fileHistory(path: String)

    /// How a range's replies name it: `base..head`, or `base...head` for
    /// a branch comparison from their merge base.
    public static func rangeSpec(base: String, head: String, threeDot: Bool) -> String {
        "\(base)\(threeDot ? "..." : "..")\(head)"
    }
}

/// A stored side of a file, in the forms the host's diff reads accept.
public enum HostFileRevision: Codable, Equatable, Sendable {
    case index
    /// HEAD, the old side of a staged change.
    case head
    /// The comparison ref the host's changes use, or HEAD without one;
    /// `base` names the branch they compare against, as the reads do.
    case base(comparisonMode: AppConfig.Changes.ChangesComparisonMode?, base: String? = nil)
    case commit(sha: String)
    /// The commit before `sha`: a root commit's has no file.
    case parent(sha: String)
    /// The commit a listed stash was made on, the old side of its diff.
    case stashBase(HostStashRef)
    /// A listed stash's file: from its saved tree, or with `untracked` from its untracked files.
    case stash(HostStashRef, untracked: Bool)
    /// The old side of a listed checkpoint's diff with the working tree.
    case checkpoint(id: CheckpointID)
    /// The old side of a range's diff, named as `HostWorktreeRead.rangeDiff` names the range.
    case rangeBase(base: String, head: String, threeDot: Bool)
    /// A side of pull or merge request review `sessionID`'s image diff: the
    /// commits its provider names to the host, never ones a Mac sends. The
    /// head with `after`, else what the provider diffs it from. Refused
    /// unless the host last served its diff at `head`.
    case providerReview(sessionID: String, after: Bool, head: String)
}

/// A session's recap as Summarize Session shows it. `isPartial`: it was
/// written from the newest turns only.
public struct HostSessionRecap: Codable, Equatable, Sendable {
    public var goal: String?
    public var completed: [String]
    public var blockers: [String]
    public var nextAction: String?
    public var isPartial: Bool

    public init(_ summary: SessionSummary) {
        goal = summary.goal
        completed = summary.completed
        blockers = summary.blockers
        nextAction = summary.nextAction
        isPartial = summary.isPartial
    }
}

/// A draft review as a worktree's Reviews list shows it.
public struct HostReviewSummary: Codable, Equatable, Sendable {
    /// Synthesized, never saved, for a local-changes review with no record.
    public var record: ReviewSessionRecord
    public var openCommentCount: Int
    public var sessionID: String { record.target.draftSessionID.rawValue }

    public init(record: ReviewSessionRecord, openCommentCount: Int) {
        self.record = record
        self.openCommentCount = openCommentCount
    }
}

/// A draft review with its comments, those on files that no longer differ included.
public struct HostReview: Codable, Equatable, Sendable {
    public var summary: HostReviewSummary
    public var comments: [ReviewDraftComment]
    /// Where each comment was last sent to an agent, by comment id; nil when none was.
    public var sent: [String: HostReviewSent]?

    public init(summary: HostReviewSummary, comments: [ReviewDraftComment], sent: [String: HostReviewSent]? = nil) {
        self.summary = summary
        self.comments = comments
        self.sent = sent
    }

    /// Leaves out a comment a newer host sends in a shape this Mac can't read.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        summary = try container.decode(HostReviewSummary.self, forKey: .summary)
        comments = try container.decode([Lossy<ReviewDraftComment>].self, forKey: .comments).compactMap(\.value)
        sent = try? container.decodeIfPresent([String: HostReviewSent].self, forKey: .sent)
    }
}

/// The agent a review comment was last sent to (`ReviewFeedbackHandoff`).
public struct HostReviewSent: Codable, Equatable, Sendable {
    public var title: String
    public var at: Date

    public init(title: String, at: Date) {
        self.title = title
        self.at = at
    }

    /// Each comment's latest delivered handoff; nil when there is none.
    public static func latest(in handoffs: [ReviewFeedbackHandoff]) -> [String: HostReviewSent]? {
        var sent: [String: HostReviewSent] = [:]
        for handoff in handoffs.sorted(by: { $0.createdAt < $1.createdAt }) where handoff.status != .failed {
            for id in handoff.commentIDs {
                sent[id] = HostReviewSent(title: handoff.target.title, at: handoff.createdAt)
            }
        }
        return sent.isEmpty ? nil : sent
    }
}

/// One change to a review's comments, as a paired Mac files it.
public enum HostReviewMutation: Codable, Equatable, Sendable {
    case add(fileID: DiffReviewFileID, path: String, originalPath: String?, anchor: ReviewDraftCommentAnchor, body: String)
    case edit(commentID: String, body: String)
    case delete(commentID: String)
    case resolve(commentID: String)
    case dismiss(commentID: String)
}

/// What a Mac publishes of a pull or merge request review.
public struct HostReviewPublish: Codable, Equatable, Sendable {
    public var decision: ProviderReviewDecision
    public var body: String
    /// Only these drafts; nil for every publishable one.
    public var draftIDs: [String]?
    /// The head the Mac showed, so comments anchor where it saw them.
    public var headSHA: String?

    public init(decision: ProviderReviewDecision, body: String, draftIDs: [String]?, headSHA: String?) {
        self.decision = decision
        self.body = body
        self.draftIDs = draftIDs
        self.headSHA = headSHA
    }
}

/// A pull or merge request as its provider shows it to the host's user.
public struct HostProviderReview: Codable, Equatable, Sendable {
    public var remote: CodeHostRemote
    /// With its threads.
    public var request: ReviewRequest
    public var capabilities: CodeHostProviderCapabilities
    /// The host's login; nil when it can't tell.
    public var account: String?
    /// The provider's raw unified diff; nil unless asked.
    public var diff: String?
    public var diffTruncated: Bool

    /// `RemoteTranscriptSync.maxMessageBytes`; well under `WebSocketFrame.maxPayloadLength`.
    public static let maxDiffBytes = 4 * 1024 * 1024

    public init(
        remote: CodeHostRemote, request: ReviewRequest, capabilities: CodeHostProviderCapabilities,
        account: String?, diff: String?, diffTruncated: Bool
    ) {
        self.remote = remote
        self.request = request
        self.capabilities = capabilities
        self.account = account
        self.diff = diff
        self.diffTruncated = diffTruncated
    }

    /// Within `maxBytes`, or cut just before the last "diff --git " header that starts within it.
    public static func capped(_ diff: String, maxBytes: Int = maxDiffBytes) -> (diff: String, truncated: Bool) {
        let bytes = Array(diff.utf8)
        guard bytes.count > maxBytes else { return (diff, false) }
        let header = Array("diff --git ".utf8)
        let cut = stride(from: min(maxBytes, bytes.count - header.count + 1) - 1, through: 0, by: -1).first { start in
            (start == 0 || bytes[start - 1] == UInt8(ascii: "\n")) && bytes[start..<start + header.count].elementsEqual(header)
        } ?? 0
        return (String(decoding: bytes[..<cut], as: UTF8.self), true)
    }
}

/// How far a worktree's branch is from its upstream, as a sidebar row shows it.
public struct HostUpstreamStatus: Codable, Hashable, Sendable {
    /// The remote-tracking ref, such as `origin/main`.
    public var ref: String
    public var ahead: Int
    public var behind: Int

    public init(ref: String, ahead: Int, behind: Int) {
        self.ref = ref
        self.ahead = ahead
        self.behind = behind
    }
}

/// A stash as a Mac saw it listed: the host acts on it only while `ref`
/// still names `sha`.
public struct HostStashRef: Codable, Hashable, Sendable {
    public var ref: String
    public var sha: String

    public init(ref: String, sha: String) {
        self.ref = ref
        self.sha = sha
    }

    public init(_ stash: GitStash) {
        self.init(ref: stash.ref, sha: stash.sha)
    }
}

/// One file's diff, as a commit's is sent.
public struct HostDiff: Codable, Equatable, Sendable {
    public var hunks: [RemoteDiffHunk]
    public var truncated: Bool
    /// A metadata summary, or why there are no hunks.
    public var note: String?

    public init(hunks: [RemoteDiffHunk], truncated: Bool, note: String?) {
        self.hunks = hunks
        self.truncated = truncated
        self.note = note
    }

    /// Capped as a commit diff is (`RemoteWorktreeFileAccess.truncateHunks`); a binary diff
    /// has no hunks and the note "Binary files cannot be shown."
    public init(_ diff: ParsedDiff) {
        guard !diff.isBinary else {
            self.init(hunks: [], truncated: false, note: "Binary files cannot be shown.")
            return
        }
        let capped = RemoteWorktreeFileAccess.truncateHunks(diff.hunks)
        self.init(hunks: capped.hunks.map(RemoteDiffHunk.init), truncated: capped.truncated, note: diff.metadataSummary)
    }
}

/// An element that decodes as nil when it is in a shape this side can't read.
private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

extension KeyedDecodingContainer {
    /// Picked over the generic `decode` by `HostResponse.reviews`'s
    /// synthesized decoding: a review of a kind a newer host added is left
    /// out, not the whole list.
    fileprivate func decode(_ type: [HostReviewSummary].Type, forKey key: Key) throws -> [HostReviewSummary] {
        try decode([Lossy<HostReviewSummary>].self, forKey: key).compactMap(\.value)
    }
}

/// A run script as a worktree's Run tab lists it.
public struct HostRunScript: Codable, Equatable, Sendable {
    public var scope: RunScriptScope
    public var fileName: String
    public var name: String
    /// Working directory relative to the worktree root. Nil = worktree root.
    public var cwd: String?
    /// Where a run executes: the host and working directory.
    public var target: RunExecutionTarget

    public var key: String { "\(scope.rawValue):\(fileName)" }

    public init(scope: RunScriptScope, fileName: String, name: String, cwd: String?, target: RunExecutionTarget) {
        self.scope = scope
        self.fileName = fileName
        self.name = name
        self.cwd = cwd
        self.target = target
    }

    public init(_ script: RunScript, target: RunExecutionTarget) {
        self.init(scope: script.scope, fileName: script.fileName, name: script.displayName, cwd: script.cwd, target: target)
    }
}

/// A paired Mac as `alas-host peers list` shows it; never its token.
public struct HostPeerSummary: Codable, Equatable, Sendable {
    public var id: String
    public var serverId: String
    public var name: String
    public var origins: [String]
    /// Nil for a peer that never completed reciprocal pairing, or from an older host.
    public var agentAccess: RemoteDeviceAgentAccess?
    /// What this host's token for the peer may do there. Nil when it holds
    /// none, or from an older host.
    public var tokenScope: RemoteDeviceScope?

    public init(id: String, serverId: String, name: String, origins: [String], agentAccess: RemoteDeviceAgentAccess? = nil,
                tokenScope: RemoteDeviceScope? = nil) {
        self.id = id
        self.serverId = serverId
        self.name = name
        self.origins = origins
        self.agentAccess = agentAccess
        self.tokenScope = tokenScope
    }

    /// The peer `query` names: its id or server id, else a name only one peer has.
    public static func resolve(_ query: String, in peers: [HostPeerSummary]) throws -> HostPeerSummary {
        if let peer = peers.first(where: { $0.id == query || $0.serverId == query }) { return peer }
        let named = peers.filter { $0.name == query }
        if named.count == 1 { return named[0] }
        if named.isEmpty { throw HostError.failed(message: "No paired Mac has the id, name or server id \(query).") }
        let candidates = named.map { "  \($0.id)  \($0.name)" }.joined(separator: "\n")
        throw HostError.failed(message: "More than one paired Mac is named \(query); remove one by id:\n\(candidates)")
    }
}

/// A browser paired with a host, as `alas-host browsers list` shows it.
public struct HostBrowserSummary: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var lastSeenAt: Date?
    public var allowsTerminals: Bool

    public init(_ device: RemoteDevice) {
        id = device.id
        name = device.name
        lastSeenAt = device.lastSeenAt
        allowsTerminals = device.allowsTerminals
    }

    /// The browser `query` names: its id, else a name only one browser has.
    public static func resolve(_ query: String, in browsers: [HostBrowserSummary]) throws -> HostBrowserSummary {
        if let browser = browsers.first(where: { $0.id == query }) { return browser }
        let named = browsers.filter { $0.name == query }
        if named.count == 1 { return named[0] }
        if named.isEmpty { throw HostError.failed(message: "No paired browser has the id or name \(query).") }
        let candidates = named.map { "  \($0.id)  \($0.name)" }.joined(separator: "\n")
        throw HostError.failed(message: "More than one paired browser is named \(query); use its id:\n\(candidates)")
    }
}

public enum HostServerMessage: Codable, Equatable, Sendable {
    case response(id: Int, result: HostResponse)
    /// The subscription's next events, coalesced per key, and the cursor
    /// they reach: a client that reconnects subscribes after it.
    case events(events: [HostEvent], cursor: HostCursor)
}

public enum HostResponse: Codable, Equatable, Sendable {
    case snapshot(snapshot: HostSnapshot)
    case subscribed
    case unsubscribed
    case sessions(sessions: [HostSessionSummary])
    case project(project: ProjectSnapshot)
    case worktree(worktree: Worktree)
    /// The verb finished and has nothing to return.
    case done
    case workspaceCheckouts(checkouts: [WorkspaceCheckoutSnapshot])
    case workspaceCheckout(checkout: WorkspaceCheckoutSnapshot)
    case runStart(start: RunStart)
    case session(session: HostSessionSummary)
    case capabilities(capabilities: [String])
    case runOutput(output: HostRunOutput)
    /// `link` is absent from an older host, and where the host has no address for one.
    case remotePairingCode(code: String, expiresAt: Date, link: String?)
    case peers(peers: [HostPeerSummary])
    case browsers(browsers: [HostBrowserSummary])
    /// The message a session in the worktree gets for the same read, with
    /// the worktree's id as its `sessionId`. Indirect: a Remote message
    /// carries host messages.
    indirect case worktreeRead(reply: RemoteServerMessage)
    /// The answer to `listRunScripts`.
    case runScripts(scripts: [HostRunScript])
    /// The answer to `attention`.
    case attention(items: [RemoteAttentionItem])
    /// The answer to `commitMessageInput`.
    case commitMessageInput(input: CommitMessageSuggestionInput)
    /// The answer to `writeCommitMessage`.
    case commitMessage(subject: String, body: String)
    /// The answer to `reviewRequestDraft`.
    case reviewRequestDraft(draft: HostReviewRequestDraft)
    /// The answer to `writeReviewRequestMessage`.
    case reviewRequestMessage(title: String, body: String)
    /// The answer to `createReviewRequest`.
    case reviewRequestCreated(url: URL)
    /// The answer to `publishCommit`: the branch's request, nil when the host
    /// could not read it back.
    case commitPublished(reviewRequestURL: URL?)
    /// The answer to `reviewStatus`; nil when the host could not read it.
    case reviewStatus(snapshot: ReviewLoopSnapshot?)
    /// The answer to `conflictedFile`.
    case conflictedFile(file: ConflictedFile?)
    /// The answer to `proposeConflictResolution`.
    case conflictResolution(text: String)
    /// The answer to `resolveAllConflicts`: what the agent printed.
    case conflictsResolvedByAgent(output: String)
    /// The answer to `artifactRail`.
    case artifactRail(rail: HostArtifactRail)
    /// The answer to `artifactVersion`.
    case artifactVersion(read: HostArtifactVersionRead)
    /// The answer to `mergeReviewRequest`: merged, or added to a merge queue.
    case reviewRequestMerged(queued: Bool)
    /// The answer to `ggStack`.
    case ggStack(read: HostGGStackRead)
    /// The answer to `listReviews`.
    case reviews(reviews: [HostReviewSummary])
    /// The answer to `readReview`.
    case review(review: HostReview)
    /// The answer to `readProviderReview`.
    case providerReview(review: HostProviderReview)
    /// The answer to `mutateReviewThread`.
    case reviewThreadMutated(result: ProviderThreadMutationResult)
    /// The answer to `publishReview`, warnings included.
    case reviewPublished(result: ProviderReviewPublishResult)
    /// The answer to `reviewAgentTargets`.
    case reviewAgentTargets(targets: [ReviewFeedbackAgentTarget])
    /// The answer to `sessionRecap`.
    case sessionRecap(recap: HostSessionRecap)
    /// The answer to `sendReviewToAgent`, once the agent took the turn.
    case reviewSentToAgent
    /// The answer to `listStashes`.
    case stashes(stashes: [GitStash])
    /// The answer to `stashFiles`.
    case stashFiles(files: [GitStashFile])
    /// The answer to `upstreamStatus`: nil for a branch without an upstream.
    case upstreamStatus(status: HostUpstreamStatus?)
    /// The answer to `stashDiff`.
    case diff(diff: HostDiff)
    /// The answer to `commitDetails`, its files capped as a commit's files read is.
    case commitDetails(details: CommitDetails)
    /// The answer to `searchFiles`: at most the dialog's 50 rows, best first.
    case fileMatches(matches: [HostFileMatch])
    /// The answer to `searchContent`: the hits found before the dialog's
    /// caps, and why the search stopped short, if it did.
    case contentMatches(matches: [HostContentMatch], failure: HostContentSearchFailure?)
    /// A page of commits, newest first; see `HostRequest.olderCommits`.
    /// `aheadCount` of them, first, are still ahead of the comparison ref asked about.
    case commits(commits: [CommitInfo], aheadCount: Int? = nil)
    /// The answer to an `editCommit` change.
    case commitEdited(result: CommitEditResult)
    /// The answer to `listCheckpoints`. `interruptedRestore` is nil from a
    /// host older than `host.worktrees.checkpointRecovery.v1`.
    case checkpoints(catalog: CheckpointCatalogSnapshot, interruptedRestore: Bool? = nil)
    /// The answer to `checkpointManifest` and a `createCheckpoint` change.
    case checkpointManifest(manifest: WorktreeCheckpointManifest)
    /// The answer to `checkpointRestorePreview`.
    case checkpointRestorePreview(preview: CheckpointRestorePreview)
    /// The answer to `writeFile`: the version now on disk.
    case fileWritten(version: WorktreeFileVersion)
    /// The answer to `delegation`, except a `send`'s.
    case delegation(HostDelegationResponse)
    case failure(error: HostError)

    private enum DelegationCodingKeys: String, CodingKey { case _0 = "response" }
}

/// Why the host did not do what a request asked: the domain's own typed
/// refusal where there is one.
public enum HostError: Error, Codable, Equatable, Sendable {
    /// The host speaks `supported` and not the message's version.
    case unsupportedVersion(supported: Int)
    case invalidRequest(reason: String)
    /// A project, worktree or script the request names does not exist.
    case notFound(what: String)
    /// Another operation holds the worktree.
    case operationInProgress
    /// A session, run or terminal is live in one of the project's worktrees.
    case projectBusy
    case project(error: ProjectCreationError)
    case worktreeCreation(refusal: WorktreeCreationRefusal)
    case worktreeCreationFailed(message: String)
    case worktreeDeletion(refusal: WorktreeDeletionRefusal)
    case worktreeArchive(refusal: WorktreeArchiveRefusal)
    case workspace(error: WorkspaceAutomationError)
    case session(refusal: SessionRefusal)
    case failed(message: String)
    /// The caller's device never proved the identity it paired with, so this
    /// host will not attribute delegated work to it. Pairing again fixes it.
    case peerIdentityUnproven
    /// The file is no longer at the version the client named: `current`, or nil when it is gone.
    case fileChanged(current: WorktreeFileVersion?)
}

/// A worktree's gg stack as its host sees it.
public struct HostGGStackRead: Codable, Equatable, Sendable {
    /// Nil when the worktree's branch is not a stack.
    public var stack: GGStack?
    /// Why a worktree meant to be a stack shows none: gg is missing or
    /// unconfigured on the host, or could not read it.
    public var problem: String?
    /// Whether a gg operation Alas ran is paused on a conflict, waiting for
    /// Continue or Abort; nil from a host before `ggStackAction`.
    public var isPaused: Bool?

    public init(stack: GGStack?, problem: String?, isPaused: Bool? = nil) {
        self.stack = stack
        self.problem = problem
        self.isPaused = isPaused
    }
}

/// What a Mac runs on a host worktree's gg stack.
public enum HostGGStackAction: String, Codable, Sendable {
    /// `gg sync`: pushes the stack and opens or updates its pull requests.
    case sync
    /// `gg rebase` onto the stack's base.
    case rebase
    /// Resumes or rolls back the paused gg operation.
    case continueOperation, abortOperation
    /// Amends the staged changes into the current stack commit, or absorbs
    /// them into the stack commits they belong to, as the Prepare card does
    /// (`host.worktrees.ggStackStaged.v1`).
    case amendCurrent, absorbStaged
}

/// What the Artifacts tab's row menu does to an artifact.
public enum HostArtifactChange: String, Codable, Sendable {
    /// Marks a published artifact to outlive its worktree, or stops that.
    case keep, unkeep
    /// Removes the file and, for a published artifact, its Versions.
    case delete
}

/// A worktree's Artifacts tab, as the host lists it.
public struct HostArtifactRail: Codable, Equatable, Sendable {
    /// The artifacts folder, relative to the worktree.
    public let folder: String
    /// Newest publish first.
    public let published: [ArtifactRailRow]
    /// Newest modification first.
    public let unpublished: [ArtifactRailRow]
    /// Whether the folder holds more files than it lists.
    public let isTruncated: Bool
    /// How many Versions each published artifact keeps, by path, for the
    /// delete confirmation; nil from a host before it sent them.
    public var versionCounts: [String: Int]?
    /// Kept artifacts of the scope's other owners, live or gone, newest
    /// publish first; nil from a host before it sent them.
    public var kept: [ArtifactKeptItem]?

    public init(folder: String, published: [ArtifactRailRow], unpublished: [ArtifactRailRow], isTruncated: Bool) {
        self.folder = folder
        self.published = published
        self.unpublished = unpublished
        self.isTruncated = isTruncated
    }
}

/// One Version of a worktree's published artifact, read for a peer.
public struct HostArtifactVersionRead: Codable, Equatable, Sendable {
    public let kind: ArtifactKind
    /// Every Version the host keeps, oldest first.
    public let versions: [ArtifactVersion]
    /// The Version `data` holds.
    public let number: Int
    /// Nil when the Version is over `RemoteArtifactAccess.maxBytes`: the
    /// other Versions stay listed and readable.
    public let data: Data?

    public init(kind: ArtifactKind, versions: [ArtifactVersion], number: Int, data: Data?) {
        self.kind = kind
        self.versions = versions
        self.number = number
        self.data = data
    }
}

/// What the Create PR editor starts from for a peer: the branch's commits
/// since `baseBranch`, as of `headSHA`.
public struct HostReviewRequestDraft: Codable, Equatable, Sendable {
    public let baseBranch: String
    public let headSHA: String?
    public let commitSubjects: [String]
    /// The body of the only commit, which the editor starts from with its subject.
    public let singleCommitBody: String?
    public let hasUncommittedChanges: Bool
    /// Where the branch forks from the base, read with `headSHA`: the editor
    /// shows the diff between them. Nil when Git finds none, or from a host
    /// that predates it.
    public let mergeBaseSHA: String?

    public init(
        baseBranch: String, headSHA: String?, commitSubjects: [String], singleCommitBody: String?, hasUncommittedChanges: Bool,
        mergeBaseSHA: String? = nil
    ) {
        self.baseBranch = baseBranch
        self.headSHA = headSHA
        self.commitSubjects = commitSubjects
        self.singleCommitBody = singleCommitBody
        self.hasUncommittedChanges = hasUncommittedChanges
        self.mergeBaseSHA = mergeBaseSHA
    }
}

/// How `searchContent` matches, as the search dialog's toggles set it.
public struct HostContentSearchOptions: Codable, Equatable, Sendable {
    public var caseSensitive: Bool
    public var wholeWord: Bool
    public var regex: Bool

    public init(caseSensitive: Bool, wholeWord: Bool, regex: Bool) {
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.regex = regex
    }
}

/// One `searchFiles` row: a worktree-relative path, the indices of its
/// matched characters, and its git status letter, if any.
public struct HostFileMatch: Codable, Equatable, Sendable {
    public let path: String
    public let matchIndices: [Int]
    public let status: String?
    public let score: Double

    public init(path: String, matchIndices: [Int], status: String?, score: Double) {
        self.path = path
        self.matchIndices = matchIndices
        self.status = status
        self.score = score
    }
}

/// One `searchContent` hit. `line` and `column` are 1-based; the match
/// runs over `matchStart..<matchEnd` characters of `snippet`, when known.
public struct HostContentMatch: Codable, Equatable, Sendable {
    public let path: String
    public let line: Int
    public let column: Int
    public let revealColumn: Int?
    public let snippet: String
    public let matchStart: Int?
    public let matchEnd: Int?

    public init(path: String, line: Int, column: Int, revealColumn: Int?, snippet: String, matchStart: Int?, matchEnd: Int?) {
        self.path = path
        self.line = line
        self.column = column
        self.revealColumn = revealColumn
        self.snippet = snippet
        self.matchStart = matchStart
        self.matchEnd = matchEnd
    }
}

/// Why a content search on the host stopped short.
public enum HostContentSearchFailure: String, Codable, Equatable, Sendable {
    /// The host has no ripgrep.
    case searchToolMissing
    /// The search tool rejected the pattern.
    case invalidPattern
    /// Some files could not be searched.
    case failed
}
