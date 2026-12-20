import SwiftUI

/// The right pane for a selected peer worktree: its changes and files, and
/// its sessions. Changes are read-only unless the host serves git actions;
/// Run is offered by hosts that serve their scripts; schedules only make
/// sense on this Mac and are not offered.
struct NativePeerRightPaneView: View {
    @Bindable var state: AppState
    @Bindable var client: NativePeerSessions
    var collapsed: Bool = false
    static let changesPollInterval: Duration = .seconds(5)

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeTab: RightPaneTab = .changes
    @State private var openPaths: Set<String> = []
    @State private var bookmarkOpenPaths: Set<String> = []
    @State private var railBodyWidth: Double = 0
    /// Bumped on each poll, so the Run tab reads its scripts again.
    @State private var runRefreshGeneration = 0
    /// The git target's review status, as the host reads it.
    @State private var reviewLoop = ReviewLoopState(worktreePath: URL(fileURLWithPath: "/"), baseBranch: "")
    /// The selected worktree's gg stack on the host; nil when it isn't one.
    @State private var ggStack: HostGGStackRead?
    @State private var ggStackRefreshing = false
    @State private var ggStackRunning: NativePeerGGStackOperation?
    /// The running operation's own; a reply for an earlier one clears nothing.
    @State private var ggStackRunningToken: UUID?
    /// Why the last sync failed, shown on the Prepare card until dismissed or another operation starts.
    @State private var ggSyncFailure: String?
    /// The entry a land waits on confirmation to stop at.
    @State private var pendingGGLand: (stackName: String, entry: GGStackEntry, scope: [String])?
    @State private var ggReorder: GGReorderPresentation?
    @State private var gitError: String?
    /// The host and worktree (as `gitTargetKey`) whose Resolve all with agent runs, and how the last one ended.
    @State private var resolvingAll: String?
    @State private var resolveAllReport: String?
    @State private var pendingDiscard: PendingDiscard?
    @State private var commitTarget: (serverId: String, worktree: PeerHostWorktree)?
    /// The worktree the Create PR editor is open for.
    @State private var reviewDraftTarget: (serverId: String, worktree: PeerHostWorktree)?
    @State private var pullInFlight = false
    /// The git target's draft reviews, as the host lists them.
    @State private var reviews: [HostReviewSummary] = []
    @State private var reviewsExpanded = true
    /// The git target's stashes, as the host lists them; nil while it serves none.
    @State private var stashes: [GitStash]?
    /// Each open stash's files, by ref.
    @State private var stashFiles: [String: NativePeerWorkspace.Load<[GitStashFile]>] = [:]
    @State private var pendingStashDrop: PendingStashDrop?
    /// Bumped by each stash list read, so only the latest one lands.
    @State private var stashReadGeneration = 0
    /// The worktree "Stash Changes…" was chosen for, while its sheet shows.
    @State private var stashChangesTarget: (serverId: String, worktree: PeerHostWorktree)?
    /// The commit chosen to cherry-pick (`.cherryPick`) or revert (`.revert`), while its confirmation shows.
    @State private var pendingCommitAction: (kind: HostOperationKind, commit: RemoteCommit)?
    /// The review drawer's Merge, waiting for its confirmation, and what the host answered.
    @State private var pendingMerge: ReviewLoopSnapshot?
    @State private var mergeQueued = false
    /// The git target's checkpoints, as the host lists them; nil while it serves none.
    @State private var checkpoints: CheckpointCatalogSnapshot?
    /// Whether a restore on the host was interrupted, and the last Recover's error.
    @State private var checkpointRestoreInterrupted = false
    @State private var checkpointRecoveryError: String?
    @State private var checkpointsExpanded = true
    /// Each expanded checkpoint's manifest, and the page of its files shown, by id.
    @State private var checkpointManifests: [CheckpointID: NativePeerWorkspace.Load<WorktreeCheckpointManifest>] = [:]
    @State private var checkpointPages: [CheckpointID: Int] = [:]
    /// Bumped by each checkpoint list read, so only the latest one lands.
    @State private var checkpointReadGeneration = 0
    /// While a checkpoint is taken, previewed or restored.
    @State private var checkpointInFlight = false
    @State private var creatingCheckpoint = false
    @State private var checkpointCreateError: String?
    @State private var checkpointRestorePreview: CheckpointRestorePreview?
    @State private var checkpointRestoreError: String?
    @State private var pendingCheckpointDeletion: WorktreeCheckpointSummary?
    /// Whether the branch picker merges into the git target or rebases it, while it shows.
    @State private var integrateKind: IntegrateKind?
    @State private var integrateBranch = ""
    /// The git target's project branches for the picker; nil while the host has not answered.
    @State private var integrateBranches: NativePeerNewSession.Branches?
    /// The host's branches for the Commits header's base selector, read when it opens.
    @State private var baseBranches: NativePeerNewSession.Branches?

    var body: some View {
        // Split so each part type-checks in reasonable time.
        checkpointPrompts(prompts(commitPrompts(changePrompts(content))))
    }

    @ViewBuilder
    private var content: some View {
        let tabs = self.tabs
        let override = state.config.sidebarChromeOverride(forThemeId: state.themeStore.current.id)
        ZStack {
            SidebarMaterialBackground(
                choice: state.config.sidebarMaterial,
                backgroundOpacity: override.backgroundOpacity
            )
            HStack(spacing: 0) {
                if !collapsed {
                    VStack(spacing: 0) {
                        toolbar(shownTab(in: tabs))
                        tabContent(shownTab(in: tabs))
                            .scrollIndicators(.hidden)
                    }
                    // Short content (a one-line message) must not let the
                    // stack shrink and float to the vertical center.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { railBodyWidth = $0 }
                    .transition(PaneCollapseMotion.transition(
                        edge: .trailing,
                        width: railBodyWidth,
                        reduceMotion: reduceMotion
                    ))
                }
                RightPaneRail(
                    activeTab: shownTab(in: tabs),
                    collapsed: collapsed,
                    changesCount: changesCount,
                    activeAgentCount: peerAgentRollup.active.count,
                    activeRunCount: activeRunCount,
                    tabs: tabs,
                    onAction: { handle($0, tabs: tabs) }
                )
            }
            .sidebarChromeTheme(textContrast: override.textContrast)
        }
        .onReceive(NotificationCenter.default.publisher(for: .alasSelectRightPaneTab)) { notification in
            guard let raw = notification.object as? String,
                  let tab = RightPaneTab(rawValue: raw),
                  tabs.contains(tab)
            else { return }
            handle(RightPaneRailAction.resolve(tapped: tab, active: shownTab(in: tabs), collapsed: collapsed), tabs: tabs)
        }
        .onChange(of: state.pendingPeerRightPaneTab, initial: true) { _, pending in
            guard let pending else { return }
            state.pendingPeerRightPaneTab = nil
            guard tabs.contains(pending) else { return }
            handle(collapsed ? .expand(pending) : .select(pending), tabs: tabs)
        }
        .onChange(of: client.selectedWorktree) { _, _ in
            openPaths = []
            gitError = nil
            pendingDiscard = nil
            pendingStashDrop = nil
            pendingCommitAction = nil
            pendingCheckpointDeletion = nil
            integrateKind = nil
        }
        .onChange(of: state.config.changes.comparisonMode) { _, _ in
            client.reloadWorkspace()
        }
        .onChange(of: state.config.files.showIgnored) { _, _ in
            client.showIgnoredFilesChanged()
        }
        .onChange(of: gitTargetKey, initial: true) { _, _ in
            // The previous worktree's pill and reviews must not stand in until the new read.
            reviewLoop.showHostSnapshot(nil)
            reviews = []
            stashes = nil
            stashFiles = [:]
            checkpoints = nil
            checkpointRestoreInterrupted = false
            checkpointRecoveryError = nil
            checkpointManifests = [:]
            checkpointPages = [:]
            creatingCheckpoint = false
            checkpointRestorePreview = nil
            ggStack = nil
            ggStackRunning = nil
            resolveAllReport = nil
            ggStackRunningToken = nil
            ggSyncFailure = nil
            pendingGGLand = nil
            ggReorder = nil
            client.hosts?.followGit(gitTarget?.worktree, serverId: gitTarget?.serverId)
        }
        .onDisappear { client.hosts?.followGit(nil, serverId: nil) }
        // Once per follow sent: the host repeats no unchanged status to a new subscription.
        .task(id: client.hosts?.gitFollowKey) { await readReviewStatus() }
        .task(id: client.hosts?.gitFollowKey) { await readGGStack(refresh: true) }
        .onChange(of: liveReviewStatus) { _, status in reviewLoop.showHostSnapshot(status) }
        .task(id: reviewsKey) { await readReviews() }
        .task(id: stashesKey) { await readStashes() }
        // There is no refresh button: while shown, the changes are read again.
        .task(id: collapsed ? nil : gitTargetKey ?? client.selectedSessionId) {
            guard !collapsed else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.changesPollInterval)
                guard !Task.isCancelled, NSApp.isActive else { continue }
                client.pollChanges()
                // These can change on the host while the changes stay the
                // same: global run scripts live outside the repository.
                runRefreshGeneration += 1
                await readStashes()
                await readCheckpoints()
                await readGGStack(refresh: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !collapsed { client.pollChanges() }
        }
        // A pop or apply changes the list as well. A refresh keeps the loaded
        // changes until the new ones land, so an unchanged list fires nothing:
        // stash actions read the stashes themselves.
        .onChange(of: client.workspace.changes) { _, changes in
            if case .loaded = changes {
                Task { await readStashes() }
                Task { await readCheckpoints() }
            }
        }
    }

    /// The discard and stash-drop confirmations.
    private func changePrompts(_ content: some View) -> some View {
        content
        .alert(
            PendingDiscard.alertTitle(for: pendingDiscard ?? .placeholder),
            isPresented: Binding(
                get: { pendingDiscard != nil },
                set: { if !$0 { pendingDiscard = nil } }
            ),
            presenting: pendingDiscard,
            actions: { pending in
                Button("Discard", role: .destructive) {
                    pendingDiscard = nil
                    if let gitTarget { runGit(.discard(paths: pending.paths), on: gitTarget) }
                }
                Button("Cancel", role: .cancel) { pendingDiscard = nil }
            },
            message: { pending in
                Text(PendingDiscard.alertMessage(for: pending))
            }
        )
        .alert(
            PendingStashDrop.alertTitle(for: pendingStashDrop ?? .placeholder),
            isPresented: Binding(
                get: { pendingStashDrop != nil },
                set: { if !$0 { pendingStashDrop = nil } }
            ),
            presenting: pendingStashDrop,
            actions: { pending in
                Button("Drop", role: .destructive) {
                    pendingStashDrop = nil
                    if let gitTarget { runStashChange(.dropStash(HostStashRef(pending.stash)), on: gitTarget) }
                }
                Button("Cancel", role: .cancel) { pendingStashDrop = nil }
            },
            message: { pending in
                Text(PendingStashDrop.alertMessage(for: pending))
            }
        )
    }

