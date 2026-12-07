import AppKit
import SwiftUI

struct NewWorktreePresentation: Identifiable, Equatable {
    let id = UUID()
    let projectId: String?
}

struct NewProjectPresentation: Identifiable, Equatable {
    let id = UUID()
    let kind: ProjectKind
}

struct WorktreeCleanupPresentation: Identifiable, Equatable {
    let id = UUID()
    let projectId: String
}

private struct ReviewSessionLaunchError: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

enum RootWorkspaceVisibilityPolicy {
    static func showsWorkspace(
        hasProjects: Bool,
        hasWorkspaceContent: Bool = false,
        hasAttentionHistory: Bool = false,
        hasAttentionHistoryLoadError: Bool = false,
        hasPeerGroups: Bool = false
    ) -> Bool {
        hasProjects || hasAttentionHistory || hasAttentionHistoryLoadError || hasPeerGroups
            || hasWorkspaceContent
    }
}

struct RootView: View {
    @Bindable var state: AppState
    @State private var newProjectPresentation: NewProjectPresentation?
    @State private var approvalStackHeight: CGFloat = 0
    @State private var editingProject: ProjectConfig?
    @State private var removingProject: ProjectConfig?
    @State private var newWorktreePresentation: NewWorktreePresentation?
    @State private var creatingWorkspaceCheckout: Workspace?
    @State private var editingWorkspace: Workspace?
    @State private var reviewSessionLaunchError: ReviewSessionLaunchError?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        rootContent
            .environment(\.approvalNotificationInset, approvalStackHeight > 0 ? approvalStackHeight + 24 : 0)
            .overlay(alignment: .bottomTrailing) {
                // One stack so the What's new card sits above pairing
                // approvals instead of covering their controls.
                VStack(alignment: .trailing, spacing: 0) {
                    WhatsNewCardHost(state: state)
                        .padding(.bottom, approvalStackHeight > 0 ? 12 : 0)
                    RemotePairingApprovalStack(coordinator: state.remotePairingApprovals)
                        .frame(maxWidth: 380)
                }
                // This overlay sits outside the scope that injects the scale.
                .padding(DesignScale.resolved(for: state.config.density).space[4])
            }
            .onPreferenceChange(ApprovalStackHeightKey.self) { approvalStackHeight = $0 }
            .onChange(of: state.themeStore.current.id, initial: true) { _, _ in
                // `initial: true` is load-bearing: AppState.init() calls
                // WindowAppearance.apply too, but that runs before the SwiftUI
                // Window's NSWindow exists, so the per-window appearance never
                // gets set. Without firing on first appearance, light-mode
                // launches render half-dark until the user toggles the theme.
                WindowAppearance.apply(darkMode: state.themeStore.current.darkMode)
            }
            .onChange(of: state.themeStore.current, initial: true) { _, theme in
                MermaidDiagramViewerController.shared.updateTheme(theme)
            }
            .background(WindowConfigurator(blocksSystemTitlebarDrag: true))
            .frame(minWidth: 700, minHeight: 600)
            .ignoresSafeArea()
            .modifier(RootCommandHandlers(
                state: state,
                newWorktreePresentation: $newWorktreePresentation,
                newProjectPresentation: $newProjectPresentation,
                selectedWorktree: selectedWorktree,
                openSettings: openSettingsWindow
            ))
            .modifier(RootPresentationHandlers(
                state: state,
                newProjectPresentation: $newProjectPresentation,
                editingProject: $editingProject,
                removingProject: $removingProject,
                newWorktreePresentation: $newWorktreePresentation
            ))
            .sheet(item: $creatingWorkspaceCheckout) { workspace in
                CreateWorkspaceCheckoutDialog(
                    state: state,
                    workspace: workspace,
                    presented: Binding(
                        get: { creatingWorkspaceCheckout != nil },
                        set: { if !$0 { creatingWorkspaceCheckout = nil } }
                    )
                )
            }
            // Here rather than in the peers sidebar, so the peer tab strip's
            // "+" still opens it while the sidebar is hidden.
            .sheet(item: Binding(
                get: { state.nativePeerSessions?.newSession },
                set: { if $0 == nil { state.nativePeerSessions?.cancelNewSession() } }
            )) { _ in
                if let client = state.nativePeerSessions {
                    NativePeerNewSessionSheet(client: client)
                        // A peer's worktree hook is approved over this sheet.
                        .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
                }
            }
            .sheet(item: $editingWorkspace) { workspace in
                EditWorkspaceDialog(
                    state: state,
                    workspace: workspace,
                    presented: Binding(
                        get: { editingWorkspace != nil },
                        set: { if !$0 { editingWorkspace = nil } }
                    )
                )
            }
            .alert(
                "Could not open review session",
                isPresented: Binding(
                    get: { reviewSessionLaunchError != nil },
                    set: { if !$0 { reviewSessionLaunchError = nil } }
                ),
                presenting: reviewSessionLaunchError
            ) { _ in
                Button("OK", role: .cancel) {
                    reviewSessionLaunchError = nil
                }
            } message: { error in
                Text(error.message)
            }
            .alert(
                "Could not close tab",
                isPresented: Binding(
                    get: { state.nativePeerSessions?.tabCloseError != nil },
                    set: { if !$0 { state.nativePeerSessions?.tabCloseError = nil } }
                ),
                presenting: state.nativePeerSessions?.tabCloseError
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .task {
                state.startHarness()
                let isRecovering = state.suppressesRestoredRightPaneAfterAbandonedStartup
                if Self.shouldRefreshProjectTopologiesOnStartup(isRecoveringFromAbandonedStartup: isRecovering) {
                    _ = await state.refreshAllProjectTopologies()
                } else {
                    state.projectsManager.populateConfiguredProjectWorktreesForRecovery()
                    state.reconcileSelectionAfterOwnershipChange()
                }
                guard !Task.isCancelled else { return }
                await state.syncNoProjectEntry()
                // Recovery launch avoids replaying the failed refresh, but still
                // seeds project roots so tab and selection resolution can recover.
                state.reloadTabs()
                Task { await state.startPluginsIfEnabled() }
                if state.selectedWorktreeId == nil {
                    state.selectInitialWorktree(
                        id: state.resolvedSelectionForActiveSpaceForStartup(),
                        includeRemoteStatus: !isRecovering
                    )
                }
                state.completeStartupRecoveryIfCenterPaneWillNotAppear()
                state.startAllProjectGitWatchers(includeRemoteProjects: !isRecovering)
                state.rescanAgents()
                // Schedules and shepherded requests need reconciled worktrees
                // to resolve their targets, so both clocks start only once
                // topology is loaded.
                state.startRunScheduler()
                state.startReviewShepherd()
                state.startArchivedWorktreePruning()
                state.startWorktreeCleanupReminders()
                // Last, so the card lands on the restored workspace rather
                // than the loading UI.
                state.whatsNew.evaluateOnLaunch(hasConfiguredProjects: !state.userProjects.isEmpty)
            }
            .onChange(of: state.selectedWorktreeId) { _, _ in
                state.completeStartupRecoveryIfCenterPaneWillNotAppear()
            }
            // Last, so the sheets and alerts attached above inherit them too: a
            // sheet presented from outside this scope falls back to the default
            // dark theme, which is how light mode got dark dialogs.
            .environment(\.theme, state.themeStore.current)
            .environment(\.designScale, .resolved(for: state.config.density))
            .onChange(of: state.config.density, initial: true) { _, density in
                HostedDesignScale.current = .resolved(for: density)
            }
    }

    private var rootContent: some View {
        ZStack {
            mainContent
            FileSearchDialog(appState: state)
            RepoSelectorDialog(appState: state)
            AgentLauncherDialog(
                appState: state,
                selectedWorktree: selectedWorktree,
                selectedWorkspaceCheckout: { state.selectedWorkspaceCheckout }
            )
            ReviewTargetDialog(appState: state)
            RunScriptDialog(appState: state, selectedWorktree: selectedWorktree)
        }
    }

    static func shouldRefreshProjectTopologiesOnStartup(
        isRecoveringFromAbandonedStartup: Bool
    ) -> Bool {
        !isRecoveringFromAbandonedStartup
    }

    @ViewBuilder
    private var mainContent: some View {
        if state.isPreviewingFirstRunScreen {
            EmptyState(
                onAddProject: { newProjectPresentation = NewProjectPresentation(kind: .git) },
                onAddFolder: { newProjectPresentation = NewProjectPresentation(kind: .folder) },
                onExitPreview: { state.isPreviewingFirstRunScreen = false }
            )
        } else if !RootWorkspaceVisibilityPolicy.showsWorkspace(
            // The "No project" entry alone is enough to need the sidebar.
            hasProjects: state.hasSessionTarget,
            hasWorkspaceContent: !state.workspacesManager.workspaces.isEmpty || !state.workspacesManager.checkouts.isEmpty,
            hasAttentionHistory: !state.attentionStore.events.isEmpty,
            hasAttentionHistoryLoadError: state.attentionStore.loadError != nil,
            hasPeerGroups: state.nativePeerSessions?.hasGroups == true
        ) {
            EmptyState(
                onAddProject: { newProjectPresentation = NewProjectPresentation(kind: .git) },
                onAddFolder: { newProjectPresentation = NewProjectPresentation(kind: .folder) }
            )
        } else {
            let rightPaneSelection = rightPaneSelectionState
            let rightPaneRailExists = rightPaneSelection.showsRightPane
                && !state.suppressesRestoredRightPaneAfterAbandonedStartup
            ThreePaneLayout(
                sidebarWidth: Binding(
                    get: { state.config.sidebarWidth },
                    set: { state.config.sidebarWidth = $0 }
                ),
                rightWidth: Binding(
                    get: { state.config.rightPaneWidth },
                    set: { state.config.rightPaneWidth = $0 }
                ),
                sidebarVisible: state.config.sidebarVisible && !state.hidesSidePanes,
                rightVisible: state.config.rightPaneVisible
                    && rightPaneSelection.showsRightPane
                    && !state.suppressesRestoredRightPaneAfterAbandonedStartup
                    && !state.hidesSidePanes,
                collapsedRailWidth: rightPaneSelection.showsRightPane
                    && !state.suppressesRestoredRightPaneAfterAbandonedStartup
                    && !state.hidesSidePanes
                    ? Double(RightPaneRail.width)
                    : nil,
                onWidthsChanged: { state.saveConfig() },
                sidebar: { sidebarContent },
                center: { effectiveRightPaneVisible in
                    centerContent(
                        effectiveRightPaneVisible: effectiveRightPaneVisible,
                        hasRightPaneRail: rightPaneRailExists,
                        rightPaneStartupSuppressed: state.suppressesRestoredRightPaneAfterAbandonedStartup
                    )
                },
                right: { collapsed in rightContent(selection: rightPaneSelection, collapsed: collapsed) }
            )
            .safeAreaInset(edge: .bottom, spacing: 0) { PluginWorkspaceFooter(state: state) }
        }
    }

    private var sidebarContent: some View {
        SidebarView(
            state: state,
            collapsedProjects: Binding(
                get: { Set(state.config.collapsedProjectIds) },
                set: { collapsedProjects in
                    state.config.collapsedProjectIds = collapsedProjects.sorted()
                    state.saveConfig()
                }
            ),
            onSettings: { openSettingsWindow() },
            onAddProject: { newProjectPresentation = NewProjectPresentation(kind: .git) },
            onAddFolder: { newProjectPresentation = NewProjectPresentation(kind: .folder) },
            onEditProject: { projectId in
                editingProject = state.projects.first { $0.id == projectId }
            },
            onRemoveProject: { projectId in
                removingProject = state.projects.first { $0.id == projectId }
            },
            onNewWorktree: { projectId in
                newWorktreePresentation = NewWorktreePresentation(projectId: projectId)
            },
            onCleanupWorktrees: { projectId in
                state.presentWorktreeCleanup(projectId: projectId)
            },
            onHideSidebar: {
                state.config.sidebarVisible = false
                state.saveConfig()
            }
        )
    }

    @ViewBuilder
    private func rightContent(selection: RightPaneSelectionState, collapsed: Bool) -> some View {
        switch selection {
        case .empty:
            EmptyView()
        case .active(let wt):
            RightPaneView(
                state: state,
                worktree: wt,
                collapsed: collapsed,
                onSelectChangedFile: { file in
                    openOrFocusDiff(
                        worktree: wt,
                        path: file.path,
                        staged: file.stage == .staged,
                        originalPath: file.renameFrom
                    )
                },
                onSelectTreeFile: { node in
                    openOrFocusEditor(worktree: wt, path: node.path)
                },
                onSelectCommit: { commit in
                    openOrFocusCommit(worktree: wt, commit: commit)
                },
                onEditCommit: { commit, baseRef in
                    openOrFocusCommitEditor(worktree: wt, commit: commit, baseRef: baseRef)
                },
                onReviewCommit: { commit in
                    openOrFocusReviewSession(
                        worktree: wt,
                        target: Self.commitReviewSessionTarget(worktree: wt, commit: commit)
                    )
                },
                onReviewScope: { option in
                    openReviewScope(option, worktree: wt)
                }
            )
        case .creating(let wt):
            RightPaneTransitionalView(state: state, worktree: wt, kind: .creating, collapsed: collapsed)
        case .createFailed(let wt):
            RightPaneTransitionalView(state: state, worktree: wt, kind: .createFailed, collapsed: collapsed)
        case .peer:
            if let client = state.nativePeerSessions {
                NativePeerRightPaneView(state: state, client: client, collapsed: collapsed)
            }
        }
    }

    private var rightPaneSelectionState: RightPaneSelectionState {
        RightPaneSelectionStateResolver(
            selectedWorktreeId: state.selectedWorktreeId,
            projects: state.navigationProjects,
            projectsManager: state.projectsManager,
            allowedWorktreeIDs: state.checkoutScopedWorktreeIDs,
            checkoutFocusedWorktreeScope: state.checkoutFocusedWorktreeScope,
            peerSelected: state.nativePeerSessions?.coversCenterPane == true,
            peerWorktree: state.nativePeerSessions.flatMap {
                $0.selectedWorktreeGroup?.worktree == nil ? nil : $0.selectedWorktree
            }
        ).resolve()
    }

    private func openSettingsWindow() {
        openWindow(id: "settings")
    }

    @ViewBuilder
    private func centerContent(
        effectiveRightPaneVisible: Bool,
        hasRightPaneRail: Bool,
        rightPaneStartupSuppressed: Bool
    ) -> some View {
        if let client = state.nativePeerSessions, client.coversCenterPane {
            VStack(spacing: 0) {
                if let selection = client.selectedWorktree {
                    NativePeerTabBar(
                        client: client,
                        selection: selection,
                        agentLookup: { state.agent(id: $0) },
                        sidebarHidden: !state.config.sidebarVisible,
                        onRevealSidebar: {
                            state.config.sidebarVisible = true
                            state.saveConfig()
                        },
                        onCloseSession: { state.requestClosePeerSessionTab($0) },
                        onCloseConsole: { consoleId, peerName in
                            state.requestTerminatePeerConsole(
                                serverId: selection.serverId, consoleId: consoleId, peerName: peerName
                            )
                        },
                        onRenameSession: { state.renamePeerSessionTab($0) },
                        onCopySessionMarkdown: { state.copyPeerSessionMarkdown($0) },
                        onSaveSessionMarkdown: { state.exportPeerSessionMarkdown($0) },
                        onArchiveSession: { state.archivePeerSession($0) },
                        onCloseTabs: { tabs in
                            let peerName = client.snapshot.groups.first { $0.serverId == selection.serverId }?.name ?? ""
                            state.requestClosePeerTabs(tabs, serverId: selection.serverId, peerName: peerName)
                        },
                        onShowRuns: { state.showPeerRightPaneTab(.run) }
                    )
                }
                ZStack {
                    peerCenterContent(client)
                    peerReviewTabs(client)
                }
            }
        } else {
            worktreeCenterContent(
                effectiveRightPaneVisible: effectiveRightPaneVisible,
                hasRightPaneRail: hasRightPaneRail,
                rightPaneStartupSuppressed: rightPaneStartupSuppressed
            )
        }
    }

    /// Applies a hunk action to `document`'s diff on its host, then reloads
    /// the workspace; nil unless the host serves hunks and this is a staged or unstaged diff.
    private func peerHunkApplier(
        _ document: NativePeerWorkspace.Document, client: NativePeerSessions
    ) -> (@MainActor (HostHunkAction, Int, ParsedDiff.Hunk) async -> String?)? {
        guard case .diff(let path, let stage?) = document, let target = client.hostGitTarget, let hosts = client.hosts,
              hosts.servesHunks(serverId: target.serverId)
        else { return nil }
        return { action, index, hunk in
            // The header and hash of the hunk as the host sent it.
            let change = HostWorktreeChange.hunk(
                path: path, stage: stage, index: index, header: hunk.header,
                linesHash: RemoteDiffHunk(hunk).linesHash, action: action
            )
            let error = await hosts.mutate(change, in: target.worktree, serverId: target.serverId)
            client.reloadWorkspace()
            return error
        }
    }