    /// The cherry-pick and revert confirmations.
    private func commitPrompts(_ content: some View) -> some View {
        content
        // The local copy: RightPaneView's cherry-pick alert and CommitRow's revert dialog.
        .alert(
            "Cherry-pick commit?",
            isPresented: Binding(
                get: { pendingCommitAction?.kind == .cherryPick },
                set: { if !$0 { pendingCommitAction = nil } }
            ),
            presenting: pendingCommitAction?.commit,
            actions: { commit in
                Button("Cherry-pick \(commit.revision.prefix(7))") { confirmCommitAction(.cherryPick(sha: commit.revision)) }
                Button("Cancel", role: .cancel) { pendingCommitAction = nil }
            },
            message: { _ in
                Text("Apply this commit to the current branch.")
            }
        )
        .confirmationDialog(
            "Revert commit?",
            isPresented: Binding(
                get: { pendingCommitAction?.kind == .revert },
                set: { if !$0 { pendingCommitAction = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingCommitAction?.commit,
            actions: { commit in
                Button("Revert \(String(commit.revision.prefix(7)))", role: .destructive) {
                    confirmCommitAction(.revert(sha: commit.revision))
                }
                Button("Cancel", role: .cancel) { pendingCommitAction = nil }
            },
            message: { _ in
                Text("Create a new commit that reverses this commit.")
            }
        )
    }

    /// The commit, Create PR and stash sheets.
    private func prompts(_ content: some View) -> some View {
        content
        .sheet(isPresented: Binding(
            get: { reviewDraftTarget != nil },
            set: { if !$0 { reviewDraftTarget = nil } }
        )) {
            if let reviewDraftTarget, let hosts = client.hosts, let kind = reviewLoop.snapshot?.remote?.kind {
                reviewRequestSheet(reviewDraftTarget, kind: kind, hosts: hosts)
            }
        }
        .sheet(isPresented: Binding(
            get: { commitTarget != nil },
            set: { if !$0 { commitTarget = nil } }
        )) {
            if let commitTarget, let hosts = client.hosts {
                commitSheet(commitTarget, hosts: hosts)
            }
        }
        .sheet(isPresented: Binding(
            get: { stashChangesTarget != nil },
            set: { if !$0 { stashChangesTarget = nil } }
        )) {
            if let target = stashChangesTarget {
                StashChangesSheet(
                    onStash: { message, includeUntracked in
                        stashChangesTarget = nil
                        runStashChange(.stash(message: message, includeUntracked: includeUntracked), on: target)
                    },
                    onCancel: { stashChangesTarget = nil }
                )
            }
        }
    }

    /// The local toolbar's leading text for `tab`: the branch on Changes,
    /// a summary elsewhere. The peer's name already shows in the tab bar.
    private func toolbar(_ tab: RightPaneTab) -> some View {
        let group = client.selectedWorktreeGroup
        let waiting = peerAgentRollup.active.count { $0.state == .awaitingInput || $0.state == .permissionRequest }
        return HStack(spacing: 6) {
            // Only Changes names a branch, so only it gets the branch icon.
            if tab == .changes {
                Icon(name: "branch", size: 10, color: theme.color("fg-muted"))
            }
            Text(RightPaneToolbarModel.leading(
                for: tab,
                branch: group?.isDetached == true ? "" : group?.worktree?.branch ?? "",
                activeAgentCount: peerAgentRollup.active.count,
                waitingAgentCount: waiting,
                runningScriptNames: runningScriptNames
            ))
                .font(scale.caption.font(weight: .regular))
                .foregroundColor(theme.color("fg-muted"))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            WindowDragHandle()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // As the local toolbar, for a host that searches its worktrees.
            if RightPaneToolbarModel.trailing(for: tab) == .search, client.hostSearchTarget != nil {
                ToolbarBtn(icon: "search", tooltip: "Search files", action: { state.openSearchOverlay() })
                    .layoutPriority(2)
            }
            // Only hosts that list ignored files when asked get the toggle.
            if RightPaneToolbarModel.showsOverflowMenu(for: tab), client.canShowIgnoredFiles {
                RightPaneOverflowMenu(showIgnored: state.config.files.showIgnored) {
                    state.config.files.showIgnored.toggle()
                    state.saveConfig()
                }
                .layoutPriority(2)
            }
        }
        .padding(.leading, scale.space[2])
        .padding(.trailing, scale.space[1])
        .frame(height: 34)
        .background(theme.color("bg-2"))
        .overlay(Divider().opacity(0.5), alignment: .bottom)
    }

    /// The Commits header's chips: behind upstream with its pull, then the
    /// branch operations, where the local Changes tab keeps them.
    private var commitsAccessory: AnyView? {
        guard gitTarget != nil else { return nil }
        return AnyView(HStack(spacing: 6) {
            // The branch's pull or merge request, as the local header leads
            // with it; a stack shows its own requests instead.
            if let request = CommitsSectionView.headerReviewRequest(
                reviewLoop.snapshot?.reviewRequest, ggStack: ggStack?.stack
            ) {
                if let status = GGCIStatus.rollup(of: request) {
                    GGCIDot(status: status)
                }
                GGStackChip(model: .model(for: request), onTap: { handleReviewAction(.openReviewRequest) }, compact: true)
            }
            if let behind = behindBase {
                BehindChip(count: behind.count, role: .base, ref: behind.ref)
                    .help("\(behind.count) behind \(behind.ref)")
            }
            if let gitTarget, let local = behindUpstream {
                BehindChip(
                    count: local.upstreamAheadCommitCount,
                    role: .upstream,
                    inFlight: pullInFlight,
                    onTap: { pull(gitTarget) },
                    ref: local.upstreamRemoteName.map { "\($0)/\(local.upstreamBranchName ?? local.branchName)" }
                )
            }
            if let gitTarget, client.canPickComparisonBase {
                baseBranchSelector(gitTarget)
            }
            if let gitTarget {
                Menu {
                    // Here as well as in the Working tree header, so a message-only amend
                    // is reachable with nothing staged or changed.
                    Button("Commit…") { commitTarget = gitTarget }
                    if client.hosts?.servesCheckpoints(serverId: gitTarget.serverId) == true {
                        Button("Create Checkpoint…") { beginCheckpointCreation() }
                    }
                    if client.hosts?.servesIntegrate(serverId: gitTarget.serverId) == true {
                        Button("Merge branch into this worktree…") { openIntegratePicker(.merge, on: gitTarget) }
                        Button("Rebase this worktree onto…") { openIntegratePicker(.rebase, on: gitTarget) }
                    }
                    Divider()
                    Button("Fetch now") { runGit(.fetch, on: gitTarget) }
                } label: {
                    Image(systemName: "arrow.triangle.merge")
                        .font(scale.meta.font(weight: .semibold))
                        .foregroundColor(theme.color("fg-muted"))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Branch operations")
                .popover(isPresented: Binding(
                    get: { integrateKind != nil },
                    set: { if !$0 { integrateKind = nil } }
                ), arrowEdge: .bottom) {
                    integratePicker(gitTarget)
                }
            }
        })
    }

    @ViewBuilder
    private func tabContent(_ shownTab: RightPaneTab) -> some View {
        if shownTab == .agent {
            agentTab
        } else if shownTab == .device, let deviceHost {
            NativePeerDevicesView(manager: state.remotePeers, serverId: deviceHost)
                .id(deviceHost)
        } else if shownTab == .artifacts, let artifactsTarget, let hosts = client.hosts {
            NativePeerArtifactsView(
                load: { await hosts.artifactRail(in: artifactsTarget.worktree, serverId: artifactsTarget.serverId) },
                publish: { await hosts.publishArtifact($0, in: artifactsTarget.worktree, serverId: artifactsTarget.serverId) },
                readVersion: hosts.servesArtifactVersions(serverId: artifactsTarget.serverId)
                    ? { path, number, kept in
                        await hosts.artifactVersion(
                            path, number: number, kept: kept, in: artifactsTarget.worktree, serverId: artifactsTarget.serverId)
                    }
                    : nil,
                removeKept: hosts.servesKeptArtifacts(serverId: artifactsTarget.serverId)
                    ? { await hosts.removeKeptArtifact($0, in: artifactsTarget.worktree, serverId: artifactsTarget.serverId) }
                    : nil,
                change: hosts.servesArtifactChanges(serverId: artifactsTarget.serverId)
                    ? { await hosts.changeArtifact($0, change: $1, in: artifactsTarget.worktree, serverId: artifactsTarget.serverId) }
                    : nil,
                onOpen: { client.openDocumentTab(.file(path: $0)) },
                refreshGeneration: runRefreshGeneration,
                typography: ACPChatTypography(
                    fontFamily: state.config.agents.chatFontFamily, fontSize: state.config.agents.chatFontSize)
            )
            .id("\(artifactsTarget.serverId)\u{1F}\(artifactsTarget.worktree.snapshot.worktree.id)")
        } else if shownTab == .run, let runTarget, let hosts = client.hosts {
            // Runs come from the host channel, so they need no session.
            NativePeerRunTabView(
                hosts: hosts,
                serverId: runTarget.serverId,
                worktree: runTarget.worktree,
                hostName: client.selectedWorktreePeer?.name ?? "The host",
                refreshGeneration: runRefreshGeneration,
                consoleIds: Set(client.consoles?.consoles[runTarget.serverId]?.map(\.consoleId) ?? []),
                openConsole: { client.selectConsole(serverId: runTarget.serverId, consoleId: $0) },
                openPreview: { [asking = client.selectedWorktree] url, runID in
                    client.openWebPreview(
                        url, serverId: runTarget.serverId, runID: runID,
                        hostName: client.selectedWorktreePeer?.name ?? runTarget.serverId, from: asking
                    )
                },
                // As locally, Edit opens the script's file, here the host's, editable.
                editScript: client.hostFileTarget == nil ? nil : { client.openDocumentTab(.file(path: $0)) }
            )
        } else if !client.canReadWorkspace {
            // Changes and files are served per session, or per worktree by a
            // host that reads worktrees.
            NativePeerRailMessage(text: "Select a session to see this worktree's changes and files.")
        } else if shownTab == .files {
            filesTab
        } else {
            VStack(spacing: 0) {
                if let gitError {
                    NativePeerRailMessage(text: gitError)
                }
                if let resolveAllReport {
                    NativePeerRailMessage(text: resolveAllReport)
                }
                NativePeerChangesView(
                    changes: client.workspace.changes,
                    worktreePath: URL(fileURLWithPath: client.workspaceWorktreePath ?? "/"),
                    commitFiles: client.workspace.commitFiles,
                    onLoadCommitFiles: { client.loadCommitFiles(sha: $0) },
                    onOpen: { client.openDocumentTab($0) },
                    onOpenCommit: { commit in
                        commit.sha.map { client.openCommitTab(sha: $0, title: NativePeerCenterTab.commitTitle(commit)) }
                    },
                    // A rename's history follows its old path, as locally.
                    onFileHistory: fileHistoryAction.map { history in { history($0.renameFrom ?? $0.path) } },
                    onCopyDiff: client.hostDiffTarget.map { target in { copyDiff($0, on: target) } },
                    git: gitActions,
                    preparation: preparationCard,
                    checkpoints: gitTarget.flatMap { target in
                        checkpoints.flatMap { catalog in
                            !catalog.summaries.isEmpty || checkpointRestoreInterrupted
                                ? AnyView(checkpointsSection(target, catalog: catalog)) : nil
                        }
                    },
                    reviews: gitTarget.flatMap { target in
                        reviewsKey != nil && !reviews.isEmpty ? AnyView(reviewsSection(target)) : nil
                    },
                    commitsAccessory: commitsAccessory,
                    olderCommits: client.olderCommits,
                    ggStack: ggStack?.stack,
                    codeHostRemote: reviewLoop.snapshot?.remote
                )
                .id(client.selectedSessionId ?? client.selectedWorktree?.worktreeId)
                .frame(maxHeight: .infinity, alignment: .top)
                if let ggStack, ggStack.stack != nil || ggStack.problem != nil || ggStack.isPaused == true {
                    NativePeerGGStackDrawer(
                        read: ggStack,
                        isRefreshing: ggStackRefreshing,
                        onRefresh: {
                            Task { @MainActor in
                                ggStackRefreshing = true
                                await readGGStack(refresh: true)
                                ggStackRefreshing = false
                            }
                        },
                        actions: gitTarget.flatMap { client.hosts?.servesGGStackActions(serverId: $0.serverId) } == true
                            ? NativePeerGGStackDrawer.offeredActions(for: ggStack) : [],
                        running: ggStackRunning,
                        onAction: { action in runGGStackOperation(.action(action), stackName: ggStack.stack?.name ?? "") },
                        onLand: servesGGStackLand ? { entry in
                            guard let stack = ggStack.stack else { return }
                            pendingGGLand = (stack.name, entry, GGLandReadiness.scope(upTo: entry, in: stack).map(\.id))
                        } : nil,
                        onReorder: servesGGStackLand ? { requestGGReorder(ggStack.stack) } : nil
                    )
                    .confirmationDialog(
                        "Land the stack up to and including \u{201C}\(pendingGGLand?.entry.title ?? "")\u{201D}?",
                        isPresented: Binding(get: { pendingGGLand != nil }, set: { if !$0 { pendingGGLand = nil } }),
                        titleVisibility: .visible
                    ) {
                        Button("Land") {
                            guard let pending = pendingGGLand else { return }
                            pendingGGLand = nil
                            runGGStackOperation(.land(pending.entry.id), stackName: pending.stackName, ids: pending.scope)
                        }
                        Button("Cancel", role: .cancel) { pendingGGLand = nil }
                    } message: {
                        let merges = pendingGGLand?.scope.count ?? 0
                        Text("The host merges \(merges) pull request\(merges == 1 ? "" : "s") from the bottom of the stack.")
                    }
                    .sheet(item: $ggReorder) { presentation in
                        GGReorderSheet(
                            presentation: presentation,
                            onApply: { model in
                                runGGStackOperation(.reorder, stackName: presentation.snapshot.stackName, ids: model.orderedIDs)
                            },
                            onCancel: { ggReorder = nil }
                        )
                    }
                } else if let gitTarget, reviewLoop.snapshot != nil {
                    ReviewLoopDrawer(
                        state: reviewLoop,
                        canOpenAgentHandoff: canOpenAgentHandoff,
                        onAction: { handleReviewAction($0) },
                        shepherd: shepherdDrawerModel(gitTarget),
                        servedActions: servedReviewActions(gitTarget.serverId)
                    )
                    .confirmationDialog(
                        "Merge review request?",
                        isPresented: Binding(get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } }),
                        titleVisibility: .visible,
                        presenting: pendingMerge
                    ) { snapshot in
                        Button("Merge", role: .destructive) { confirmMerge(snapshot) }
                        Button("Cancel", role: .cancel) { pendingMerge = nil }
                    } message: { snapshot in
                        Text(RightPaneState.mergeConfirmationMessage(for: snapshot.reviewRequest))
                    }
                    .alert("Added to merge queue", isPresented: $mergeQueued) {
                        Button("OK", role: .cancel) {}
                    } message: {
                        Text("Added to merge queue.")
                    }
                }
            }
        }
    }

    /// The local tab's Prepare card, with what the host serves: its local
    /// changes and its branch's request as reviews, and the commit.
    private var preparationCard: AnyView? {
        guard let gitTarget, reviewsKey != nil, case .loaded(let changes) = client.workspace.changes else { return nil }
        let worktree = gitTarget.worktree.snapshot.worktree
        let branchSnapshot = reviewLoop.snapshot
        // As the local card for a remote worktree: no scope that snapshots the working tree here.
        let options = ChangesReviewScopeOption.options(
            changes: changes.staged + changes.unstaged,
            commitCount: client.hosts?.servesReviewRequestDiff(serverId: gitTarget.serverId) == true
                ? branchSnapshot?.local.aheadCommitCount ?? 0 : 0,
            comparisonRef: branchSnapshot?.local.baseBranch,
            canSnapshotWorkingTree: false,
            hostedReviews: unlistedHostedReviews(serverId: gitTarget.serverId)
        )
        let served = servedReviewActions(gitTarget.serverId)
        let snapshot = reviewLoop.snapshot
        let readiness = ReviewReadinessModel(
            snapshot: snapshot, lastError: reviewLoop.lastError, canOpenAgentHandoff: canOpenAgentHandoff,
            inFlightAction: reviewLoop.inFlightAction, servedActions: served
        )
        let ggStackName = ggStagedStackName(gitTarget)
        let preparation = if let ggStackName {
            // As the local card on a stack: commit into it, then sync, amend or absorb.
            ChangesPreparationModel.makeGG(
                changes: changes.staged + changes.unstaged, hasDraft: false,
                // The host checks its own gg before it amends.
                capabilities: GGCapabilities(structuredSplit: false, keepCurrentUnstack: false, stagedOnlyAmend: true),
                hasLoadedCommit: ggStack?.stack?.entries.isEmpty == false,
                mutationDisabledReason: ggStackRunning != nil ? "Another gg operation is running." : nil,
                inFlightAction: Self.ggInFlightAction(ggStackRunning),
                newCommitDisabledReason: ggNewStackCommitDisabledReason,
                mutationError: ggStackRunning == nil ? ggSyncFailure : nil,
                reconciliationAction: NativePeerGGPreparation.reconciliationAction(read: ggStack, running: ggStackRunning),
                syncProgress: NativePeerGGPreparation.syncProgress(running: ggStackRunning, failure: ggSyncFailure),
                canDismissSyncFailure: ggStackRunning == nil && ggSyncFailure != nil,
                stackStatus: ChangesTabView.ggPreparationStackStatus(
                    loadState: .loaded, stack: ggStack?.stack, remoteError: nil, remoteEnrichmentPending: false
                )
            )
        } else {
            ChangesPreparationModel(
                changes: changes.staged + changes.unstaged, hasDraft: false, draftNonEmpty: false,
                aheadCommitCount: snapshot?.local.aheadCommitCount ?? 0, local: snapshot?.local,
                readinessActions: readiness.actions,
                publishAvailability: client.hosts?.servesCommitPublish(serverId: gitTarget.serverId) == true
                    ? CommitPublishAvailability.review(
                        snapshot: snapshot, isRefreshing: reviewLoop.showsRefreshProgress,
                        currentBranch: worktree.branch, lastError: reviewLoop.lastError
                    )
                    : nil,
                pushAndCreateReviewRequestLabel: Self.pushAndCreateReviewRequestLabel(snapshot, served: served),
                pushAndCreateReviewRequestInFlight: reviewLoop.inFlightAction == .pushAndCreateReviewRequest
            )
        }
        guard let model = ChangesTabView.changesPreparationCardModel(
            preparation: preparation, hasReviewScopes: !options.isEmpty
        ) else { return nil }
        return AnyView(ChangesPreparationCard(
            model: model,
            onReviewChanges: { client.openReviewChangesTab() },
            onChooseReviewScope: nil,
            reviewScopeOptions: options,
            onReviewScopeOption: { option in
                switch option {
                case .hostedReview(let review): startProviderReview(review.number, on: gitTarget)
                case .branchCommits: startBranchReview(on: gitTarget)
                case .stagedOnly:
                    let target = ReviewSessionTarget.localChanges(
                        worktreeID: worktree.id, repositoryPath: worktree.path, scope: .staged
                    )
                    let session = ReviewDraftSessionID.localChanges(
                        worktreeID: worktree.id, worktreePath: worktree.path, scope: .staged
                    ).rawValue
                    client.openReviewTab(session, title: target.title, serverId: gitTarget.serverId, worktree: gitTarget.worktree)
                case .branchWithLocalChanges, .sinceLastReview: break // Not offered: they snapshot the working tree here.
                }
            },
            reviewScopeShortcut: nil,
            onDraftCommit: { commitTarget = gitTarget },
            onPublishCommit: { commitTarget = gitTarget },
            onGGAction: { action in
                guard let ggStackName else { return }
                switch action {
                case .newStackCommit, .commitAndSync: commitTarget = gitTarget
                case .amendCurrent: runGGStackOperation(.action(.amendCurrent), stackName: ggStackName)
                case .absorbIntoStack: runGGStackOperation(.action(.absorbStaged), stackName: ggStackName)
                }
            },
            onGGStackAction: { kind in
                guard let ggStackName else { return }
                switch kind {
                case .sync: runGGStackOperation(.action(.sync), stackName: ggStackName)
                case .rebase: runGGStackOperation(.action(.rebase), stackName: ggStackName)
                default: break // The card offers only Sync and Rebase here.
                }
            },
            onReviewRequestAction: { handleReviewAction($0) },
            onDismissSyncFailure: { ggSyncFailure = nil },
            onOpenGGLanding: {},
            onRetryGGStack: { Task { await readGGStack(refresh: true) } }
        ))
    }

    private var gitActions: NativePeerChangesView.Git? {
        guard let gitTarget else { return nil }
        let servesOperations = client.hosts?.servesOperations(serverId: gitTarget.serverId) == true
        return NativePeerChangesView.Git(
            onStage: { runGit(.stage(paths: $0.map(\.path)), on: gitTarget) },
            onUnstage: { runGit(.unstage(paths: $0.map(\.path)), on: gitTarget) },
            onDiscard: { pendingDiscard = $0 },
            onCommit: { commitTarget = gitTarget },
            stashes: stashes,
            stashFiles: stashFiles,
            onStashChanges: { stashChangesTarget = gitTarget },
            onToggleStash: { toggleStash($0, on: gitTarget) },
            onApplyStash: { runStashChange(.applyStash(HostStashRef($0)), on: gitTarget) },
            onPopStash: { runStashChange(.popStash(HostStashRef($0)), on: gitTarget) },
            onDropStash: { pendingStashDrop = PendingStashDrop(stash: $0) },
            servesOperations: servesOperations,
            editsFiles: client.hostFileTarget != nil,
            // Not an SSH project's file: the host reads and writes its files on its own disk.
            onMerge: client.hosts?.servesMergeEditor(serverId: gitTarget.serverId) == true
                && gitTarget.worktree.project.host == nil
                ? { file in
                    client.openMergeConflict(NativePeerMergeConflictSelection(
                        serverId: gitTarget.serverId, worktree: gitTarget.worktree, path: file.path
                    ))
                }
                : nil,
            onContinue: { runGit(.continueOperation(kind: HostOperationKind($0)), on: gitTarget) },
            onSkip: { runGit(.skipOperation(kind: HostOperationKind($0)), on: gitTarget) },
            onAbort: { runGit(.abortOperation(kind: HostOperationKind($0)), on: gitTarget) },
            onUseOurs: { runGit(.useOurs(path: $0.path), on: gitTarget) },
            onUseTheirs: { runGit(.useTheirs(path: $0.path), on: gitTarget) },
            onKeepDeleted: { runGit(.keepDeleted(path: $0.path), on: gitTarget) },
            onMarkResolved: { runGit(.markResolved(path: $0.path), on: gitTarget) },
            onResolveAll: client.hosts?.servesResolveAll(serverId: gitTarget.serverId) == true
                ? { resolveAllConflicts(on: gitTarget) }
                : nil,
            onCancelResolveAll: {
                Task { await client.hosts?.cancelResolveAllConflicts(in: gitTarget.worktree, serverId: gitTarget.serverId) }
            },
            resolveAllInFlight: resolvingAll != nil && resolvingAll == gitTargetKey,
            onCherryPick: servesOperations ? { pendingCommitAction = (kind: .cherryPick, commit: $0) } : nil,
            onRevert: servesOperations ? { pendingCommitAction = (kind: .revert, commit: $0) } : nil,
            onEditCommit: client.hosts?.servesCommitEdit(serverId: gitTarget.serverId) == true
                ? { commit in
                    guard let sha = commit.sha else { return }
                    client.openCommitEditor(NativePeerCommitEditorSelection(
                        serverId: gitTarget.serverId, worktree: gitTarget.worktree, sha: sha,
                        comparisonMode: state.config.changes.comparisonMode
                    ))
                }
                : nil,
            onCopyMessage: client.hosts?.servesCommitEdit(serverId: gitTarget.serverId) == true
                ? { copyCommitMessage($0, on: gitTarget) }
                : nil,
            ggID: { [stack = ggStack?.stack] commit in Self.ggID(of: commit, in: stack) },
            remoteURL: { [snapshot = reviewLoop.snapshot] commit, historical in
                Self.remoteCommitURL(commit, historical: historical, snapshot: snapshot)
            },
            onReviewCommit: client.hosts?.servesCommitReviews(serverId: gitTarget.serverId) == true
                ? { startCommitReview($0, on: gitTarget) }
                : nil
        )
    }

    /// `commit`'s GG-ID, as the local rows read it from the commit: from its
    /// entry in the worktree's gg stack, whose SHAs may be abbreviated.
    static func ggID(of commit: RemoteCommit, in stack: GGStack?) -> String? {
        guard let sha = commit.sha else { return nil }
        return stack?.entry(matchingCommitSHA: sha)?.ggId
    }

    /// `commit` on the worktree's code host, as a local row links it: an older
    /// commit on the base's remote, a commit ahead only once pushed, on the
    /// remote the branch pushes to (a fork's own). A host that names no push
    /// remote links a commit ahead only when the branch pushes to the base's.
    static func remoteCommitURL(_ commit: RemoteCommit, historical: Bool, snapshot: ReviewLoopSnapshot?) -> URL? {
        guard let sha = commit.sha, let snapshot, let base = snapshot.remote else { return nil }
        if historical { return base.commitURL(sha: sha) }
        guard !snapshot.local.needsPush else { return nil }
        if let pushRemote = snapshot.local.headRemote { return pushRemote.commitURL(sha: sha) }
        return snapshot.local.upstreamRemoteName == base.remoteName ? base.commitURL(sha: sha) : nil
    }

    /// Copies `commit`'s full message, which only the host's commit details
    /// carry; a failed read shows where the other git errors do.
    private func copyCommitMessage(_ commit: RemoteCommit, on gitTarget: (serverId: String, worktree: PeerHostWorktree)) {
        guard let sha = commit.sha, let hosts = client.hosts else { return }
        Task { @MainActor in
            switch await hosts.commitDetails(sha, in: gitTarget.worktree, serverId: gitTarget.serverId) {
            case .success(let details): Clipboard.copy(details.info.fullMessage)
            case .failure(let error): gitError = error.message
            }
        }
    }

    /// The local `BranchOpsMenu` picker, over the host project's branches less the worktree's own.
    private func integratePicker(_ target: (serverId: String, worktree: PeerHostWorktree)) -> some View {
        let isMerge = integrateKind == .merge
        let ownBranch = target.worktree.snapshot.worktree.branch
        var names: [String] = []
        var failure: String?
        switch integrateBranches {
        case .loaded(let all, _): names = all.filter { $0 != ownBranch }
        case .failed(let message): failure = message
        case nil: break
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(isMerge ? "Merge into current" : "Rebase current onto").font(scale.meta.font(weight: .semibold))
            BranchPicker(
                selection: $integrateBranch,
                branches: names,
                isLoading: integrateBranches == nil,
                errorMessage: failure
            )
            .frame(width: 280)
            HStack {
                Spacer()
                Button("Cancel") { integrateKind = nil }
                Button(isMerge ? "Merge" : "Rebase") {
                    let branch = integrateBranch
                    guard !branch.isEmpty else { return }
                    integrateKind = nil
                    runGit(isMerge ? .merge(branch: branch) : .rebase(onto: branch), on: target)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(integrateBranch.isEmpty)
            }
        }
        .padding(scale.space[3])
    }

    /// Picks the branch the worktree's changes compare against, as the
    /// local Commits header does; the host reads them again against it.
    private func baseBranchSelector(_ target: (serverId: String, worktree: PeerHostWorktree)) -> some View {
        var comparisonRef: String?
        if case .loaded(let changes) = client.workspace.changes { comparisonRef = changes.comparisonRef }
        var names: [String] = []
        var preferredBase: String?
        if case .loaded(let all, let preferred)? = baseBranches {
            names = all
            preferredBase = preferred
        }
        return BaseBranchSelector(
            baseBranch: .constant(client.comparisonBase ?? preferredBase ?? ""),
            branches: BaseBranchSelector.smartList(branches: names, currentRef: comparisonRef, upstream: nil, recent: []),
            isLoadingBranches: baseBranches == nil,
            hasLoadedBranches: baseBranches != nil,
            currentRef: comparisonRef,
            onSelect: { client.selectComparisonBase($0) },
            onOpen: {
                baseBranches = nil
                let key = gitTargetKey
                client.requestBranches(projectId: target.worktree.snapshot.worktree.projectId, serverId: target.serverId) {
                    // Another worktree owns the selector now.
                    guard gitTargetKey == key else { return }
                    baseBranches = $0
                }
            }
        )
    }

    private func openIntegratePicker(_ kind: IntegrateKind, on target: (serverId: String, worktree: PeerHostWorktree)) {
        integrateBranch = ""
        integrateBranches = nil
        integrateKind = kind
        let key = gitTargetKey
        client.requestBranches(projectId: target.worktree.snapshot.worktree.projectId, serverId: target.serverId) {
            // A later open, or another worktree, owns the picker now.
            guard gitTargetKey == key, integrateKind == kind, integrateBranches == nil else { return }
            integrateBranches = $0
        }
    }

    /// Runs the confirmed cherry-pick or revert.
    private func confirmCommitAction(_ change: HostWorktreeChange) {
        pendingCommitAction = nil
        if let gitTarget { runGit(change, on: gitTarget) }
    }

    /// Runs a stash `change`, then lists the stashes again.
    private func runStashChange(_ change: HostWorktreeChange, on target: (serverId: String, worktree: PeerHostWorktree)) {
        runGit(change, on: target) { Task { await readStashes() } }
    }

    /// Opens or closes `stash`'s files; an open stash is read on the host.
    private func toggleStash(_ stash: GitStash, on target: (serverId: String, worktree: PeerHostWorktree)) {
        guard stashFiles.removeValue(forKey: stash.ref) == nil, let hosts = client.hosts else { return }
        stashFiles[stash.ref] = .loading
        let key = gitTargetKey
        Task { @MainActor in
            let result = await hosts.stashFiles(stash, in: target.worktree, serverId: target.serverId)
            // Closed, or listed again as another stash, since it was asked for.
            guard gitTargetKey == key, stashFiles[stash.ref] != nil,
                  stashes?.first(where: { $0.ref == stash.ref })?.sha == stash.sha
            else { return }
            let load: NativePeerWorkspace.Load<[GitStashFile]> = switch result {
            case .success(let files): .loaded(files)
            case .failure(let error): .failed(error.message)
            }
            stashFiles[stash.ref] = load
        }
    }

    /// Changes when the git target's stashes should be listed again: a new
    /// target, the host serving stashes, or a reconnect.
    private var stashesKey: String? {
        guard let gitTarget, let gitTargetKey, let hosts = client.hosts,
              hosts.servesStash(serverId: gitTarget.serverId)
        else { return nil }
        return "\(gitTargetKey)#\(hosts.subscriptions[gitTarget.serverId] ?? 0)"
    }

    /// The git target's stashes. A refusal or no answer keeps the last list;
    /// an open stash whose ref now names another stash closes, as
    /// `RightPaneState.reconcileStashCaches` does. Only the latest read lands.
    private func readStashes() async {
        stashReadGeneration += 1
        let generation = stashReadGeneration
        guard stashesKey != nil, let gitTarget, let hosts = client.hosts else {
            stashes = nil
            stashFiles = [:]
            return
        }
        let key = gitTargetKey
        let listed = await hosts.stashes(in: gitTarget.worktree, serverId: gitTarget.serverId)
        guard !Task.isCancelled, generation == stashReadGeneration, gitTargetKey == key, let listed else { return }
        // The host's list is network input: a repeated ref must not trap.
        let previous = Dictionary((stashes ?? []).map { ($0.ref, $0.sha) }, uniquingKeysWith: { first, _ in first })
        let stable = Set(listed.filter { previous[$0.ref] == $0.sha }.map(\.ref))
        stashFiles = stashFiles.filter { stable.contains($0.key) }
        stashes = listed
        client.followStashes(listed)
    }

    /// An open stash diff follows its stash as refs shift after a push, pop
    /// or drop, and closes once the stash is gone.
    /// Runs `change` on the host, shows its error in the rail, and reads the
    /// changes again either way.
    private func runGit(
        _ change: HostWorktreeChange,
        on target: (serverId: String, worktree: PeerHostWorktree),
        then done: @escaping @MainActor () -> Void = {}
    ) {
        guard let hosts = client.hosts else { return }
        gitError = nil
        let key = gitTargetKey
        Task { @MainActor in
            let error = await hosts.mutate(change, in: target.worktree, serverId: target.serverId)
            // The selection moved on: the answer belongs to another worktree.
            if gitTargetKey == key {
                gitError = error
                client.reloadWorkspace()
            }
            done()
        }
    }

    /// Resolve all with agent, run by the host's AI tool, then the outcome as
    /// the local banner words it.
    private func resolveAllConflicts(on target: (serverId: String, worktree: PeerHostWorktree)) {
        guard resolvingAll == nil, let hosts = client.hosts else { return }
        // A worktree ID is its path, which two hosts can share.
        let key = "\(target.serverId)/\(target.worktree.snapshot.worktree.id)"
        resolvingAll = key
        resolveAllReport = nil
        Task { @MainActor in
            let result = await hosts.resolveAllConflicts(in: target.worktree, serverId: target.serverId)
            resolvingAll = nil
            client.reloadWorkspace()
            guard gitTargetKey == key else { return }
            switch result {
            case .success(let output):
                resolveAllReport = output.isEmpty ? "The agent finished. Check the Conflicts list." : output
            case .failure(let error):
                resolveAllReport = "Agent failed: \(error.message)"
            }
        }
    }

    private func pull(_ target: (serverId: String, worktree: PeerHostWorktree)) {
        guard !pullInFlight else { return }
        pullInFlight = true
        runGit(.pull, on: target) { pullInFlight = false }
    }

    private func handleReviewAction(_ kind: ReviewReadinessActionKind) {
        guard let gitTarget else { return }
        switch kind {
        case .refresh:
            guard reviewLoop.beginAction(kind) else { return }
            Task { @MainActor in
                await readReviewStatus()
                reviewLoop.endAction(kind)
            }
        case .pushBranch, .forcePushBranch:
            guard reviewLoop.beginAction(kind) else { return }
            runGit(.push(forceWithLease: kind == .forcePushBranch), on: gitTarget) { reviewLoop.endAction(kind) }
        case .openReviewRequest:
            if let url = reviewLoop.snapshot?.reviewRequest?.url { NSWorkspace.shared.open(url) }
        case .openAgentHandoff:
            // As locally, a new session on the worktree with the handoff in its composer,
            // started on the host by its New Session sheet.
            guard canOpenAgentHandoff, let snapshot = reviewLoop.snapshot, let selection = client.selectedWorktree else { return }
            let prompt = ReviewLoopHandoffBuilder.build(
                snapshot: snapshot,
                action: ReviewLoopAction(
                    kind: AppState.reviewLoopHandoffActionKind(for: snapshot.reviewRequest),
                    title: "Open in Agent",
                    detail: "Prepare a focused agent handoff."
                )
            )
            client.beginNewSession(in: selection, initialPrompt: prompt)
        case .inspectReviewEvidence:
            if let number = reviewLoop.snapshot?.reviewRequest?.number { startProviderReview(number, on: gitTarget) }
        case .merge:
            guard let snapshot = reviewLoop.snapshot, ReviewReadinessModel.canMergeReviewRequest(snapshot: snapshot) else { return }
            pendingMerge = snapshot
        case .rerunFailedChecks:
            guard let hosts = client.hosts, reviewLoop.beginAction(kind) else { return }
            gitError = nil
            let key = gitTargetKey
            Task { @MainActor in
                defer { reviewLoop.endAction(kind) }
                let result = await hosts.rerunFailedChecks(in: gitTarget.worktree, serverId: gitTarget.serverId)
                guard gitTargetKey == key else { return }
                if case .failure(let error) = result { gitError = error.message }
                await readReviewStatus()
            }
        case .createReviewRequest:
            guard reviewLoop.snapshot?.remote != nil else { return }
            reviewDraftTarget = gitTarget
        case .pushAndCreateReviewRequest:
            // As locally: push, then open the Create PR editor on what was pushed.
            guard let snapshot = reviewLoop.snapshot,
                  Self.pushAndCreateReviewRequestLabel(snapshot, served: servedReviewActions(gitTarget.serverId)) != nil,
                  snapshot.providerAvailable, snapshot.providerAuthenticated, snapshot.local.needsPush,
                  snapshot.local.pushState != .diverged, snapshot.local.pushState != .stale,
                  let hosts = client.hosts, reviewLoop.beginAction(kind)
            else { return }
            gitError = nil
            let key = gitTargetKey
            Task { @MainActor in
                let error = await hosts.mutate(.push(forceWithLease: false), in: gitTarget.worktree, serverId: gitTarget.serverId)
                reviewLoop.endAction(kind)
                // The selection moved on: neither the error nor the editor belongs to the worktree shown now.
                guard gitTargetKey == key else { return }
                client.reloadWorkspace()
                if let error {
                    gitError = error
                } else {
                    reviewDraftTarget = gitTarget
                }
            }
        default:
            break // `servedReviewActions` offers no other action.
        }
    }

    /// Merges the confirmed request on the host, which reads it again first and refuses it if it moved.
    private func confirmMerge(_ snapshot: ReviewLoopSnapshot) {
        pendingMerge = nil
        guard let gitTarget, let hosts = client.hosts, let request = snapshot.reviewRequest, let headSHA = request.headSHA,
              reviewLoop.beginAction(.merge)
        else { return }
        gitError = nil
        let key = gitTargetKey
        Task { @MainActor in
            defer { reviewLoop.endAction(.merge) }
            let result = await hosts.mergeReviewRequest(
                request.id, headSHA: headSHA, in: gitTarget.worktree, serverId: gitTarget.serverId)
            guard gitTargetKey == key else { return }
            switch result {
            case .success(let queued): mergeQueued = queued
            case .failure(let error): gitError = error.message
            }
            await readReviewStatus()
        }
    }

    /// Opens or reuses the host's review of `commit` and shows it; an error lands in `gitError`.
    private func startCommitReview(_ commit: RemoteCommit, on target: (serverId: String, worktree: PeerHostWorktree)) {
        guard let sha = commit.sha, let hosts = client.hosts else { return }
        gitError = nil
        let key = gitTargetKey
        Task { @MainActor in
            let result = await hosts.openCommitReview(sha, subject: commit.subject, in: target.worktree, serverId: target.serverId)
            guard gitTargetKey == key else { return }
            switch result {
            case .success(let review):
                client.openReviewTab(
                    review.summary.sessionID, title: review.summary.record.target.title,
                    serverId: target.serverId, worktree: target.worktree
                )
            case .failure(let error):
                gitError = error.message
            }
        }
    }

    /// Opens or reuses the host's review of `number` and shows it; an error lands in `gitError`.
    /// The branch's commits since its base as one review, as the local card's
    /// scope opens it: on the host, pinned to the HEAD and base this Mac saw.
    private func startBranchReview(on target: (serverId: String, worktree: PeerHostWorktree)) {
        guard let hosts = client.hosts, let local = reviewLoop.snapshot?.local else { return }
        gitError = nil
        let key = gitTargetKey
        Task { @MainActor in
            let result = await hosts.openReviewRequestDiff(
                headSHA: local.headSHA, baseBranch: local.baseBranch, in: target.worktree, serverId: target.serverId
            )
            guard gitTargetKey == key else { return }
            switch result {
            case .success(let review):
                client.openReviewTab(
                    review.summary.sessionID, title: review.summary.record.target.title,
                    serverId: target.serverId, worktree: target.worktree
                )
            case .failure(let error):
                gitError = error.message
            }
        }
    }

    private func startProviderReview(_ number: Int, on target: (serverId: String, worktree: PeerHostWorktree)) {
        guard let hosts = client.hosts else { return }
        gitError = nil
        let key = gitTargetKey
        Task { @MainActor in
            let result = await hosts.openProviderReview(number: number, in: target.worktree, serverId: target.serverId)
            // The selection moved on: the answer belongs to another worktree.
            guard gitTargetKey == key else { return }
            switch result {
            case .success(let review):
                client.openReviewTab(
                    review.summary.sessionID, title: review.summary.record.target.title,
                    serverId: target.serverId, worktree: target.worktree
                )
            case .failure(let error):
                gitError = error.message
            }
        }
    }

    /// The host's shepherd of the worktree's request: its switches, Resume,
    /// Stop and Move to… while a session shepherds it, else "Shepherd with…"
    /// for an open one. Each runs on the host through a session's shepherd.
    private func shepherdDrawerModel(_ target: (serverId: String, worktree: PeerHostWorktree)) -> ReviewShepherdDrawerModel? {
        guard let snapshot = reviewLoop.snapshot, let request = snapshot.reviewRequest,
              let hosts = client.hosts,
              let shepherd = client.worktreeShepherd(
                  serverId: target.serverId, worktreeID: target.worktree.snapshot.worktree.id,
                  number: "\(request.provider.reviewRequestNumberPrefix)\(request.number)"
              )
        else { return nil }
        let serverId = target.serverId
        let candidates = shepherd.candidates.map {
            ReviewShepherdDrawerModel.Candidate(
                id: $0.sessionID, title: $0.summary.title, agentName: state.agent(id: $0.summary.agentId)?.displayName
            )
        }
        guard let owner = shepherd.owner else {
            guard request.state == .open, !candidates.isEmpty else { return nil }
            return ReviewShepherdDrawerModel(
                bound: nil,
                presentation: ShepherdPresentation.make(
                    record: nil, request: request,
                    mergeGatePasses: ReviewReadinessModel.canMergeReviewRequest(snapshot: snapshot)
                ),
                ownerTitle: nil, ownerAgent: nil, candidates: candidates,
                setAutoFix: { _ in }, setAutoMerge: { _ in }, jump: {}, stop: {}, resume: {},
                shepherdWith: { hosts.shepherd($0, action: .ship, serverId: serverId) },
                shepherdWithNewSession: nil,
                refreshSessions: {}
            )
        }
        // A host before `host.shepherds.toggles.v1` leaves it to the session's pill.
        guard let autoFix = owner.shepherd.autoFix, let autoMerge = owner.shepherd.autoMerge,
              let presentation = owner.shepherd.presentation
        else { return nil }
        let ownerID = owner.session.sessionID
        return ReviewShepherdDrawerModel(
            bound: .init(
                autoFix: autoFix, autoMerge: autoMerge,
                isTerminal: presentation.badge == .merged || presentation.badge == .closed,
                isResumable: owner.shepherd.resumable == true
            ),
            presentation: presentation,
            ownerTitle: owner.session.summary.title,
            ownerAgent: state.agent(id: owner.session.summary.agentId),
            candidates: candidates,
            setAutoFix: { hosts.shepherd(ownerID, action: $0 ? .enableAutoFix : .disableAutoFix, serverId: serverId) },
            setAutoMerge: { hosts.shepherd(ownerID, action: $0 ? .enableAutoMerge : .disableAutoMerge, serverId: serverId) },
            jump: { client.select(owner.session.summary.id) },
            stop: { hosts.shepherd(ownerID, action: .stop, serverId: serverId) },
            resume: { hosts.shepherd(ownerID, action: .resume, serverId: serverId) },
            shepherdWith: { hosts.shepherd($0, action: .ship, serverId: serverId) },
            shepherdWithNewSession: nil,
            refreshSessions: {}
        )
    }

    /// The git target's pull or merge request, while the host serves its
    /// review and lists none of it yet.
    /// The Prepare card's hosted review scopes, as the local card offers them:
    /// a stack's open requests, else the branch's, less those already reviewed.
    private func unlistedHostedReviews(serverId: String) -> [ChangesReviewScopeOption.HostedReview] {
        guard let stack = ggStack?.stack, client.hosts?.servesProviderReviews(serverId: serverId) == true else {
            return ChangesReviewScopeOption.hostedReviews(
                stack: nil, stackRemote: nil, branchRequest: unlistedReviewRequest(serverId: serverId)
            )
        }
        let listed = Set(reviews.compactMap {
            if case .reviewRequest(_, _, _, let number, _) = $0.record.target.payload { number } else { nil }
        })
        return ChangesReviewScopeOption.hostedReviews(stack: stack, stackRemote: reviewLoop.snapshot?.remote, branchRequest: nil)
            .filter { !listed.contains($0.number) }
    }

    private func unlistedReviewRequest(serverId: String) -> ReviewRequest? {
        guard client.hosts?.servesProviderReviews(serverId: serverId) == true,
              let request = reviewLoop.snapshot?.reviewRequest
        else { return nil }
        let listed = reviews.contains {
            if case .reviewRequest(_, _, _, let number, _) = $0.record.target.payload { number == request.number } else { false }
        }
        return listed ? nil : request
    }

    /// The host's reviews. New ones start from the Prepare card.
    @ViewBuilder
    private func reviewsSection(_ target: (serverId: String, worktree: PeerHostWorktree)) -> some View {
        SectionHeader(
            role: .reviews,
            title: "Reviews",
            count: reviews.count,
            expanded: reviewsExpanded,
            onToggle: { reviewsExpanded.toggle() }
        ) { EmptyView() }
        if reviewsExpanded {
            ForEach(reviews, id: \.sessionID) { review in
                reviewRow(
                    title: review.record.target.title,
                    subtitle: review.record.target.sourceDescription,
                    verdict: review.record.verdict?.verdict,
                    openCount: review.openCommentCount
                ) {
                    client.openReviewTab(
                        review.sessionID, title: review.record.target.title,
                        serverId: target.serverId, worktree: target.worktree
                    )
                }
            }
        }
    }

    private func reviewRow(
        title: String, subtitle: String?, verdict: ReviewVerdict?, openCount: Int, open: @escaping () -> Void
    ) -> some View {
        Button(action: open) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg"))
                    if let subtitle {
                        Text(subtitle).foregroundColor(theme.color("fg-faint"))
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 4)
                if let verdict {
                    Text(verdict.displayLabel).foregroundColor(theme.color("fg-dim"))
                }
                if openCount > 0 {
                    Text("\(openCount) open").foregroundColor(theme.color("accent"))
                }
            }
            .font(scale.caption.font(weight: .regular))
            .padding(.horizontal, scale.space[3])
            .padding(.vertical, scale.space[1])
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    /// Changes when the git target's reviews should be listed again: a new
    /// target, the host serving reviews, its `reviewsChanged`, or a reconnect.
    private var reviewsKey: String? {
        guard let gitTarget, let gitTargetKey, let hosts = client.hosts,
              hosts.servesReviews(serverId: gitTarget.serverId)
        else { return nil }
        let revision = hosts.reviewRevisions[gitTarget.serverId]?[gitTarget.worktree.snapshot.worktree.id] ?? 0
        let subscription = hosts.subscriptions[gitTarget.serverId] ?? 0
        return "\(gitTargetKey)#\(revision)#\(subscription)"
    }

    /// The git target's reviews. A refusal or no answer keeps the last list.
    private func readReviews() async {
        guard reviewsKey != nil, let gitTarget, let hosts = client.hosts else {
            reviews = []
            return
        }
        let key = gitTargetKey
        let listed = await hosts.reviews(in: gitTarget.worktree, serverId: gitTarget.serverId)
        guard !Task.isCancelled, gitTargetKey == key else { return }
        if let listed { reviews = listed }
    }

    /// The git target's review status, read again on the host. A refusal
    /// reads as no status.
    private var servesGGStackLand: Bool {
        gitTarget.flatMap { client.hosts?.servesGGStackLand(serverId: $0.serverId) } == true
    }

    private func requestGGReorder(_ stack: GGStack?) {
        guard let stack, let model = GGReorderModel(stack: stack) else {
            client.hosts?.showError("Can't Reorder", "Every stack commit needs a GG ID before it can be reordered.")
            return
        }
        let head = stack.entries.max(by: { $0.position < $1.position })?.sha ?? ""
        ggReorder = GGReorderPresentation(snapshot: GGStackIdentity(stackName: stack.name, base: stack.base, headSHA: head), model: model)
    }

    /// `ids` is a land's confirmed scope, or a reorder's new order.
    /// Runs `operation` on `target`'s stack, the selected worktree's by default.
    private func runGGStackOperation(
        _ operation: NativePeerGGStackOperation, stackName: String, ids: [String] = [],
        on target: (serverId: String, worktree: PeerHostWorktree)? = nil
    ) {
        guard ggStackRunning == nil, let gitTarget = target ?? gitTarget, let hosts = client.hosts else { return }
        let token = UUID()
        ggStackRunning = operation
        ggStackRunningToken = token
        ggSyncFailure = nil
        // The Prepare card shows a failed sync itself, when it shows the stack.
        let cardShowsSync = operation == .action(.sync) && ggStagedStackName(gitTarget) != nil
        Task { @MainActor in
            let (worktree, serverId) = (gitTarget.worktree, gitTarget.serverId)
            var syncFailure: String?
            switch operation {
            case .action(let action):
                let failure = await hosts.runGGStackAction(
                    action, stackName: stackName, in: worktree, serverId: serverId, alertsOnFailure: !cardShowsSync
                )
                if cardShowsSync { syncFailure = failure }
            case .land(let through):
                _ = await hosts.landGGStack(stackName: stackName, through: through, scope: ids, in: worktree, serverId: serverId)
            case .reorder: _ = await hosts.reorderGGStack(stackName: stackName, order: ids, in: worktree, serverId: serverId)
            }
            // Another worktree's operation may have started since.
            guard ggStackRunningToken == token else { return }
            ggStackRunning = nil
            ggStackRunningToken = nil
            ggSyncFailure = syncFailure
            // A pause, a pushed stack or a rebase all show in both.
            client.pollChanges()
            await readGGStack(refresh: true)
        }
    }

    private func readGGStack(refresh: Bool) async {
        guard let gitTarget, let hosts = client.hosts, hosts.gitFollowKey != nil else { return }
        let key = gitTargetKey
        var read = await hosts.ggStack(in: gitTarget.worktree, refresh: refresh, serverId: gitTarget.serverId)
        // A late reply must not land on another worktree.
        guard !Task.isCancelled, gitTargetKey == key else { return }
        // A local-only read has no pull request state: keep what the last refresh read, as locally.
        if !refresh, let stack = read?.stack { read?.stack = stack.mergingRemoteMetadata(from: ggStack?.stack) }
        guard read != ggStack else { return }
        ggStack = read
    }

    private func readReviewStatus() async {
        guard let gitTarget, let hosts = client.hosts else {
            reviewLoop.showHostSnapshot(nil)
            return
        }
        // Not followed yet: the follow's key change reads it once sent.
        guard hosts.gitFollowKey != nil else { return }
        let key = gitTargetKey
        let status = await hosts.reviewStatus(in: gitTarget.worktree, serverId: gitTarget.serverId)
        // A manual refresh is unstructured: a late reply must not land on another worktree.
        guard !Task.isCancelled, gitTargetKey == key else { return }
        reviewLoop.showHostSnapshot(status)
    }

    /// What the review drawer offers for a worktree on `serverId`: what its host serves.
    /// The stack the Prepare card commits into, amends and absorbs into on a
    /// host that does both; nil off a stack, or while its operation is paused.
    private func ggStagedStackName(_ target: (serverId: String, worktree: PeerHostWorktree)) -> String? {
        guard client.hosts?.servesGGStackStaged(serverId: target.serverId) == true, ggStack?.isPaused != true else { return nil }
        return ggStack?.stack?.name
    }

    /// Why New stack commit and Commit & sync are off, as the local card reads
    /// it: the host's HEAD is not the stack's head. The host checks again.
    private var ggNewStackCommitDisabledReason: String? {
        ChangesTabView.ggNewStackCommitDisabledReason(
            contextIsActive: true,
            stackLoadState: ggStack?.stack?.entries.isEmpty == false ? .loaded : .empty,
            stack: ggStack?.stack,
            currentHeadSHA: reviewLoop.snapshot?.local.headSHA ?? ""
        )
    }

    /// The Prepare card's gg button that `running` is.
    static func ggInFlightAction(_ running: NativePeerGGStackOperation?) -> GGStackActionKind? {
        switch running {
        case .action(.amendCurrent): .amendCurrent
        case .action(.absorbStaged): .absorbStaged
        default: nil
        }
    }

    /// The Prepare card's "Push & create PR" label, as the local card reads
    /// it: a branch to push that has no request yet, on a host that creates one.
    static func pushAndCreateReviewRequestLabel(
        _ snapshot: ReviewLoopSnapshot?, served: Set<ReviewReadinessActionKind>
    ) -> String? {
        guard served.contains(.createReviewRequest), let snapshot, snapshot.reviewRequest == nil,
              ReviewReadinessModel.canCreateReviewRequest(snapshot)
        else { return nil }
        return snapshot.remote?.kind.reviewRequestLabel
    }

    private func servedReviewActions(_ serverId: String) -> Set<ReviewReadinessActionKind> {
        var served = ReviewReadinessActionKind.peerServed
        if client.hosts?.servesProviderReviews(serverId: serverId) == true { served.insert(.inspectReviewEvidence) }
        if client.hosts?.servesReviewCreation(serverId: serverId) == true { served.insert(.createReviewRequest) }
        if client.hosts?.servesReviewActions(serverId: serverId) == true { served.formUnion([.merge, .rerunFailedChecks]) }
        if client.canBeginNewSession { served.insert(.openAgentHandoff) }
        return served
    }

    /// Open in Agent, as locally: a request with failing checks or feedback to
    /// act on, in a worktree whose host takes a new session.
    private var canOpenAgentHandoff: Bool {
        guard let request = reviewLoop.snapshot?.reviewRequest,
              request.worstCheckBucket == .fail || request.hasActionableFeedback
        else { return false }
        return client.canBeginNewSession
    }

    private func reviewRequestSheet(
        _ target: (serverId: String, worktree: PeerHostWorktree), kind: CodeHostKind, hosts: NativePeerHosts
    ) -> some View {
        let worktree = target.worktree.snapshot.worktree
        return NativePeerReviewRequestSheet(
            kind: kind,
            subtitle: "\(worktree.branch) on \(client.selectedWorktreePeer?.name ?? "the host")",
            load: { await hosts.reviewRequestDraft(in: target.worktree, serverId: target.serverId) },
            blocker: { title, body in
                ReviewRequestDraft.validationMessage(for: .init(title: title, body: body, snapshot: reviewLoop.snapshot))
            },
            create: { title, body, isDraft, draft in
                guard let headSHA = draft.headSHA else { return "Review state is still loading." }
                let result = await hosts.createReviewRequest(
                    title: title, body: body, isDraft: isDraft, headSHA: headSHA, baseBranch: draft.baseBranch,
                    in: target.worktree, serverId: target.serverId
                )
                await readReviewStatus()
                if case .failure(let error) = result { return error.message }
                return nil
            },
            generate: hosts.servesReviewRequestMessage(serverId: target.serverId)
                ? { await hosts.writeReviewRequestMessage(in: target.worktree, serverId: target.serverId) }
                : nil,
            reviewDiff: hosts.servesReviewRequestDiff(serverId: target.serverId)
                ? { draft in
                    guard let headSHA = draft.headSHA else { return "Review state is still loading." }
                    switch await hosts.openReviewRequestDiff(
                        headSHA: headSHA, baseBranch: draft.baseBranch, in: target.worktree, serverId: target.serverId
                    ) {
                    case .success(let review):
                        client.openReviewTab(
                            review.summary.sessionID, title: review.summary.record.target.title,
                            serverId: target.serverId, worktree: target.worktree
                        )
                        return nil
                    case .failure(let error):
                        return error.message
                    }
                }
                : nil,
            loadDiff: { draft in
                guard let head = draft.headSHA, let base = draft.mergeBaseSHA else {
                    return .failure(NativePeerReviewGitClientError(message: "Review state is still loading."))
                }
                var git = NativePeerReviewGitClient(read: { await hosts.read($0, in: target.worktree, serverId: target.serverId) })
                git.readsImages = hosts.servesFileBytes(serverId: target.serverId)
                git.readsRangeImages = hosts.servesImageRevisions(serverId: target.serverId)
                // The range Review Branch Diff opens, read without saving a review on the host.
                let branch = ReviewSessionTarget.branch(worktreeID: worktree.id, repositoryPath: worktree.path, base: base, head: head)
                do {
                    let loaded = try await ReviewSessionLoader.peer(git: git).load(target: branch)
                    return .success((loaded.session, git.notes.truncated))
                } catch {
                    return .failure(NativePeerReviewGitClientError(message: error.localizedDescription))
                }
            },
            codeFontFamily: state.config.code.fontFamily,
            codeFontSize: CGFloat(state.config.code.fontSize),
            layoutMode: DiffPreferenceBindings(appState: state, wrapLines: .constant(false), showWhitespace: .constant(false)).layoutMode,
            onDismiss: { reviewDraftTarget = nil }
        )
    }

    private func commitSheet(
        _ target: (serverId: String, worktree: PeerHostWorktree), hosts: NativePeerHosts
    ) -> some View {
        let worktree = target.worktree.snapshot.worktree
        // The host sends what the message is suggested from; this Mac's model writes it.
        var suggest: (@MainActor () async -> CommitMessageSuggestion?)?
        if state.commitMessageSuggestionAvailable {
            suggest = {
                guard let input = await hosts.commitMessageInput(in: target.worktree, serverId: target.serverId) else {
                    return nil
                }
                return await state.makeCommitMessageSuggester().suggest(for: input)
            }
        }
        return NativePeerCommitSheet(
            subtitle: "\(worktree.branch) on \(client.selectedWorktreePeer?.name ?? "the host")",
            hasStaged: hasStagedChanges,
            suggest: suggest,
            commit: { subject, body, amend in
                let error = await hosts.mutate(
                    .commit(subject: subject, body: body, amend: amend), in: target.worktree, serverId: target.serverId
                )
                client.reloadWorkspace()
                return error
            },
            publish: commitPublish(target, hosts: hosts),
            onDismiss: { commitTarget = nil }
        )
    }

    /// The commit sheet's Commit & push, on a host that serves it and a branch
    /// with a code host; the host checks again before it commits.
    private func commitPublish(
        _ target: (serverId: String, worktree: PeerHostWorktree), hosts: NativePeerHosts
    ) -> NativePeerCommitSheet.Publish? {
        if let stackName = ggStagedStackName(target) {
            // On a stack, Commit & sync: the commit, then the stack's Sync, as locally.
            return NativePeerCommitSheet.Publish(
                availability: .gg(
                    disabledReason: ggStackRunning != nil ? "Another gg operation is running." : ggNewStackCommitDisabledReason
                )
            ) { subject, body, amend, _ in
                if let error = await hosts.mutate(
                    .commit(subject: subject, body: body, amend: amend), in: target.worktree, serverId: target.serverId
                ) {
                    return error
                }
                client.reloadWorkspace()
                // On the worktree committed, whatever is selected by now.
                runGGStackOperation(.action(.sync), stackName: stackName, on: target)
                return nil
            }
        }
        guard hosts.servesCommitPublish(serverId: target.serverId),
              let snapshot = reviewLoop.snapshot,
              let availability = CommitPublishAvailability.review(
                  snapshot: snapshot, isRefreshing: reviewLoop.showsRefreshProgress,
                  currentBranch: target.worktree.snapshot.worktree.branch, lastError: reviewLoop.lastError
              )
        else { return nil }
        return NativePeerCommitSheet.Publish(availability: availability) { subject, body, amend, isDraft in
            let result = await hosts.publishCommit(
                subject: subject, body: body, amend: amend, isDraft: isDraft, headSHA: snapshot.local.headSHA,
                in: target.worktree, serverId: target.serverId
            )
            client.reloadWorkspace()
            await readReviewStatus()
            if case .failure(let error) = result { return error.message }
            return nil
        }
    }

    /// The checkpoint list's reads, its create and restore sheets, and the delete confirmation.
    private func checkpointPrompts(_ content: some View) -> some View {
        content
        .task(id: checkpointsKey) { await readCheckpoints() }
        // "Restore files to before this request" in the peer transcript.
        .onChange(of: client.pendingCheckpointRestore) { _, requested in
            guard requested != nil, let id = client.takeCheckpointRestore() else { return }
            openTranscriptCheckpointRestore(id)
        }
        .sheet(isPresented: $creatingCheckpoint) {
            if let gitTarget {
                CreateCheckpointSheet(error: checkpointCreateError, disabled: checkpointInFlight) { label in
                    await createCheckpoint(label: label, on: gitTarget)
                }
            }
        }
        .sheet(item: $checkpointRestorePreview) { preview in
            if let gitTarget {
                RestoreCheckpointSheet(
                    preview: preview,
                    error: checkpointRestoreError,
                    inFlight: checkpointInFlight,
                    refresh: { await previewCheckpointRestore(preview.checkpointID, groupIDs: $0, on: gitTarget) },
                    restore: { await restoreCheckpoint(preview, groupIDs: $0, on: gitTarget) },
                    cancel: { checkpointRestorePreview = nil }
                )
            }
        }
        // The local copy: RightPaneView's checkpoint deletion dialog.
        .alert(
            "Delete checkpoint \(pendingCheckpointDeletion?.label ?? "")?",
            isPresented: Binding(
                get: { pendingCheckpointDeletion != nil },
                set: { if !$0 { pendingCheckpointDeletion = nil } }
            ),
            presenting: pendingCheckpointDeletion,
            actions: { checkpoint in
                Button("Delete", role: .destructive) {
                    pendingCheckpointDeletion = nil
                    if let gitTarget { runCheckpointChange(.deleteCheckpoint(id: checkpoint.id), on: gitTarget) }
                }
                Button("Cancel", role: .cancel) { pendingCheckpointDeletion = nil }
            },
            message: { _ in
                Text("This removes the checkpoint only. Your worktree is unchanged.")
            }
        )
    }

    @ViewBuilder
    private func checkpointsSection(
        _ target: (serverId: String, worktree: PeerHostWorktree), catalog: CheckpointCatalogSnapshot
    ) -> some View {
        SectionHeader(
            role: .checkpoints,
            title: "Checkpoints",
            count: catalog.summaries.count,
            expanded: checkpointsExpanded,
            onToggle: { checkpointsExpanded.toggle() }
        ) {
            Button {
                beginCheckpointCreation()
            } label: {
                Icon(name: "plus", size: 11, color: theme.color("fg-muted"))
                    .frame(width: 22, height: 20)
            }
            .buttonStyle(.borderless)
            .disabled(checkpointInFlight)
            .accessibilityLabel("Create checkpoint")
        }
        // Outside the fold, as the local one is.
        if checkpointRestoreInterrupted {
            CheckpointRecoveryCard(
                journal: nil, inFlight: checkpointInFlight, error: checkpointRecoveryError, status: nil,
                onRecover: { Task { await recoverCheckpointRestore(on: target) } }
            )
        }
        if checkpointsExpanded {
            ForEach(catalog.summaries) { checkpointCard($0, on: target) }
            CheckpointFooterRow(storageUsage: catalog.byteCount)
        }
    }

    private func checkpointCard(
        _ checkpoint: WorktreeCheckpointSummary, on target: (serverId: String, worktree: PeerHostWorktree)
    ) -> some View {
        let load = checkpointManifests[checkpoint.id]
        var manifest: WorktreeCheckpointManifest?
        var manifestError: String?
        if case .loaded(let loaded)? = load { manifest = loaded }
        if case .failed(let message)? = load { manifestError = message }
        let page = checkpointPages[checkpoint.id] ?? 0
        return CheckpointCard(
            checkpoint: checkpoint,
            expanded: load != nil,
            manifest: manifest,
            manifestLoading: load == .loading,
            manifestError: manifestError,
            mutationsDisabled: checkpointInFlight || checkpointRestoreInterrupted,
            blockedReason: checkpointRestoreInterrupted ? "Recover the interrupted restore first." : nil,
            fileListPageIndex: page,
            onToggle: { toggleCheckpoint(checkpoint.id, on: target) },
            onPreviousFilePage: { checkpointPages[checkpoint.id] = max(0, page - 1) },
            onNextFilePage: { checkpointPages[checkpoint.id] = page + 1 },
            onRestore: { openCheckpointRestore(checkpoint.id, on: target) },
            onDelete: { pendingCheckpointDeletion = checkpoint },
            onInspect: { client.openDocumentTab(.checkpointDiff(path: $0.primaryPath, checkpointID: checkpoint.id)) }
        )
    }

    /// Changes when the git target's checkpoints should be listed again: a new
    /// target, the host serving checkpoints, or a reconnect.
    private var checkpointsKey: String? {
        guard let gitTarget, let gitTargetKey, let hosts = client.hosts,
              hosts.servesCheckpoints(serverId: gitTarget.serverId)
        else { return nil }
        return "\(gitTargetKey)#\(hosts.subscriptions[gitTarget.serverId] ?? 0)"
    }

    /// The git target's checkpoints. A refusal or no answer keeps the last
    /// list; an open checkpoint diff closes once its checkpoint is gone. Only
    /// the latest read lands.
    private func readCheckpoints() async {
        checkpointReadGeneration += 1
        let generation = checkpointReadGeneration
        guard checkpointsKey != nil, let gitTarget, let hosts = client.hosts else {
            checkpoints = nil
            checkpointRestoreInterrupted = false
            checkpointManifests = [:]
            checkpointPages = [:]
            return
        }
        let key = gitTargetKey
        let read = await hosts.checkpoints(in: gitTarget.worktree, serverId: gitTarget.serverId)
        guard !Task.isCancelled, generation == checkpointReadGeneration, gitTargetKey == key, let read else { return }
        let listed = read.catalog
        let ids = Set(listed.summaries.map(\.id))
        checkpointManifests = checkpointManifests.filter { ids.contains($0.key) }
        checkpointPages = checkpointPages.filter { ids.contains($0.key) }
        checkpoints = listed
        checkpointRestoreInterrupted = read.interruptedRestore
        client.followCheckpoints(ids)
    }

    /// Opens or closes checkpoint `id`'s files; an open checkpoint is read on the host.
    private func toggleCheckpoint(_ id: CheckpointID, on target: (serverId: String, worktree: PeerHostWorktree)) {
        guard checkpointManifests.removeValue(forKey: id) == nil, let hosts = client.hosts else { return }
        checkpointManifests[id] = .loading
        let key = gitTargetKey
        Task { @MainActor in
            let result = await hosts.checkpointManifest(id, in: target.worktree, serverId: target.serverId)
            // Closed since it was asked for.
            guard gitTargetKey == key, checkpointManifests[id] != nil else { return }
            let load: NativePeerWorkspace.Load<WorktreeCheckpointManifest> = switch result {
            case .success(let manifest): .loaded(manifest)
            case .failure(let error): .failed(error.message)
            }
            checkpointManifests[id] = load
        }
    }

    private func beginCheckpointCreation() {
        checkpointCreateError = nil
        creatingCheckpoint = true
    }

    /// The new checkpoint, listed again; nil with `checkpointCreateError` set when it failed.
    private func createCheckpoint(
        label: String, on target: (serverId: String, worktree: PeerHostWorktree)
    ) async -> WorktreeCheckpointManifest? {
        guard let hosts = client.hosts, !checkpointInFlight else { return nil }
        checkpointInFlight = true
        checkpointCreateError = nil
        let key = gitTargetKey
        let result = await hosts.createCheckpoint(label: label, in: target.worktree, serverId: target.serverId)
        checkpointInFlight = false
        // The selection moved on: the answer belongs to another worktree.
        guard gitTargetKey == key else { return nil }
        Task { await readCheckpoints() }
        switch result {
        case .success(let manifest):
            return manifest
        case .failure(let error):
            checkpointCreateError = error.message
            return nil
        }
    }

    /// The transcript's restore: shows Changes, where the sheet's context and
    /// any refusal are visible, then opens the restore as the card does.
    private func openTranscriptCheckpointRestore(_ id: CheckpointID) {
        guard let gitTarget, client.hosts?.servesCheckpoints(serverId: gitTarget.serverId) == true else { return }
        let tabs = self.tabs
        // Not `resolve`: it collapses the pane when Changes is already shown.
        handle(collapsed ? .expand(.changes) : .select(.changes), tabs: tabs)
        guard !checkpointInFlight else {
            gitError = "A checkpoint action is already running."
            return
        }
        openCheckpointRestore(id, on: gitTarget)
    }

    /// Reads what restoring checkpoint `id` would change and shows it in the restore sheet.
    private func openCheckpointRestore(_ id: CheckpointID, on target: (serverId: String, worktree: PeerHostWorktree)) {
        gitError = nil
        checkpointRestoreError = nil
        let key = gitTargetKey
        Task { @MainActor in
            await previewCheckpointRestore(id, groupIDs: nil, on: target)
            // Before the sheet shows, its error lands in the rail.
            if gitTargetKey == key, checkpointRestorePreview == nil { gitError = checkpointRestoreError }
        }
    }

    /// Reads the restore preview again for `groupIDs`; a failure shows in the restore sheet.
    private func previewCheckpointRestore(
        _ id: CheckpointID, groupIDs: Set<UUID>?, on target: (serverId: String, worktree: PeerHostWorktree)
    ) async {
        guard let hosts = client.hosts, !checkpointInFlight else { return }
        checkpointInFlight = true
        let key = gitTargetKey
        let result = await hosts.checkpointRestorePreview(id, groupIDs: groupIDs, in: target.worktree, serverId: target.serverId)
        checkpointInFlight = false
        guard gitTargetKey == key else { return }
        switch result {
        case .success(let preview):
            checkpointRestoreError = nil
            checkpointRestorePreview = preview
        case .failure(let error):
            checkpointRestoreError = error.message
        }
    }

    /// Restores `groupIDs` as `preview` showed them; true once restored.
    private func restoreCheckpoint(
        _ preview: CheckpointRestorePreview, groupIDs: Set<UUID>, on target: (serverId: String, worktree: PeerHostWorktree)
    ) async -> Bool {
        guard let hosts = client.hosts, !checkpointInFlight else { return false }
        let unsaved = client.unsavedHostFilePaths(serverId: target.serverId, worktreeID: target.worktree.snapshot.worktree.id)
        if let refusal = NativePeerSessions.restoreRefusal(unsavedPaths: unsaved) {
            checkpointRestoreError = refusal
            return false
        }
        checkpointInFlight = true
        let key = gitTargetKey
        let change = HostWorktreeChange.restoreCheckpoint(
            id: preview.checkpointID, groupIDs: groupIDs, fingerprint: preview.currentFingerprint
        )
        let error = await hosts.mutate(change, in: target.worktree, serverId: target.serverId)
        checkpointInFlight = false
        guard gitTargetKey == key else { return false }
        client.reloadWorkspace()
        // The restore took a recovery checkpoint first.
        Task { await readCheckpoints() }
        checkpointRestoreError = error
        if error == nil { checkpointRestorePreview = nil }
        return error == nil
    }

    /// Recovers the host's interrupted restore, as the local Recover does, then lists the checkpoints again.
    private func recoverCheckpointRestore(on target: (serverId: String, worktree: PeerHostWorktree)) async {
        guard let hosts = client.hosts, !checkpointInFlight else { return }
        // Recovery rolls files back on the host, as a restore does: never under unsaved host edits.
        let unsaved = client.unsavedHostFilePaths(serverId: target.serverId, worktreeID: target.worktree.snapshot.worktree.id)
        if let refusal = NativePeerSessions.restoreRefusal(unsavedPaths: unsaved) {
            checkpointRecoveryError = refusal
            return
        }
        checkpointInFlight = true
        let key = gitTargetKey
        let error = await hosts.mutate(.recoverCheckpointRestore, in: target.worktree, serverId: target.serverId)
        checkpointInFlight = false
        guard gitTargetKey == key else { return }
        checkpointRecoveryError = error
        client.reloadWorkspace()
        await readCheckpoints()
    }

    /// Runs a checkpoint `change`, then lists the checkpoints again.
    private func runCheckpointChange(_ change: HostWorktreeChange, on target: (serverId: String, worktree: PeerHostWorktree)) {
        runGit(change, on: target) { Task { await readCheckpoints() } }
    }

    private var agentTab: some View {
        let canOpen = client.selectedWorktree.map { client.canOpenSessionTabs(serverId: $0.serverId) } ?? false
        return VStack(spacing: 0) {
            if let error = client.sessionTabError {
                NativePeerRailMessage(text: error)
            }
            AgentTabView(
                rollup: peerAgentRollup,
                agentLookup: { agentID in
                    state.agent(id: agentID == AgentKind.cursor.rawValue ? "cursor-agent" : agentID)
                },
                actions: AgentSidebarActions(
                    onFocus: { rowID in
                        if case .acp(let sessionID) = rowID { client.openSession(sessionID) }
                    },
                    onInterrupt: { client.stop(sessionId: $0) },
                    onFollowUp: client.selectedWorktree.map { client.canSendFollowUps(serverId: $0.serverId) } == true
                        ? { sessionID, text in client.sendFollowUp(text, to: sessionID) }
                        : nil,
                    onDelegate: nil
                ),
                controllableSessionIDs: client.selectedWorktreePeer?.state.carriesSessions == true
                    ? Set((client.selectedWorktreeGroup?.sessions ?? []).filter(\.isActive).map(\.id))
                    : [],
                followUps: $client.railFollowUps,
                // Peer rows carry no context usage or subagents to unfold.
                disclosure: .constant(.init()),
                disabledReason: { row in
                    row.state == .detached && !canOpen
                        ? "\(client.selectedWorktreePeer?.name ?? "This Mac") needs a newer Alas to open past sessions."
                        : nil
                },
                // The host names the delegating Mac; resolve it by name.
                delegatedFromIcon: { row in row.delegatedFromName.map { state.peerIcon(named: $0) } ?? .laptop }
            )
            .id(client.selectedWorktree)
        }
    }

    @ViewBuilder
    private var filesTab: some View {
        switch client.workspace.fileTree {
        case .idle, .loading:
            RightPaneLoadingSkeletonView(activeTab: .files)
        case .failed(let message):
            NativePeerRailMessage(text: message)
        case .loaded(let nodes):
            VStack(spacing: 0) {
                if client.workspace.fileTreeTruncated {
                    NativePeerRailMessage(text: "The peer shortened one or more directory listings.")
                }
                FilesTabView(
                    nodes: nodes,
                    fileTreeGeneration: 0,
                    fileTreeRefreshRevision: client.workspace.fileTreeRevision,
                    // Only used to build copied full paths; the path is the peer's.
                    worktreePath: URL(fileURLWithPath: client.workspaceWorktreePath ?? "/"),
                    openPaths: $openPaths,
                    onSelectFile: { client.openDocumentTab(.file(path: $0.path)) },
                    onFileHistory: fileHistoryAction.map { history in { history($0.path) } },
                    onCreateFile: { createHostFile(in: $0) },
                    onCreateFolder: { createHostFolder(in: $0) },
                    shouldAutoLoadChildren: { client.workspace.shouldLoadChildren(path: $0, childrenState: $1) },
                    onLoadChildren: { client.loadFileTreeChildren(path: $0) },
                    // A host only sends ignored files when asked, so they show as the setting says.
                    showIgnored: state.config.files.showIgnored,
                    revealPath: nil,
                    revealTick: 0,
                    onClearReveal: {},
                    bookmarkOpenPaths: $bookmarkOpenPaths,
                    readOnly: true,
                    createsOnPeer: client.hostFileTarget != nil
                )
            }
        }
    }

    /// Asks for a name and makes an empty file in `directory` on the host, then opens it.
    private func createHostFile(in directory: String) {
        guard client.hostFileTarget != nil,
              let name = state.promptForChildName(title: "New File", defaultValue: "untitled.txt")
        else { return }
        state.createPeerHostFile(at: AppState.childPath(name: name, directoryPath: directory))
    }

    /// Asks for a name and makes a folder in `directory` on the host.
    private func createHostFolder(in directory: String) {
        guard let target = client.hostFileTarget, let hosts = client.hosts,
              let name = state.promptForChildName(title: "New Folder", defaultValue: "New Folder")
        else { return }
        let path = AppState.childPath(name: name, directoryPath: directory)
        Task {
            if let error = await hosts.createFolder(path, in: target.worktree, serverId: target.serverId) {
                state.showFileActionError(title: "New Folder Failed", message: error)
                return
            }
            client.reloadWorkspace()
        }
    }

    /// A folder project has no Changes tab, so it shows Files in its place.
    private var isFolder: Bool { client.selectedWorktreeGroup?.isFolder == true }
    /// The selected worktree on a host that serves its Run tab.
    private var runTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selection = client.selectedWorktree, let host = client.selectedWorktreeGroup?.host,
              client.hosts?.servesRuns(serverId: selection.serverId) == true
        else { return nil }
        return (selection.serverId, host)
    }

    /// The selected worktree on a host that serves its git actions.
    private var gitTarget: (serverId: String, worktree: PeerHostWorktree)? { client.hostGitTarget }

    /// Copy Diff: reads `file`'s diff from the host and copies it as a patch,
    /// as a local row copies `git diff`. A diff the host cut off is not copied.
    private func copyDiff(_ file: ChangedFile, on target: (serverId: String, worktree: PeerHostWorktree)) {
        guard let hosts = client.hosts else { return }
        Task { @MainActor in
            let read = HostWorktreeRead.fileDiff(
                path: file.path, stage: file.stage.rawValue, comparisonMode: nil, base: client.comparisonBase)
            switch await hosts.read(read, in: target.worktree, serverId: target.serverId) {
            case .fileDiffResult(_, _, _, let hunks, let truncated, _)?:
                if truncated {
                    gitError = "The host cut off \(file.path)'s diff, so it wasn't copied."
                } else {
                    gitError = nil
                    Clipboard.copy(NativePeerWorkspace.patchText(for: file, hunks: hunks))
                }
            case .fileDiffFailed(_, _, _, let reason, let message)?:
                gitError = NativePeerWorkspace.describe(reason, message: message)
            default:
                gitError = NativePeerWorkspace.offlineMessage
            }
        }
    }

    /// Opens a path's history; nil, disabling File History, on a host that doesn't serve it.
    private var fileHistoryAction: ((String) -> Void)? {
        client.hostHistoryTarget == nil ? nil : { client.openFileHistoryTab(path: $0) }
    }

    private var gitTargetKey: String? {
        gitTarget.map { "\($0.serverId)/\($0.worktree.snapshot.worktree.id)" }
    }

    private var hasStagedChanges: Bool {
        if case .loaded(let changes) = client.workspace.changes { return !changes.staged.isEmpty }
        return false
    }

    /// The git target's status as the host's events last sent it.
    private var liveReviewStatus: ReviewLoopSnapshot? {
        gitTarget.flatMap { client.hosts?.reviewStatuses[$0.serverId]?[$0.worktree.snapshot.worktree.id] }
    }

    /// The host's branch when it is behind its upstream, as `showBehindUpstreamChip`.
    private var behindUpstream: ReviewLoopLocalState? {
        guard gitTarget != nil, let local = reviewLoop.snapshot?.local, local.hasUpstream,
              local.upstreamAheadCommitCount > 0, !local.branchName.isEmpty
        else { return nil }
        return local
    }

    /// The host's branch when it is behind its base, as `showBehindBaseChip`:
    /// not on a detached HEAD, nor on the base branch itself.
    private var behindBase: ReviewLoopBehindBase? {
        guard gitTarget != nil, let local = reviewLoop.snapshot?.local, let behind = local.behindBase,
              behind.count > 0, !local.branchName.isEmpty, local.branchName != local.baseBranch
        else { return nil }
        return behind
    }

    /// The selected host worktree, on a host that serves its Artifacts tab.
    private var artifactsTarget: (serverId: String, worktree: PeerHostWorktree)? {
        guard let selection = client.selectedWorktree, let worktree = client.selectedWorktreeGroup?.host,
              client.hosts?.servesWorktreeArtifacts(serverId: selection.serverId) == true,
              worktree.project.host == nil
        else { return nil }
        return (selection.serverId, worktree)
    }

    private var deviceHost: String? {
        guard let serverId = client.selectedWorktree?.serverId,
              state.remotePeers.supportsPeerDevices(serverId: serverId) else { return nil }
        return serverId
    }

    private var tabs: [RightPaneTab] {
        RightPaneTab.peerAvailable(
            isFolder: isFolder, servesRuns: runTarget != nil, servesDevices: deviceHost != nil,
            servesArtifacts: artifactsTarget != nil
        )
    }

    /// Keeps the folder rule (Files in place of Changes) and drops a Run tab
    /// the host no longer serves.
    private func shownTab(in tabs: [RightPaneTab]) -> RightPaneTab {
        tabs.contains(activeTab) ? activeTab : tabs[0]
    }

    private var runningScriptNames: [String] {
        guard let runTarget else { return [] }
        let worktreeID = runTarget.worktree.snapshot.worktree.id
        return (client.hosts?.runs[runTarget.serverId] ?? [])
            .filter { $0.worktreeID == worktreeID && $0.status.isActive }
            .map(\.scriptName)
    }

    private var activeRunCount: Int {
        guard let runTarget else { return 0 }
        let worktreeID = runTarget.worktree.snapshot.worktree.id
        return client.hosts?.runs[runTarget.serverId]?.count(where: { $0.worktreeID == worktreeID && $0.status.isActive }) ?? 0
    }

    /// The worktree's sessions as the Agent tab lists them; its active count
    /// badges the rail, as the local one does.
    private var peerAgentRollup: AgentSidebarRollup {
        let sessions = client.selectedWorktreeGroup?.sessions ?? []
        return AgentSidebarRollupBuilder.peer(sessions, delegatedFromNames: client.delegatedFromNames(of: sessions))
    }

    private var changesCount: Int {
        // The working tree's files, as the local badge and the section header count.
        if case .loaded(let changes) = client.workspace.changes {
            return WorkingTreeChangeGroup.group(files: changes.staged + changes.unstaged).count
        }
        return client.selectedWorktreeGroup?.worktree?.changedFileCount ?? 0
    }

    private func handle(_ action: RightPaneRailAction, tabs: [RightPaneTab]) {
        let outcome = RightPaneRailModel.apply(
            action,
            currentTab: shownTab(in: tabs),
            currentVisible: state.config.rightPaneVisible
        )
        activeTab = outcome.tab
        if state.config.rightPaneVisible != outcome.visible {
            state.config.rightPaneVisible = outcome.visible
            state.saveConfig()
        }
    }
}

private enum IntegrateKind {
    case merge, rebase
}