    /// The selected peer tab's content. A peer review or document opens over it.
    /// The local empty tab's actions a peer worktree can serve: a shell on
    /// its host, then a session.
    private func peerEmptyTabActions(
        _ client: NativePeerSessions, selection: NativePeerWorktreeSelection
    ) -> [EmptyTabAction] {
        var actions: [EmptyTabAction] = []
        if let consoles = client.consoles, consoles.canOpen(serverId: selection.serverId),
           let worktreeId = client.selectedWorktreeGroup?.peerWorktreeId {
            actions.append(EmptyTabAction(
                icon: "terminal",
                title: "New Terminal",
                subtitle: "Open a shell in this worktree",
                shortcut: state.binding(for: .newTerminalTab)?.displayString,
                action: { consoles.openTerminal(serverId: selection.serverId, worktreeId: worktreeId) }
            ))
        }
        if let target = client.newSessionTarget(in: selection) {
            actions.append(EmptyTabAction(
                icon: "sparkle",
                title: "New Session",
                subtitle: "Pick an agent on \(target.peer.name)",
                action: { client.beginNewSession(in: selection) }
            ))
        }
        return actions
    }

    /// A peer commit's row in the Changes rail, which heads its tab.
    private static func peerListedCommit(
        _ sha: String, in changes: NativePeerWorkspace.Load<NativePeerWorkspace.Changes>
    ) -> RemoteCommit? {
        guard case .loaded(let loaded) = changes else { return nil }
        return loaded.commits.first { $0.sha == sha }
    }

    /// Reads a peer commit's details for its tab's header, where the host serves them.
    private func peerCommitDetailsLoader(_ sha: String, client: NativePeerSessions) -> (() async -> CommitDetails?)? {
        guard let hosts = client.hosts, let serverId = client.selectedWorktree?.serverId,
              let worktree = client.selectedWorktreeGroup?.host, hosts.servesCommitEdit(serverId: serverId)
        else { return nil }
        return { try? await hosts.commitDetails(sha, in: worktree, serverId: serverId).get() }
    }

    /// The working-tree file behind a peer diff, which "Open File" opens.
    private static func peerOpensFile(from document: NativePeerWorkspace.Document) -> String? {
        if case .diff(let path, .some) = document { return path }
        return nil
    }

    /// Every open review tab, the selected one shown. The others stay
    /// mounted, hidden, so their unsent comments and summaries survive.
    @ViewBuilder
    private func peerReviewTabs(_ client: NativePeerSessions) -> some View {
        if let hosts = client.hosts {
            ForEach(client.reviewTabs, id: \.tabKey) { review in
                let shown = client.openedReview?.tabKey == review.tabKey
                peerReviewView(review, hosts: hosts, openings: shown ? client.reviewOpenings : nil, client: client)
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(shown)
                    .disabled(!shown)
                    .accessibilityHidden(!shown)
                    .environment(\.reviewTakesFind, shown)
            }
        }
    }

    private func peerReviewView(
        _ review: NativePeerReviewSelection, hosts: NativePeerHosts, openings: Int?, client: NativePeerSessions
    ) -> some View {
        NativePeerReviewView(
            hosts: hosts,
            selection: review,
            codeFontFamily: state.config.code.fontFamily,
            codeFontSize: CGFloat(state.config.code.fontSize),
            openings: openings,
            onClose: { client.closeReviewTab() }
        )
        // A new review starts from fresh state, so a reply to the
        // previous one lands nowhere.
        .id(review.tabKey)
    }

    @ViewBuilder
    private func peerCenterContent(_ client: NativePeerSessions) -> some View {
        if let review = client.openedReview {
            // A review tab draws in `peerReviewTabs`; one without a tab draws here.
            if let hosts = client.hosts, !client.reviewTabs.contains(where: { $0.tabKey == review.tabKey }) {
                peerReviewView(review, hosts: hosts, openings: client.reviewOpenings, client: client)
            } else {
                Color.clear
            }
        } else if let merge = client.openedMergeConflict, let hosts = client.hosts {
            NativePeerMergeConflictView(
                relativePath: merge.path,
                source: hosts.mergeConflictSource(merge.path, in: merge.worktree, serverId: merge.serverId),
                explainer: state.makeMergeConflictExplainer(),
                codeFontFamily: state.config.code.fontFamily,
                codeFontSize: CGFloat(state.config.code.fontSize),
                onOpenFile: { client.openDocumentTab(.file(path: merge.path)) },
                onResolved: { client.reloadWorkspace() },
                // A resolve that answers after another file opened must not close that one.
                onClose: { if client.openedMergeConflict == merge { client.closeMergeConflict() } }
            )
            .id("\(merge.serverId)/\(merge.worktree.snapshot.worktree.id)/\(merge.path)")
        } else if let editor = client.openedCommitEditor, let hosts = client.hosts {
            let worktree = editor.worktree.snapshot.worktree
            CommitEditorTabView(
                worktreePath: worktree.path,
                worktreeId: worktree.id,
                // The host computes the comparison ref, so `baseRef` goes unused.
                tabState: CommitEditorTabState(
                    worktreeId: worktree.id, baseRef: "", originalSha: editor.sha, currentSha: editor.sha,
                    title: String(editor.sha.prefix(7))
                ),
                executionTarget: .local,
                appState: state,
                source: .peer(editor, hosts: hosts) { [client] result in
                    // Closed or moved to another commit while the edit ran.
                    guard client.openedCommitEditor == editor else { return }
                    var edited = editor
                    edited.sha = result.currentSha
                    client.openCommitEditor(edited)
                    client.reloadWorkspace()
                },
                onClose: { client.closeCommitEditor() }
            )
            // An edit moves it to the rewritten commit: a fresh editor reads it.
            .id("\(editor.serverId)/\(worktree.id)/\(editor.sha)")
        } else if let history = client.openedFileHistory {
            NativePeerFileHistoryView(
                history: history,
                document: client.workspace.document,
                content: client.workspace.documentContent,
                codeFontFamily: state.config.code.fontFamily,
                codeFontSize: CGFloat(state.config.code.fontSize),
                onSelect: { client.selectFileHistoryEntry($0) },
                onRetry: { client.loadFileHistory() },
                onClose: { client.closeFileHistoryTab() }
            )
        } else if let commit = client.openedCommit {
            NativePeerCommitView(
                commit: commit,
                listed: Self.peerListedCommit(commit.sha, in: client.workspace.changes),
                files: client.workspace.commitFiles[commit.sha] ?? .loading,
                document: client.workspace.document,
                content: client.workspace.documentContent,
                codeFontFamily: state.config.code.fontFamily,
                codeFontSize: CGFloat(state.config.code.fontSize),
                loadDetails: peerCommitDetailsLoader(commit.sha, client: client),
                onSelectFile: { client.selectCommitFile($0) },
                onRetry: { client.loadCommitFiles(sha: commit.sha) }
            )
            .id(commit.sha)
        } else if let preview = client.openedWebPreview {
            WebPreviewTabView(
                state: state,
                tab: WebPreviewTabState(ownerKey: preview.browser.ownerKey, url: preview.url, remoteHost: preview.browser.remoteHost),
                browser: preview.browser,
                onClose: { client.closeWebPreview() }
            )
            // A new forward gets a new browser, which the view's state must take.
            .id(ObjectIdentifier(preview.browser))
        } else if let file = client.openedHostFile {
            NativePeerHostFileView(file: file, client: client, state: state)
                .id(file)
        } else if client.canReadWorkspace, let document = client.workspace.document {
            // A session's document, or one of a selected idle worktree read
            // over its host's channel.
            NativePeerDocumentView(
                document: document,
                content: client.workspace.documentContent,
                codeFontFamily: state.config.code.fontFamily,
                codeFontSize: CGFloat(state.config.code.fontSize),
                readOnlyNote: client.hostFileReadOnlyNote,
                applyHunk: peerHunkApplier(document, client: client),
                // Its tab closes it, as a local diff tab's does.
                onClose: nil,
                sharedLayoutMode: DiffPreferenceBindings(
                    appState: state, wrapLines: .constant(false), showWhitespace: .constant(false)
                ).layoutMode,
                onOpenFile: Self.peerOpensFile(from: document).map { path in { client.openDocumentTab(.file(path: path)) } }
            )
            .id(document)
        } else if client.selectedSessionId != nil {
            NativePeerSessionView(
                client: client,
                typography: ACPChatTypography(
                    fontFamily: state.config.agents.chatFontFamily,
                    fontSize: state.config.agents.chatFontSize,
                    density: state.config.density
                ),
                collapsesFinishedToolCalls: state.config.harness.acpCollapseFinishedToolCalls,
                sendOnEnter: state.config.harness.acpSendOnEnter,
                dictationPreferences: state.config.harness.dictationPreferences,
                onChangeDictationPreferences: { [state] preferences in
                    state.config.harness.dictationPreferences = preferences
                    state.saveConfig()
                },
                peerIconNamed: { [state] in state.peerIcon(named: $0) }
            )
            .id(client.selectedSessionId)
        } else if let consoles = client.consoles, let viewer = consoles.viewer {
            NativePeerConsoleView(
                viewer: viewer,
                baseFontSize: Float(state.config.terminal.fontSize),
                onReconnect: { consoles.reconnect() }
            )
            .id(viewer.attachmentId)
        } else if let selection = client.selectedWorktree {
            let actions = peerEmptyTabActions(client, selection: selection)
            if let peerName = client.activePeer?.name, !actions.isEmpty {
                EmptyTabView(subtitle: "Start working in this worktree on \(peerName).", actions: actions)
            } else {
                EmptyTabView(subtitle: "This peer can't start sessions right now.", actions: [])
            }
        } else if let peer = client.activePeer {
            // A peer's page with nothing open: it is offline, or has no
            // worktree to restore.
            EmptyTabView(
                subtitle: !peer.state.carriesSessions
                    ? peer.state.unavailableDetail(peerName: peer.name)
                    : peer.repos(ordering: .manual).isEmpty
                        ? "\(peer.name) has no projects yet."
                        : "Pick a worktree on \(peer.name) in the sidebar.",
                actions: peer.state.carriesSessions ? [] : [EmptyTabAction(
                    icon: "gear",
                    title: "Edit \(peer.name)…",
                    subtitle: "Check how this Mac reaches it",
                    action: {
                        state.requestPairedMacSettings(serverId: peer.serverId)
                        openSettingsWindow()
                    }
                )]
            )
        }
    }

    @ViewBuilder
    private func worktreeCenterContent(
        effectiveRightPaneVisible: Bool,
        hasRightPaneRail: Bool,
        rightPaneStartupSuppressed: Bool
    ) -> some View {
        let resolver = CenterSelectionStateResolver(
            selectedWorktreeId: state.selectedWorktreeId,
            projects: state.navigationProjects,
            projectsManager: state.projectsManager,
            allowedWorktreeIDs: state.checkoutScopedWorktreeIDs,
            checkoutFocusedWorktreeScope: state.checkoutFocusedWorktreeScope,
            isRefreshingProjectTopologies: state.isRefreshingProjectTopologies
        )
        let center = resolver.resolve()
        Group {
            if state.isPreviewingForestScenes {
                ForestScenesPreview { state.isPreviewingForestScenes = false }
            } else {
                switch center {
                case .worktree(let wt):
                    CenterPaneView(
                        state: state,
                        worktree: wt,
                        sharedSessionOwner: state.selectedWorkspaceCheckout.map { SessionOwnerID.workspaceCheckout($0.id, $0.executionLocation) },
                        allowsPaneFocus: !state.isKeyboardOverlayOpen,
                        effectiveRightPaneVisible: effectiveRightPaneVisible,
                        hasRightPaneRail: hasRightPaneRail,
                        rightPaneStartupSuppressed: rightPaneStartupSuppressed
                    )
                case .deleting(let wt):
                    DeletingWorktreeView(worktree: wt)
                case .deleteFailed(let wt, let message):
                    DeleteFailedWorktreeView(
                        worktree: wt,
                        message: message,
                        allowsRemovalActions: state.projects.first(where: { $0.id == wt.projectId })
                            .map { !state.projectsManager.isMain(wt, in: $0) } ?? false,
                        onRetry: { state.deleteWorktree(wt) },
                        onArchive: { state.archiveWorktree(wt) },
                        onCopyError: {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(message, forType: .string)
                        }
                    )
                case .creating(let wt):
                    CreatingWorktreeView(worktree: wt)
                        .transition(.takeOff)
                case .loadingProject:
                    LoadingProjectView()
                        .transition(.takeOff)
                case .empty:
                    if let workspace = state.workspaceNavigationState.selectedWorkspace(
                        in: state.workspacesManager.workspaces
                    ) {
                        WorkspaceOverviewView(
                            workspace: workspace,
                            projects: state.projects,
                            icon: { state.effectiveIcon(for: $0) },
                            onNewCheckout: { creatingWorkspaceCheckout = workspace },
                            onEdit: { editingWorkspace = workspace }
                        )
                    } else if let checkout = state.selectedWorkspaceCheckout,
                       let fallback = state.sharedSessionFallbackWorktreeForSelectedWorkspaceCheckout() {
                        CenterPaneView(
                            state: state,
                            worktree: fallback,
                            sharedSessionOwner: SessionOwnerID.workspaceCheckout(checkout.id, checkout.executionLocation),
                            allowsPaneFocus: !state.isKeyboardOverlayOpen,
                            effectiveRightPaneVisible: effectiveRightPaneVisible,
                            hasRightPaneRail: hasRightPaneRail,
                            rightPaneStartupSuppressed: rightPaneStartupSuppressed
                        )
                    } else {
                        EmptyTabView(
                            onNewTerminal: {},
                            onNewAgentInChat: {},
                            onNewAgentInTerminal: {},
                            newTerminalShortcut: nil,
                            newAgentInChatShortcut: nil,
                            newAgentInTerminalShortcut: nil
                        )
                    }
                }
            }
        }
        .animation(.takeOff, value: center.isLoading)
    }

    private func selectedWorktree() -> Worktree? {
        let resolver = RightPaneSelectionStateResolver(
            selectedWorktreeId: state.selectedWorktreeId,
            projects: state.navigationProjects,
            projectsManager: state.projectsManager,
            allowedWorktreeIDs: state.checkoutScopedWorktreeIDs,
            checkoutFocusedWorktreeScope: state.checkoutFocusedWorktreeScope
        )
        if case .active(let wt) = resolver.resolve() { return wt }
        return nil
    }

    private func selectedWorkspaceSessionOwner() -> SessionOwnerID? {
        state.selectedWorkspaceCheckout.map {
            SessionOwnerID.workspaceCheckout($0.id, $0.executionLocation)
        }
    }

    private func openOrFocusDiff(worktree: Worktree, path: String, staged: Bool, originalPath: String?) {
        if ImageFileType.isSupported(relativePath: path) {
            state.openFile(relativePath: path, worktreeId: worktree.id)
            return
        }

        state.openDiffTab(
            forFileInWorktree: worktree,
            relativePath: path,
            staged: staged,
            originalPath: originalPath,
            compareWithHEAD: false
        )
    }

    private func openOrFocusEditor(worktree: Worktree, path: String) {
        state.openFile(relativePath: path, worktreeId: worktree.id)
    }

    private func openOrFocusCommit(worktree: Worktree, commit: CommitInfo) {
        let existing = state.tabs.tabs(forWorktree: worktree.id).first { tab in
            if case .commit(let s) = tab { return s.fixedSHA == commit.sha } else { return false }
        }
        if let existing {
            state.activateWorktreeCenterTab(worktreeId: worktree.id, tabId: existing.id)
        } else {
            let title = "\(commit.shortSha) \(commit.subject)"
            let tab = state.tabs.appendCommit(worktreeId: worktree.id, sha: commit.sha, title: title)
            state.activateWorktreeCenterTab(worktreeId: worktree.id, tabId: tab.id)
        }
    }

    private func openOrFocusCommitEditor(worktree: Worktree, commit: CommitInfo, baseRef: String) {
        if let existing = state.tabs.commitEditorTab(worktreeId: worktree.id, currentSha: commit.sha) {
            state.activateWorktreeCenterTab(worktreeId: worktree.id, tabId: existing.id)
            return
        }

        let title = "\(commit.shortSha) \(commit.conventionalTag.map { "\($0): \(commit.subject)" } ?? commit.subject)"
        let tab = state.tabs.openCommitEditor(
            worktreeId: worktree.id,
            baseRef: baseRef,
            originalSha: commit.sha,
            currentSha: commit.sha,
            title: title
        )
        state.activateWorktreeCenterTab(worktreeId: worktree.id, tabId: tab.id)
    }

    static func commitReviewSessionTarget(worktree: Worktree, commit: CommitInfo) -> ReviewSessionTarget {
        CommitTabView.reviewSessionTarget(
            worktreeID: worktree.id,
            repositoryPath: worktree.path,
            sha: commit.sha,
            title: commit.subject
        )
    }

    @MainActor
    private func openReviewScope(_ option: ChangesReviewScopeOption, worktree: Worktree) {
        Task { @MainActor in
            do {
                let target = try await option.target(worktree: worktree)
                // A scope's content moves while its session stays the same
                // (the working tree, a request's pushes), so a reopened tab
                // reloads instead of showing the diff from when it opened.
                openOrFocusReviewSession(worktree: worktree, target: target, reloadIfOpen: true)
            } catch {
                reviewSessionLaunchError = ReviewSessionLaunchError(message: error.localizedDescription)
            }
        }
    }

    @MainActor
    private func openOrFocusReviewSession(worktree: Worktree, target: ReviewSessionTarget, reloadIfOpen: Bool = false) {
        let store = ReviewSessionStore()
        ReviewSessionLauncher.openOrFocus(
            target: target,
            findActive: { try store.findActive(targetID: $0) },
            save: { try store.save($0) },
            open: { record in
                reviewSessionLaunchError = nil
                let wasOpen = state.tabs.tabs(forWorktree: worktree.id).contains { tab in
                    if case .reviewSession(let open) = tab { open.sessionID == record.id } else { false }
                }
                let tab = state.tabs.openOrFocusReviewSession(worktreeId: worktree.id, record: record)
                state.activateWorktreeCenterTab(worktreeId: worktree.id, tabId: tab.id)
                if reloadIfOpen, wasOpen {
                    state.reloadReviewSession(sessionID: record.id)
                }
            },
            onFailure: { error in
                reviewSessionLaunchError = ReviewSessionLaunchError(
                    message: error.localizedDescription
                )
            }
        )
    }
}

private struct WorkspaceOverviewView: View {
    let workspace: Workspace
    let projects: [ProjectConfig]
    /// Resolves each member's icon, which may come from the repo's `.alas/`
    /// directory when the project has no explicit icon.
    let icon: (ProjectConfig) -> ProjectIcon
    let onNewCheckout: () -> Void
    let onEdit: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 8) {
                WorkspaceRepositoryPile(
                    workspace: workspace,
                    projects: projects,
                    icon: icon,
                    size: .overview
                )
                    .padding(.bottom, scale.space[1])
                Text(workspace.name)
                    .font(.system(size: 20, weight: .semibold)) // design-literal: workspace overview hero title
                    .foregroundColor(theme.color("fg"))
                Text("\(workspace.members.count) \(workspace.members.count == 1 ? "repository" : "repositories") on \(workspace.executionLocation.sshHost ?? "This Mac")")
                    .font(scale.meta.font)
                    .foregroundColor(theme.color("fg-dim"))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(workspace.members) { member in
                        HStack(spacing: 8) {
                            if let project = projects.first(where: { $0.id == member.projectID }) {
                                ProjectIconView(icon: icon(project), fallbackName: project.name, size: .sidebar)
                            } else {
                                Icon(name: "folder", size: 14)
                            }
                            Text(member.fallbackProjectName)
                                .font(scale.meta.font(weight: .medium))
                                .foregroundColor(theme.color("fg-muted"))
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
            .frame(width: 280)
            HStack(spacing: 8) {
                AlasButton(title: "New checkout", icon: "plus", style: .primary, action: onNewCheckout)
                AlasButton(title: "Edit workspace", icon: "gear", action: onEdit)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.color("bg-1"))
    }
}

private struct RootPresentationHandlers: ViewModifier {
    @Bindable var state: AppState
    @Binding var newProjectPresentation: NewProjectPresentation?
    @Binding var editingProject: ProjectConfig?
    @Binding var removingProject: ProjectConfig?
    @Binding var newWorktreePresentation: NewWorktreePresentation?

    func body(content: Content) -> some View {
        content
            .modifier(RootProjectPresentationHandlers(
                state: state,
                newProjectPresentation: $newProjectPresentation,
                editingProject: $editingProject,
                removingProject: $removingProject
            ))
            .modifier(RootWorktreePresentationHandlers(
                state: state,
                newWorktreePresentation: $newWorktreePresentation
            ))
            .modifier(RootRunScriptPresentationHandlers(state: state))
            .modifier(RootReviewMergePresentationHandlers(state: state))
            .modifier(RootGGPresentationHandlers(state: state))
            .modifier(RootUpdatePresentationHandlers(state: state))
            .modifier(RootRepoHookApprovalPresentationHandler(state: state))
    }
}

private struct RootRepoHookApprovalPresentationHandler: ViewModifier {
    @Bindable var state: AppState

    func body(content: Content) -> some View {
        @Bindable var queue = state.repoHookApprovalQueue
        content.sheet(item: $queue.activeRuntimeRequest) { request in
            RepoHookApprovalSheet(request: request, queue: queue)
        }
    }
}

private struct RootProjectPresentationHandlers: ViewModifier {
    @Bindable var state: AppState
    @Binding var newProjectPresentation: NewProjectPresentation?
    @Binding var editingProject: ProjectConfig?
    @Binding var removingProject: ProjectConfig?

    func body(content: Content) -> some View {
        content
            .sheet(item: $newProjectPresentation) { presentation in
                NewProjectDialog(
                    state: state,
                    presented: Binding(
                        get: { newProjectPresentation != nil },
                        set: { if !$0 { newProjectPresentation = nil } }
                    ),
                    kind: presentation.kind
                )
            }
            .sheet(item: $editingProject) { project in
                EditProjectDialog(
                    state: state,
                    presented: Binding(
                        get: { editingProject != nil },
                        set: { if !$0 { editingProject = nil } }
                    ),
                    project: project
                )
            }
            .alert(
                "Remove \u{201C}\(removingProject?.name ?? "")\u{201D}?",
                isPresented: Binding(
                    get: { removingProject != nil },
                    set: { if !$0 { removingProject = nil } }
                ),
                presenting: removingProject,
                actions: { project in
                    Button("Remove", role: .destructive) {
                        state.removeProject(id: project.id)
                        removingProject = nil
                    }
                    Button("Cancel", role: .cancel) {
                        removingProject = nil
                    }
                },
                message: { _ in
                    Text("Alas will stop tracking this project and its worktrees. No files will be deleted from disk. If any editor tabs have unsaved changes, you'll be asked to save or discard them.")
                }
            )
    }
}

private struct RootWorktreePresentationHandlers: ViewModifier {
    @Bindable var state: AppState
    @Binding var newWorktreePresentation: NewWorktreePresentation?

    func body(content: Content) -> some View {
        content
            .sheet(item: $newWorktreePresentation) { presentation in
                NewWorktreeDialog(
                    state: state,
                    presented: Binding(
                        get: { newWorktreePresentation != nil },
                        set: { if !$0 { newWorktreePresentation = nil } }
                    ),
                    presetProjectId: presentation.projectId
                )
            }
            .sheet(item: $state.worktreeCleanupPresentation) { presentation in
                WorktreeCleanupSheetHost(
                    state: state,
                    projectId: presentation.projectId,
                    onClose: { state.worktreeCleanupPresentation = nil }
                )
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
    }
}

private struct RootRunScriptPresentationHandlers: ViewModifier {
    @Bindable var state: AppState

    func body(content: Content) -> some View {
        content
            .sheet(item: $state.pendingRunScriptCreation) { presentation in
                NewRunScriptDialog(
                    state: state,
                    presentation: presentation
                )
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
            .alert(
                "'\(state.pendingForceDeleteWorktree?.branch ?? "")' \(AppState.forceDeleteAlertTitleSuffix)",
                isPresented: Binding(
                    get: { state.pendingForceDeleteWorktree != nil },
                    set: { if !$0 { state.cancelForceDeletePendingWorktree() } }
                ),
                actions: {
                    Button("Force Delete", role: .destructive) {
                        state.confirmForceDeletePendingWorktree()
                    }
                    Button("Cancel", role: .cancel) {
                        state.cancelForceDeletePendingWorktree()
                    }
                },
                message: {
                    Text(AppState.forceDeleteAlertMessage)
                }
            )
    }
}

private struct RootReviewMergePresentationHandlers: ViewModifier {
    @Bindable var state: AppState

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Merge review request?",
                isPresented: Binding(
                    get: { state.rightPaneStore.stateWithPendingMerge() != nil },
                    set: { if !$0 { state.rightPaneStore.stateWithPendingMerge()?.cancelMerge() } }
                ),
                titleVisibility: .visible,
                presenting: state.rightPaneStore.stateWithPendingMerge()?.pendingMerge
            ) { snapshot in
                Button("Merge", role: .destructive) {
                    state.rightPaneStore.stateWithPendingMerge()?.performMerge()
                }
                Button("Cancel", role: .cancel) {
                    state.rightPaneStore.stateWithPendingMerge()?.cancelMerge()
                }
            } message: { snapshot in
                Text(RightPaneState.mergeConfirmationMessage(for: snapshot.reviewRequest))
            }
            .alert(
                "Merge failed",
                isPresented: Binding(
                    get: { state.rightPaneStore.stateReportingMergeError() != nil },
                    set: { if !$0 { state.rightPaneStore.stateReportingMergeError()?.clearMergeError() } }
                ),
                presenting: state.rightPaneStore.stateReportingMergeError()?.mergeError
            ) { _ in
                Button("OK", role: .cancel) {
                    state.rightPaneStore.stateReportingMergeError()?.clearMergeError()
                }
            } message: { message in
                Text(message)
            }
            .alert(
                "Added to merge queue",
                isPresented: Binding(
                    get: { state.rightPaneStore.stateReportingMergeQueuedMessage() != nil },
                    set: { if !$0 { state.rightPaneStore.stateReportingMergeQueuedMessage()?.clearMergeQueuedMessage() } }
                ),
                presenting: state.rightPaneStore.stateReportingMergeQueuedMessage()?.mergeQueuedMessage
            ) { _ in
                Button("OK", role: .cancel) {
                    state.rightPaneStore.stateReportingMergeQueuedMessage()?.clearMergeQueuedMessage()
                }
            } message: { message in
                Text(message)
            }
    }
}

private struct RootUpdatePresentationHandlers: ViewModifier {
    @Bindable var state: AppState
    /// AppKit refuses to quit while a window has a sheet attached (it beeps
    /// instead), so Relaunch closes the progress sheet and relaunches once
    /// it is gone.
    @State private var relaunchAfterProgressDismiss = false

    func body(content: Content) -> some View {
        content
            .task(id: state.config.general.autoUpdate) {
                await state.updates.monitorAutomatically()
            }
            .sheet(item: Binding(
                get: { state.updates.presentedUpdate },
                set: { state.updates.presentedUpdate = $0 }
            ), onDismiss: {
                guard state.pendingSelfUpdate else { return }
                state.pendingSelfUpdate = false
                state.presentUpdateProgress = true
                Task { await state.runSelfUpdate() }
            }) { info in
                UpdateAvailableSheet(
                    info: info,
                    source: state.updates.track == .nightly ? .direct : state.updates.source,
                    onDismiss: { state.updates.presentedUpdate = nil },
                    onRunUpdate: {
                        state.pendingSelfUpdate = true
                        state.updates.presentedUpdate = nil
                    }
                )
                .environment(\.theme, state.themeStore.current)
                .environment(\.designScale, .resolved(for: state.config.density))
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
            .sheet(isPresented: $state.presentUpdateProgress, onDismiss: {
                guard relaunchAfterProgressDismiss else { return }
                relaunchAfterProgressDismiss = false
                AppRelaunch.relaunch()
            }) {
                UpdateProgressSheet(
                    updater: state.selfUpdater,
                    update: state.updates.availableUpdate,
                    isInstalled: state.updates.isReadyToRelaunch,
                    onRetry: {
                        state.selfUpdater.reset()
                        Task { await state.runSelfUpdate() }
                    },
                    onRelaunch: {
                        relaunchAfterProgressDismiss = true
                        state.presentUpdateProgress = false
                    },
                    onDone: {
                        state.selfUpdater.reset()
                        state.presentUpdateProgress = false
                    }
                )
                .environment(\.theme, state.themeStore.current)
                .environment(\.designScale, .resolved(for: state.config.density))
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
    }
}

/// Bottom-right "What's new" card. An overlay rather than a sheet so it never
/// takes focus from the workspace; held back while an update sheet is up.
private struct WhatsNewCardHost: View {
    @Bindable var state: AppState

    var body: some View {
        if let entry = state.whatsNew.presented,
           state.updates.presentedUpdate == nil,
           !state.presentUpdateProgress {
            WhatsNewCard(
                entry: entry,
                mediaURL: state.whatsNew.catalog.mediaURL(for: entry),
                onAction: { action in
                    state.whatsNew.dismiss()
                    switch action {
                    case .openPluginSettings:
                        NotificationCenter.default.post(name: .alasOpenSettings, object: SettingsSection.plugins)
                    case .openComputerUseSettings:
                        NotificationCenter.default.post(name: .alasOpenSettings, object: SettingsSection.computerUse)
                    }
                },
                onReleaseNotes: {
                    state.whatsNew.dismiss()
                    NSWorkspace.shared.open(entry.releaseNotesURL)
                },
                onDismiss: { state.whatsNew.dismiss() }
            )
            .environment(\.theme, state.themeStore.current)
        }
    }
}

private struct RootGGPresentationHandlers: ViewModifier {
    @Bindable var state: AppState

    func body(content: Content) -> some View {
        content
            .modifier(RootGGConfirmationHandlers(state: state))
            .modifier(RootGGSheetHandlers(state: state))
    }
}

private struct RootGGConfirmationHandlers: ViewModifier {
    @Bindable var state: AppState

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Land stack?",
                isPresented: Binding(
                    get: { state.rightPaneStore.stateWithPendingGGLand() != nil },
                    set: { if !$0 { state.rightPaneStore.stateWithPendingGGLand()?.cancelGGLand() } }
                ),
                titleVisibility: .visible,
                presenting: state.rightPaneStore.stateWithPendingGGLand()?.pendingGGLand
            ) { _ in
                Button("Land", role: .destructive) {
                    state.rightPaneStore.stateWithPendingGGLand()?.performGGLand(appState: state)
                }
                Button("Cancel", role: .cancel) {
                    state.rightPaneStore.stateWithPendingGGLand()?.cancelGGLand()
                }
            } message: { _ in
                Text(state.rightPaneStore.stateWithPendingGGLand()?.pendingGGLandConfirmationMessage ?? "")
            }
            .confirmationDialog(
                "Drop commit?",
                isPresented: Binding(
                    get: { state.rightPaneStore.stateWithPendingGGDrop() != nil },
                    set: { if !$0 { state.rightPaneStore.stateWithPendingGGDrop()?.cancelGGDrop() } }
                ),
                titleVisibility: .visible
            ) {
                Button("Drop Commit", role: .destructive) {
                    state.rightPaneStore.stateWithPendingGGDrop()?.performGGDrop()
                }
                Button("Cancel", role: .cancel) {
                    state.rightPaneStore.stateWithPendingGGDrop()?.cancelGGDrop()
                }
            } message: {
                Text(state.rightPaneStore.stateWithPendingGGDrop()?.pendingGGDrop?.message ?? "")
            }
            .confirmationDialog(
                "Clean all merged stacks?",
                isPresented: Binding(
                    get: { state.rightPaneStore.stateWithPendingGGCleanAll() != nil },
                    set: { if !$0 { state.rightPaneStore.stateWithPendingGGCleanAll()?.cancelGGCleanAll() } }
                ),
                titleVisibility: .visible
            ) {
                Button("Clean all merged stacks", role: .destructive) {
                    state.rightPaneStore.stateWithPendingGGCleanAll()?.performGGCleanAll()
                }
                Button("Cancel", role: .cancel) {
                    state.rightPaneStore.stateWithPendingGGCleanAll()?.cancelGGCleanAll()
                }
            } message: {
                Text("Remove every merged gg stack and associated worktree in this repository.")
            }
    }
}

private struct RootGGSheetHandlers: ViewModifier {
    @Bindable var state: AppState

    func body(content: Content) -> some View {
        content
            .sheet(
                item: Binding(
                    get: { state.rightPaneStore.stateWithPendingGGUnstack()?.pendingGGUnstack },
                    set: { if $0 == nil { state.rightPaneStore.stateWithPendingGGUnstack()?.cancelGGUnstack() } }
                )
            ) { model in
                GGUnstackSheet(model: model) { editedModel in
                    guard let owner = state.rightPaneStore.stateWithPendingGGUnstack() else {
                        throw GGMutationError.staleConfirmation
                    }
                    return try await owner.submitGGUnstack(editedModel)
                }
                .environment(\.theme, state.themeStore.current)
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
            .sheet(
                item: Binding(
                    get: { state.rightPaneStore.stateWithPendingGGReorder()?.pendingGGReorder },
                    set: { if $0 == nil { state.rightPaneStore.stateWithPendingGGReorder()?.cancelGGReorder() } }
                )
            ) { presentation in
                GGReorderSheet(
                    presentation: presentation,
                    onApply: { model in
                        guard let owner = state.rightPaneStore.stateWithPendingGGReorder() else {
                            throw GGMutationError.staleConfirmation
                        }
                        try await owner.submitGGReorder(model)
                    },
                    onCancel: {
                        state.rightPaneStore.stateWithPendingGGReorder()?.cancelGGReorder()
                    }
                )
                .environment(\.theme, state.themeStore.current)
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
            .sheet(
                item: Binding(
                    get: { state.rightPaneStore.stateWithPendingGGRestack()?.pendingGGRestack },
                    set: { if $0 == nil { state.rightPaneStore.stateWithPendingGGRestack()?.cancelGGRestack() } }
                )
            ) { presentation in
                GGRestackSheet(
                    presentation: presentation,
                    onApply: {
                        guard let currentOwner = state.rightPaneStore.stateWithPendingGGRestack() else {
                            throw GGMutationError.staleConfirmation
                        }
                        try await currentOwner.submitGGRestack()
                    },
                    onCancel: {
                        state.rightPaneStore.stateWithPendingGGRestack()?.cancelGGRestack()
                    }
                )
                .environment(\.theme, state.themeStore.current)
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
            .sheet(
                item: Binding(
                    get: { state.pendingFollowStackEntry },
                    set: { if $0 == nil { state.cancelFollowStackEntry() } }
                )
            ) { presentation in
                GGFollowEntrySheet(
                    presentation: presentation,
                    onFollow: { state.confirmFollowStackEntry(ggID: $0) },
                    onCancel: { state.cancelFollowStackEntry() }
                )
                .environment(\.theme, state.themeStore.current)
                .modifier(RepoHookApprovalPresentationHandler(approvalQueue: state.repoHookApprovalQueue))
            }
    }
}

private struct RootCommandHandlers: ViewModifier {
    @Bindable var state: AppState
    @Binding var newWorktreePresentation: NewWorktreePresentation?
    @Binding var newProjectPresentation: NewProjectPresentation?
    let selectedWorktree: () -> Worktree?
    let openSettings: () -> Void

    func body(content: Content) -> some View {
        content
            .modifier(RootBaseHandlers(
                state: state,
                newWorktreePresentation: $newWorktreePresentation,
                newProjectPresentation: $newProjectPresentation,
                selectedWorktree: selectedWorktree,
                openSettings: openSettings
            ))
            .modifier(RootPaneHandlers(
                state: state,
                selectedWorktree: selectedWorktree
            ))
    }
}

private struct RootBaseHandlers: ViewModifier {
    @Bindable var state: AppState
    @Binding var newWorktreePresentation: NewWorktreePresentation?
    @Binding var newProjectPresentation: NewProjectPresentation?
    let selectedWorktree: () -> Worktree?
    let openSettings: () -> Void

    func body(content: Content) -> some View {
        let aSidebar = content
            .onReceive(NotificationCenter.default.publisher(for: .alasToggleSidebar)) { _ in
                state.toggleSidebarVisibility()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
                state.didExitFullScreen()
            }
        let aRightPane = aSidebar
            .onReceive(NotificationCenter.default.publisher(for: .alasToggleRightPane)) { _ in
                state.toggleRightPaneVisibility()
            }
        let a = aRightPane
        let b = a
            .onReceive(NotificationCenter.default.publisher(for: .alasCreateProject)) { _ in
                newProjectPresentation = NewProjectPresentation(kind: .git)
            }
        let c = b
            .onReceive(NotificationCenter.default.publisher(for: .alasNewWorktree)) { notification in
                // The menu command names no project: on a covering peer
                // worktree it starts a session in a new worktree on its host.
                if notification.object == nil, let client = state.nativePeerSessions, client.coversCenterPane {
                    client.beginNewWorktreeSession()
                    return
                }
                newWorktreePresentation = NewWorktreePresentation(projectId: notification.object as? String)
            }
        let d = c
            .onReceive(NotificationCenter.default.publisher(for: .alasFocusMainWorktree)) { _ in
                state.focusMainWorktreeForCurrentProject()
            }
        let e = d
            .onReceive(NotificationCenter.default.publisher(for: .alasNewTerminalTab)) { _ in
                // A peer worktree covers the hidden local selection: open
                // the shell on its host, as the peer sidebar's New Terminal does.
                if let client = state.nativePeerSessions, client.coversCenterPane {
                    if let serverId = client.selectedWorktree?.serverId,
                       let worktreeId = client.selectedWorktreeGroup?.peerWorktreeId {
                        client.consoles?.openTerminal(serverId: serverId, worktreeId: worktreeId)
                    }
                } else if let checkout = state.selectedWorkspaceCheckout {
                    Task { @MainActor in
                        _ = try? await state.openWorkspaceCheckoutTerminalTab(checkout)
                    }
                } else if let wt = selectedWorktree() {
                    Task { @MainActor in
                        _ = try? await state.openTerminalTabPreparingRemoteZmxIfNeeded(for: wt)
                    }
                }
            }
        let f = e
            .onReceive(NotificationCenter.default.publisher(for: .alasCloseTab)) { _ in
                // A peer worktree covers the center pane while the local
                // selection stays set underneath; never close a hidden tab.
                if let client = state.nativePeerSessions, client.coversCenterPane {
                    // A document tab on screen closes before the session under it.
                    if let tab = client.activeLocalTab {
                        client.closeLocalTab(tab)
                        return
                    }
                    switch client.selectedTab {
                    case .session(let id):
                        state.requestClosePeerSessionTab(id)
                    case .console(let id):
                        if let serverId = client.selectedWorktree?.serverId,
                           let peer = client.snapshot.groups.first(where: { $0.serverId == serverId }) {
                            state.requestTerminatePeerConsole(serverId: serverId, consoleId: id, peerName: peer.name)
                        }
                    case nil:
                        break
                    }
                    return
                }
                let closingWorktree = selectedWorktree()
                state.handleCloseCenterShortcut(
                    worktreeId: closingWorktree?.id,
                    projectId: closingWorktree?.projectId,
                    sharedSessionOwner: selectedWorkspaceSessionOwner()
                )
            }
        let fReopenClosedTab = f
            .onReceive(NotificationCenter.default.publisher(for: .alasReopenClosedTab)) { _ in
                // The history is the local worktrees': it would reopen under the peer.
                guard !state.peerCoversCenterPane else { return }
                Task { @MainActor in
                    await state.reopenLastClosedTab()
                }
            }
        let gAdjacent = fReopenClosedTab
            .onReceive(NotificationCenter.default.publisher(for: .alasActivateAdjacentTab)) { notification in
                guard let direction = notification.object as? CenterTabNavigationDirection else { return }
                // A peer worktree covers the hidden local selection: step
                // through its tabs rather than the local ones underneath.
                if let client = state.nativePeerSessions, client.coversCenterPane {
                    client.selectAdjacentTab(direction)
                    return
                }
                state.activateAdjacentCenterTab(
                    direction,
                    worktreeId: selectedWorktree()?.id,
                    sharedSessionOwner: selectedWorkspaceSessionOwner()
                )
            }
        let g = gAdjacent
            .onReceive(NotificationCenter.default.publisher(for: .alasActivateTabByNumber)) { notification in
                guard let number = notification.object as? Int else { return }
                if let client = state.nativePeerSessions, client.coversCenterPane {
                    client.selectTab(number: number)
                    return
                }
                state.activateCenterTabNumber(
                    number,
                    worktreeId: selectedWorktree()?.id,
                    sharedSessionOwner: selectedWorkspaceSessionOwner()
                )
            }
        let h = g
            .onReceive(NotificationCenter.default.publisher(for: .alasSaveActiveTab)) { _ in
                if state.hasOpenPeerHostFile {
                    state.nativePeerSessions?.saveOpenedHostFile()
                } else if !state.peerCoversCenterPane, let wt = selectedWorktree() {
                    state.saveActiveTab(worktreeId: wt.id)
                }
            }
        let i = h
            .onReceive(NotificationCenter.default.publisher(for: .alasSaveActiveTabAs)) { _ in
                if state.hasActiveEditorTab, let wt = selectedWorktree() {
                    state.saveActiveTabAs(worktreeId: wt.id)
                }
            }
        let j = i
            .onReceive(NotificationCenter.default.publisher(for: .alasSaveAllTabs)) { _ in
                state.saveAllTabs()
            }
        let k = j
            .onReceive(NotificationCenter.default.publisher(for: .alasRevertActiveTab)) { _ in
                if state.hasOpenPeerHostFile {
                    state.nativePeerSessions?.revertOpenedHostFile()
                } else if !state.peerCoversCenterPane, let wt = selectedWorktree() {
                    state.revertActiveTab(worktreeId: wt.id)
                }
            }
        let l = k
            .onReceive(NotificationCenter.default.publisher(for: .alasNewFile)) { _ in
                if state.peerCoversCenterPane {
                    state.newPeerHostFile()
                } else if let wt = selectedWorktree() {
                    state.newFile(in: wt.id)
                }
            }
        let m = l
            .onReceive(NotificationCenter.default.publisher(for: .alasRenameActiveFile)) { _ in
                if state.canRenamePeerHostFile {
                    state.renamePeerHostFile()
                } else if state.hasActiveEditorTab, let wt = selectedWorktree() {
                    state.renameActiveFile(worktreeId: wt.id)
                }
            }
        let n = m
            .onReceive(NotificationCenter.default.publisher(for: .alasOpenSettings)) { notification in
                if let section = notification.object as? SettingsSection {
                    state.pendingSettingsSection = section
                }
                openSettings()
            }
        let o = n
            .onReceive(NotificationCenter.default.publisher(for: .alasOpenSearch)) { _ in
                // Close the repo selector so the two overlays never overlap;
                // RepoSelectorDialog is mounted after FileSearchDialog and
                // would otherwise keep capturing keys.
                state.openSearchOverlay()
            }
        let p = o
            .onReceive(NotificationCenter.default.publisher(for: .alasOpenRepoSelector)) { _ in
                // Toggle: closing if already open, opening (and closing the
                // file searcher) if not. We also call `search.close()` so an
                // in-flight content search task is cancelled rather than
                // continuing in the background under the new overlay.
                state.toggleRepoSelectorOverlay()
            }
        let q = p
            .onReceive(NotificationCenter.default.publisher(for: .alasOpenReviewPalette)) { _ in
                guard state.canOpenReviewPalette else { return }
                state.openReviewPaletteOverlay()
            }
        let r = q
            .onReceive(NotificationCenter.default.publisher(for: .alasOpenAgentLauncher)) { notification in
                let request = notification.object as? AgentLauncherRequest ?? .picker
                // A covering peer worktree starts its sessions in chat on the
                // host, from its New Session sheet; it has no terminal agents.
                if let client = state.nativePeerSessions, client.coversCenterPane {
                    if request.mode != .terminal, let selection = client.selectedWorktree {
                        client.beginNewSession(in: selection)
                    }
                    return
                }
                guard selectedWorktree() != nil else { return }
                state.openAgentLauncherOverlay(request)
            }
        let r2 = r
            .onReceive(NotificationCenter.default.publisher(for: .alasOpenRunScriptPalette)) { _ in
                // A covering peer worktree runs its scripts from its Run tab.
                if state.peerCoversCenterPane {
                    if state.peerServesRuns {
                        state.showPeerRightPaneTab(.run)
                    }
                    return
                }
                guard selectedWorktree() != nil else { return }
                state.openRunScriptPaletteOverlay()
            }
        let s = r2
            .onReceive(NotificationCenter.default.publisher(for: .alasRefreshWorktrees)) { _ in
                let beforeIds = state.allWorktreeIds()
                Task {
                    _ = await state.refreshAllProjectTopologies()
                    await state.cleanupMissingWorktrees(beforeIds: beforeIds)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasTerminateAllTerminals)) { _ in
                state.terminateAllTerminalSessions()
            }
        return s
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                state.stampSeenSessionsForTermination()
                state.stopPairingApprovals()
                state.stopRemoteTailscaleServe()
                state.nativePeerSessions?.hosts?.stopForwards()
                state.flushScheduledSpacesSave()
                state.stopAllProjectGitWatchers()
                state.tabs.snapshotDirtyBuffersForQuit()
                // Cancel the hook socket accept loop and any pending cursor
                // idle debouncers before the process tears down. Otherwise
                // in-flight hook subprocesses (cursor-agent fires a 1s `nc -U`
                // per event) keep delivering events to a half-torn-down
                // HarnessService, which is one of the candidates for the
                // permission-prompt avalanche reported on quit.
                state.harness.stop()
                state.hostSocket?.stop()
                // Terminate any `alas mcp --http` processes spawned for the
                // HTTP transport so they don't outlive the app.
                state.mcpHTTPSupervisor.shutdown()
                // Block briefly so any in-flight `zmx kill` subprocesses
                // (dispatched from close-tab/delete-worktree paths) finish
                // talking to the daemon before our process exits — they'd
                // otherwise die with us mid-flight, leaving daemon-side
                // sessions orphaned. The boot-time sweep eventually cleans
                // those up, but only if the user relaunches Alas; meanwhile
                // they'd accumulate across the lifetime of the daemon.
                state.terminal.waitForPendingKills(timeout: 3.0)
            }
    }

    private func selectedWorkspaceSessionOwner() -> SessionOwnerID? {
        state.selectedWorkspaceCheckout.map {
            SessionOwnerID.workspaceCheckout($0.id, $0.executionLocation)
        }
    }
}

private struct RootPaneHandlers: ViewModifier {
    @Bindable var state: AppState
    let selectedWorktree: () -> Worktree?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .alasSplitRight)) { _ in
                if let wt = commandWorktree() { state.splitFocusedPane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), axis: .vertical) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasSplitDown)) { _ in
                if let wt = commandWorktree() { state.splitFocusedPane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), axis: .horizontal) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasFocusPaneLeft)) { _ in
                if let wt = commandWorktree() { state.focusPane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .left) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasFocusPaneRight)) { _ in
                if let wt = commandWorktree() { state.focusPane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .right) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasFocusPaneUp)) { _ in
                if let wt = commandWorktree() { state.focusPane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .up) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasFocusPaneDown)) { _ in
                if let wt = commandWorktree() { state.focusPane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .down) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasResizePaneLeft)) { _ in
                if let wt = commandWorktree() { state.resizePane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .left) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasResizePaneRight)) { _ in
                if let wt = commandWorktree() { state.resizePane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .right) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasResizePaneUp)) { _ in
                if let wt = commandWorktree() { state.resizePane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .up) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alasResizePaneDown)) { _ in
                if let wt = commandWorktree() { state.resizePane(worktreeId: wt.id, sharedSessionOwner: selectedWorkspaceSessionOwner(), direction: .down) }
            }
    }

    private func commandWorktree() -> Worktree? {
        selectedWorktree() ?? state.sharedSessionFallbackWorktreeForSelectedWorkspaceCheckout()
    }

    private func selectedWorkspaceSessionOwner() -> SessionOwnerID? {
        state.selectedWorkspaceCheckout.map {
            SessionOwnerID.workspaceCheckout($0.id, $0.executionLocation)
        }
    }
}

extension Notification.Name {
    static let alasToggleSidebar     = Notification.Name("AlasToggleSidebar")
    static let alasToggleRightPane   = Notification.Name("AlasToggleRightPane")
    /// Object carries the target `RightPaneTab.rawValue`.
    static let alasSelectRightPaneTab = Notification.Name("AlasSelectRightPaneTab")
    static let alasCreateProject     = Notification.Name("AlasCreateProject")
    static let alasNewWorktree       = Notification.Name("AlasNewWorktree")
    static let alasFocusMainWorktree = Notification.Name("AlasFocusMainWorktree")
    static let alasRefreshWorktrees  = Notification.Name("AlasRefreshWorktrees")
    static let alasNewTerminalTab  = Notification.Name("AlasNewTerminalTab")
    static let alasOpenAgentLauncher = Notification.Name("AlasOpenAgentLauncher")
    static let alasCloseTab        = Notification.Name("AlasCloseTab")
    static let alasReopenClosedTab = Notification.Name("AlasReopenClosedTab")
    static let alasActivateAdjacentTab = Notification.Name("AlasActivateAdjacentTab")
    static let alasActivateTabByNumber = Notification.Name("AlasActivateTabByNumber")
    static let alasOpenSettings    = Notification.Name("AlasOpenSettings")
    static let alasOpenSearch      = Notification.Name("AlasOpenSearch")
    static let alasOpenRepoSelector = Notification.Name("AlasOpenRepoSelector")
    static let alasOpenReviewPalette = Notification.Name("AlasOpenReviewPalette")
    static let alasOpenRunScriptPalette = Notification.Name("AlasOpenRunScriptPalette")
    static let alasSaveActiveTab   = Notification.Name("AlasSaveActiveTab")
    static let alasSaveActiveTabAs = Notification.Name("AlasSaveActiveTabAs")
    static let alasSaveAllTabs     = Notification.Name("AlasSaveAllTabs")
    static let alasRevertActiveTab = Notification.Name("AlasRevertActiveTab")
    static let alasNewFile         = Notification.Name("AlasNewFile")
    static let alasRenameActiveFile = Notification.Name("AlasRenameActiveFile")
    static let alasSplitRight       = Notification.Name("AlasSplitRight")
    static let alasSplitDown        = Notification.Name("AlasSplitDown")
    static let alasFocusPaneLeft    = Notification.Name("AlasFocusPaneLeft")
    static let alasFocusPaneRight   = Notification.Name("AlasFocusPaneRight")
    static let alasFocusPaneUp      = Notification.Name("AlasFocusPaneUp")
    static let alasFocusPaneDown    = Notification.Name("AlasFocusPaneDown")
    static let alasResizePaneLeft   = Notification.Name("AlasResizePaneLeft")
    static let alasResizePaneRight  = Notification.Name("AlasResizePaneRight")
    static let alasResizePaneUp     = Notification.Name("AlasResizePaneUp")
    static let alasResizePaneDown   = Notification.Name("AlasResizePaneDown")
    static let alasTerminateAllTerminals = Notification.Name("AlasTerminateAllTerminals")
    static let alasShowFindReplace  = Notification.Name("AlasShowFindReplace")
    static let codeEditorDidAttach  = Notification.Name("CodeEditorDidAttach")
    static let codeEditorDidDetach  = Notification.Name("CodeEditorDidDetach")
}

enum EditorFindRequest: Equatable, Sendable {
    case showFind
    case showReplace
    case findNext
    case findPrevious
}
