import AppKit
import SwiftUI

enum CenterTabNavigationDirection: Sendable {
    case previous
    case next
}

struct CenterTabComposition {
    let tabs: [Tab]
    let activeId: TabID?

    init(
        worktreeTabs: [Tab],
        activeWorktreeTabId: TabID?
    ) {
        let visible = worktreeTabs.filter { !$0.isHiddenRunTab }
        tabs = visible
        if visible.contains(where: { $0.id == activeWorktreeTabId }) {
            activeId = activeWorktreeTabId
        } else if activeWorktreeTabId != nil {
            activeId = visible.first?.id
        } else {
            activeId = nil
        }
    }

    /// Shared checkout Terminal/ACP tabs are rendered ahead of repository
    /// tabs for the currently focused member. An active shared tab wins over
    /// a member tab so changing repository focus never retargets a session.
    init(
        sharedTabs: [Tab],
        focusedMemberTabs: [Tab],
        activeSharedTabId: TabID?,
        activeFocusedMemberTabId: TabID?
    ) {
        let shared = sharedTabs.filter { $0.isSharedSessionTab && !$0.isHiddenRunTab }
        let member = focusedMemberTabs.filter { tab in
            switch tab {
            case .terminal, .acpSession: false
            default: true
            }
        }
        tabs = shared + member
        if shared.contains(where: { $0.id == activeSharedTabId }) {
            activeId = activeSharedTabId
        } else if member.contains(where: { $0.id == activeFocusedMemberTabId }) {
            activeId = activeFocusedMemberTabId
        } else if activeSharedTabId != nil || activeFocusedMemberTabId != nil {
            activeId = tabs.first?.id
        } else {
            activeId = nil
        }
    }

    var activeTab: Tab? {
        guard let activeId else { return nil }
        return tabs.first { $0.id == activeId }
    }

    func adjacentTabID(in direction: CenterTabNavigationDirection) -> TabID? {
        guard tabs.count > 1,
              let activeId,
              let activeIndex = tabs.firstIndex(where: { $0.id == activeId }) else { return nil }
        let offset: Int
        switch direction {
        case .previous: offset = -1
        case .next: offset = 1
        }
        let targetIndex = (activeIndex + offset + tabs.count) % tabs.count
        return tabs[targetIndex].id
    }
}

private extension Tab {
    var isSharedSessionTab: Bool {
        switch self {
        case .terminal, .acpSession, .webPreview, .visualAid, .turnDiff, .artifact:
            true
        default:
            false
        }
    }
}

struct CenterTabClosurePlan {
    let orderedTabIDs: [TabID]

    func others(keeping tabID: TabID) -> [TabID] {
        orderedTabIDs.filter { $0 != tabID }
    }

    func all() -> [TabID] {
        orderedTabIDs
    }

    func left(of tabID: TabID) -> [TabID] {
        guard let index = orderedTabIDs.firstIndex(of: tabID) else { return [] }
        return Array(orderedTabIDs[..<index])
    }

    func right(of tabID: TabID) -> [TabID] {
        guard let index = orderedTabIDs.firstIndex(of: tabID) else { return [] }
        return Array(orderedTabIDs[orderedTabIDs.index(after: index)...])
    }
}

enum StartupRecoveryPaneCompletionPolicy {
    static func shouldComplete(activeTab: Tab?) -> Bool {
        switch activeTab {
        case .terminal, .editor, .diff, .stashDiff, .commit, .commitEditor, .draftCommit,
             .checkpointDiff, .draftReviewRequest, .reviewChanges, .reviewSession, .imagePreview,
             .mergeConflict, .acpSession, .reviewPR, .fileSnapshot, .fileHistory,
             .ggInbox, .ggSplitCommit:
            false
        default:
            true
        }
    }
}

struct CenterPaneView: View {
    @Environment(\.designScale) private var scale
    @Bindable var state: AppState
    let worktree: Worktree
    /// Set by Workspace navigation for a focused checkout member. It remains
    /// optional until the mixed-peer tree is introduced, preserving normal
    /// Project and Worktree center behavior.
    var sharedSessionOwner: SessionOwnerID? = nil
    var allowsPaneFocus: Bool = true
    var effectiveRightPaneVisible: Bool = true
    /// The permanent right rail is the sole reveal control while it is mounted.
    /// A center-only layout still retains the legacy control as its recovery path.
    var hasRightPaneRail: Bool = false
    /// An abandoned-startup recovery intentionally suppresses the right pane
    /// and rail until startup settles, so its legacy reveal action cannot work yet.
    var rightPaneStartupSuppressed: Bool = false
    @Environment(\.theme) var theme
    @Environment(\.approvalNotificationInset) private var approvalNotificationInset
    @State private var startupRecoveryReadyKey: String?

    var body: some View {
        VStack(spacing: 0) {
            let availableAgents = centerAgentAvailability.agents
            let composition = state.centerTabComposition(
                focusedWorktreeID: worktree.id,
                sharedSessionOwner: sharedSessionOwner
            )
            let tabs = composition.tabs
            let closurePlan = CenterTabClosurePlan(orderedTabIDs: tabs.map(\.id))
            let sharedOwnerForTab: (TabID) -> SessionOwnerID? = { id in
                sharedSessionOwner.flatMap { owner in
                    state.tabs.tabs(for: owner).contains(where: { $0.id == id }) ? owner : nil
                }
            }
            TabBarView(
                tabs: tabs,
                activeId: composition.activeId,
                harnessLookup: { tabId in
                    if case .terminal(let s) = tabs.first(where: { $0.id == tabId }),
                       let focusedSessionId = s.root.find(leafId: s.focusedLeafId)?.leaf.sessionId,
                       let activity = state.harness.activityBySession[focusedSessionId] {
                        return (agent: activity.agent, state: activity.state)
                    }
                    return nil
                },
                dirtyLookup: { id in
                    let buffer = state.tabs.peekBuffer(tabId: id)
                    // Touch editGeneration so SwiftUI's Observation tracker
                    // re-evaluates this closure on every keystroke; without
                    // this, `dirty` (which depends on non-observable
                    // NSTextStorage) would only refresh on theme/tab changes.
                    // The closure is consumed by the per-tab close button,
                    // so the invalidation is scoped to that tiny view
                    // instead of the whole tab bar.
                    _ = buffer?.editGeneration
                    return buffer?.dirty ?? false
                },
                onActivate: {
                    state.activateComposedCenterTab(
                        worktreeID: worktree.id,
                        sharedSessionOwner: sharedSessionOwner,
                        tabID: $0
                    )
                },
                onClose: {
                    state.requestCloseComposedCenterTab(
                        worktreeID: worktree.id,
                        projectId: worktree.projectId,
                        sharedSessionOwner: sharedSessionOwner,
                        tabID: $0
                    )
                },
                onCloseOthers: { id in
                    state.closeComposedCenterTabs(worktreeID: worktree.id, projectId: worktree.projectId, sharedSessionOwner: sharedSessionOwner, tabIDs: closurePlan.others(keeping: id))
                },
                onCloseAll: {
                    state.closeComposedCenterTabs(worktreeID: worktree.id, projectId: worktree.projectId, sharedSessionOwner: sharedSessionOwner, tabIDs: closurePlan.all())
                },
                onCloseToLeft: { id in
                    state.closeComposedCenterTabs(worktreeID: worktree.id, projectId: worktree.projectId, sharedSessionOwner: sharedSessionOwner, tabIDs: closurePlan.left(of: id))
                },
                onCloseToRight: { id in
                    state.closeComposedCenterTabs(worktreeID: worktree.id, projectId: worktree.projectId, sharedSessionOwner: sharedSessionOwner, tabIDs: closurePlan.right(of: id))
                },
                onCopyPath: { id in
                    guard let tab = tabs.first(where: { $0.id == id }),
                          let rel = tab.relativeFilePath else { return }
                    let absolute = worktree.path.appendingPathComponent(rel).path(percentEncoded: false)
                    Clipboard.copyPath(absolute)
                },
                onCopyRelativePath: { id in
                    guard let tab = tabs.first(where: { $0.id == id }),
                          let rel = tab.relativeFilePath else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(rel, forType: .string)
                },
                onOpenWithSystem: { id in
                    guard !worktree.path.isRemoteAlasPath,
                          let tab = tabs.first(where: { $0.id == id }) else { return }
                    let url: URL
                    if let abs = tab.absoluteFilePath {
                        url = URL(fileURLWithPath: abs)
                    } else if let rel = tab.relativeFilePath {
                        url = worktree.path.appendingPathComponent(rel)
                    } else {
                        return
                    }
                    FileSystemOpen.open(url: url)
                },
                onRevealInFinder: { id in
                    guard !worktree.path.isRemoteAlasPath,
                          let tab = tabs.first(where: { $0.id == id }) else { return }
                    let url: URL
                    if let abs = tab.absoluteFilePath {
                        url = URL(fileURLWithPath: abs)
                    } else if let rel = tab.relativeFilePath {
                        url = worktree.path.appendingPathComponent(rel)
                    } else {
                        return
                    }
                    FileSystemOpen.reveal(url: url)
                },
                revisionFollowCapability: { tab in
                    let supportsStackEntry = state.ggFollowSupported(worktreeID: worktree.id)
                    switch tab {
                    case .commit(let state):
                        return RevisionFollowCapability(
                            isSupported: true,
                            isFollowing: state.revision.tracked != nil,
                            supportsStackEntry: supportsStackEntry
                        )
                    case .reviewSession(let state):
                        let record = try? ReviewSessionStore().load(id: state.sessionID)
                        guard record?.target.kind == .commit || record?.target.kind == .trackedCommit else {
                            return RevisionFollowCapability(isSupported: false, isFollowing: false)
                        }
                        let isFollowing: Bool
                        if case .trackedCommit = record?.target.payload {
                            isFollowing = true
                        } else {
                            isFollowing = false
                        }
                        return RevisionFollowCapability(
                            isSupported: true,
                            isFollowing: isFollowing,
                            supportsStackEntry: supportsStackEntry
                        )
                    default:
                        return RevisionFollowCapability(isSupported: false, isFollowing: false)
                    }
                },
                onFollowRevision: { id in
                    state.activateWorktreeCenterTab(worktreeId: worktree.id, tabId: id)
                    state.promptFollowRevision(worktreeID: worktree.id, tabID: id)
                },
                onFollowStackEntry: { id in
                    state.promptFollowStackEntry(worktreeID: worktree.id, tabID: id)
                },
                onEditRevision: { id in
                    let prefill: TrackedRevisionTarget? = {
                        switch tabs.first(where: { $0.id == id }) {
                        case .commit(let s):
                            return s.revision.tracked?.target
                        case .reviewSession(let s):
                            let record = try? ReviewSessionStore().load(id: s.sessionID)
                            if case .trackedCommit(let revision) = record?.target.payload {
                                return revision.target
                            }
                            return nil
                        default:
                            return nil
                        }
                    }()
                    state.activateWorktreeCenterTab(worktreeId: worktree.id, tabId: id)
                    state.promptFollowRevision(worktreeID: worktree.id, tabID: id, prefill: prefill)
                },
                onStopFollowingRevision: { id in
                    state.stopFollowingRevision(worktreeID: worktree.id, tabID: id)
                },
                systemActionsEnabled: !worktree.path.isRemoteAlasPath,
                onRenameTerminal: { id in
                    if let owner = sharedOwnerForTab(id) {
                        state.renameTerminalTab(owner: owner, tabId: id)
                    } else {
                        state.renameTerminalTab(worktreeId: worktree.id, tabId: id)
                    }
                },
                onRenameACPSession: { id in
                    if let owner = sharedOwnerForTab(id) {
                        state.renameACPSessionTab(owner: owner, tabId: id)
                    } else {
                        state.renameACPSessionTab(worktreeId: worktree.id, tabId: id)
                    }
                },
                onCopyACPSession: { id in
                    if let owner = sharedOwnerForTab(id) {
                        state.copyACPSessionMarkdown(owner: owner, tabId: id)
                    } else {
                        state.copyACPSessionMarkdown(worktreeId: worktree.id, tabId: id)
                    }
                },
                onExportACPSession: { id in
                    if let owner = sharedOwnerForTab(id) {
                        state.exportACPSessionMarkdown(owner: owner, tabId: id)
                    } else {
                        state.exportACPSessionMarkdown(worktreeId: worktree.id, tabId: id)
                    }
                },
                onNewTerminal: openTerminal,
                agentAvailability: centerAgentAvailability,
                enabledAgents: RepositoryAgentMenuPolicy.directAgents(from: availableAgents),
                onRetryAgentAvailability: {
                    Task {
                        await loadCenterAgentAvailability(force: true)
                    }
                },
                onLaunchAgent: { agentId in
                    Task { @MainActor in
                        if let checkout = selectedCheckoutForSharedOwner {
                            _ = try? await state.openWorkspaceCheckoutAgentTerminalTab(checkout, focusedMemberWorktree: worktree, agentId: agentId)
                        } else {
                            _ = try? await state.openAgentTerminalTabPreparingRemoteZmxIfNeeded(for: worktree, agentId: agentId)
                        }
                    }
                },
                onLaunchACPSession: { agentId in
                    if let checkout = selectedCheckoutForSharedOwner {
                        Task { @MainActor in
                            _ = await state.openWorkspaceCheckoutACPSession(checkout: checkout, agentID: agentId)
                        }
                    } else {
                        state.openNewACPSession(agentID: agentId)
                    }
                },
                acpAgents: RepositoryAgentMenuPolicy.acpAgents(from: availableAgents),
                loadRunScripts: { RunScriptStore.scripts(worktreeRoot: worktree.path) },
                isScriptRunning: { script in state.runningScriptTab(for: script, in: worktree) != nil },
                onRunScript: { script, console in state.runOrFocusScript(script, in: worktree, console: console) },
                onRestartScript: { script in state.restartScript(script, in: worktree) },
                onNewRunScript: { scope in state.newRunScript(scope: scope, in: worktree) },
                onEditScripts: { state.openRunScriptPaletteOverlay(mode: .edit) },
                runActivity: runActivityInput(for: worktree),
                runActivityActions: RunActivityActions(
                    stop: { state.stopScript(scriptKey: $0, in: worktree) },
                    restart: { state.restartScript(scriptKey: $0, in: worktree) },
                    showOutput: { state.focusScriptTerminal(scriptKey: $0, in: worktree) },
                    showReport: { state.openRunReport(worktreeID: worktree.id, runID: $0) },
                    dismissFailure: { state.dismissRunScriptFailure(id: $0, worktreeID: worktree.id) }
                ),
                onRevealRightSidebar: {
                    state.config.rightPaneVisible = true
                    state.saveConfig()
                },
                rightSidebarHidden: Self.showsLegacyRightSidebarReveal(
                    rightPaneRailExists: hasRightPaneRail,
                    rightPaneVisible: state.config.rightPaneVisible,
                    rightPaneStartupSuppressed: rightPaneStartupSuppressed
                ),
                onRevealSidebar: {
                    state.maximizedTabID = nil
                    state.config.sidebarVisible = true
                    state.saveConfig()
                },
                sidebarHidden: !state.config.sidebarVisible || state.hidesSidePanes,
                onMove: { draggedId, destinationId in
                    if let owner = sharedOwnerForTab(draggedId), sharedOwnerForTab(destinationId) == owner {
                        state.tabs.moveTab(owner: owner, fromId: draggedId, toId: destinationId)
                    } else {
                        state.tabs.moveTab(worktreeId: worktree.id, fromId: draggedId, toId: destinationId)
                    }
                },
                titleLookup: { id in
                    guard let tab = tabs.first(where: { $0.id == id }) else { return nil }
                    if case .acpSession(let s) = tab,
                       let mgr = sharedOwnerForTab(id).flatMap({ state.acpManager(for: $0) })
                           ?? state.acpManager(forWorktreeId: worktree.id),
                       let session = mgr.sessions[s.sessionId] {
                        let t = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }
                    return state.tabs.displayTerminalTitle(for: tab)
                },
                transcriptLookup: { id in
                    guard let tab = tabs.first(where: { $0.id == id }),
                          case .acpSession(let s) = tab,
                          let mgr = sharedOwnerForTab(id).flatMap({ state.acpManager(for: $0) })
                              ?? state.acpManager(for: worktree),
                          let session = mgr.placeholderSession(id: s.sessionId) else { return nil }
                    return session.transcript
                },
                acpAgentLookup: { id in
                    guard let tab = tabs.first(where: { $0.id == id }),
                          case .acpSession(let s) = tab,
                          let mgr = sharedOwnerForTab(id).flatMap({ state.acpManager(for: $0) })
                              ?? state.acpManager(forWorktreeId: worktree.id),
                          let session = mgr.sessions[s.sessionId] else { return nil }
                    return state.agent(id: session.agentId)
                        ?? AgentBuiltins.entry(id: session.agentId)
                },
                terminalPresenceLookup: { id in
                    guard let tab = tabs.first(where: { $0.id == id }),
                          case .terminal(let s) = tab,
                          let leaf = s.root.find(leafId: s.focusedLeafId)?.leaf else { return nil }
                    return TerminalTabPresence.resolve(
                        harness: state.harness.activeHarnessBySession[leaf.sessionId],
                        app: state.harness.foregroundAppBySession[leaf.sessionId],
                        cwd: leaf.lastCwd,
                        renamesTab: state.config.terminal.syncTabTitleWithTerminalTitle
                            && !state.tabs.prefersStoredTerminalTitle(for: tab)
                    )
                },
                pluginCommands: state.pluginCommands(.toolbar, projectID: worktree.projectId),
                onRunPluginCommand: { state.runPluginCommand($0, slot: .toolbar, worktreeID: worktree.id) },
                sessionPluginCommands: { [sessionCommands = state.pluginCommands(.sessionMenu, projectID: worktree.projectId)] id in
                    sharedOwnerForTab(id) == nil ? sessionCommands : []
                },
                onRunSessionPluginCommand: { item, session in
                    state.runPluginCommand(item, slot: .sessionMenu, worktreeID: worktree.id, detail: session)
                }
            )
            .onAppear {
                state.synchronizeVisibleWorktreeCenterTabIfNeeded(
                    worktreeId: worktree.id,
                    activeTabId: composition.activeId
                )
            }
            .onChange(of: composition.activeId) { _, activeId in
                state.synchronizeVisibleWorktreeCenterTabIfNeeded(
                    worktreeId: worktree.id,
                    activeTabId: activeId
                )
            }
            let runScriptFailures = state.runScriptFailures(in: worktree.id)
                .sorted { $0.completedAt > $1.completedAt }
            Group {
                if tabs.isEmpty, !state.tabs.hasLoaded {
                    Spinner()
                } else if tabs.isEmpty {
                    EmptyTabView(
                        onNewTerminal: openTerminal,
                        onNewAgentInChat: { state.openAgentLauncherOverlay(.locked(.acp)) },
                        onNewAgentInTerminal: { state.openAgentLauncherOverlay(.locked(.terminal)) },
                        newTerminalShortcut: state.binding(for: .newTerminalTab)?.displayString,
                        newAgentInChatShortcut: state.binding(for: .launchAgentInChat)?.displayString,
                        newAgentInTerminalShortcut: state.binding(for: .launchAgentInTerminal)?.displayString
                    )
                    .transition(.takeOff)
                } else if let activeId = composition.activeId,
                          let tab = tabs.first(where: { $0.id == activeId }) {
                    let activeSharedOwner = sharedOwnerForTab(activeId)
                    switch tab {
                    case .terminal:
                        TerminalTabView(state: state,
                                        worktreeId: worktree.id,
                                        tabId: tab.id,
                                        owner: activeSharedOwner,
                                        allowsPaneFocus: allowsPaneFocus,
                                        onStartupRecoveryReady: { completeStartupRecoveryIfActive(tab.id) })
                    case .editor(let s):
                        let previewPath = s.externalAbsolutePath ?? s.relativePath
                        if s.showsImagePreview {
                            ImagePreviewTabView(
                                worktreePath: worktree.path,
                                relativePath: s.isExternal ? (previewPath as NSString).lastPathComponent : s.relativePath,
                                externalAbsolutePath: s.externalAbsolutePath,
                                onRevealInFiles: { path in
                                    guard !s.isExternal else { return }
                                    state.revealInFiles(
                                        worktreeId: worktree.id, path: path,
                                        opensPane: !effectiveRightPaneVisible
                                    )
                                },
                                onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                            )
                        } else if MarkdownFileType.supportsRichPreview(relativePath: s.isExternal
                                                                 ? (s.externalAbsolutePath ?? "")
                                                                 : s.relativePath) {
                            MarkdownTabView(worktreePath: worktree.path,
                                            worktreeId: worktree.id,
                                            tabId: s.id,
                                            relativePath: s.relativePath,
                                            externalAbsolutePath: s.externalAbsolutePath,
                                            externalEditable: s.isExternalEditable,
                                            originatingRelativePath: s.originatingRelativePath,
                                            revealLine: s.revealLine,
                                            revealEndLine: s.revealEndLine,
                                            revealCharacter: s.revealCharacter,
                                            revealRevision: s.revealRevision,
                                            appState: state,
                                            onRevealInFiles: { path in
                                                state.revealInFiles(
                                                    worktreeId: worktree.id,
                                                    path: path,
                                                    opensPane: !effectiveRightPaneVisible
                                                )
                                            },
                                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) })
                        } else {
                            EditorTabView(worktree: worktree,
                                          worktreePath: worktree.path,
                                          relativePath: s.relativePath,
                                          worktreeId: worktree.id,
                                          tabId: s.id,
                                          revealLine: s.revealLine,
                                          revealEndLine: s.revealEndLine,
                                          revealCharacter: s.revealCharacter,
                                          revealRevision: s.revealRevision,
                                          appState: state,
                                          externalAbsolutePath: s.externalAbsolutePath,
                                          externalEditable: s.isExternalEditable,
                                          originatingRelativePath: s.originatingRelativePath,
                                          onRevealInFiles: { path in
                                              state.revealInFiles(
                                                  worktreeId: worktree.id,
                                                  path: path,
                                                  opensPane: !effectiveRightPaneVisible
                                              )
                                          },
                                          onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) })
                        }
                    case .diff(let s):
                        let openAvailable = DiffOpenFileAvailability.isAvailable(
                            worktreePath: worktree.path, relativePath: s.relativePath
                        )
                        DiffTabView(
                            worktreePath: worktree.path,
                            relativePath: s.relativePath,
                            staged: s.staged,
                            originalPath: s.originalPath,
                            compareWithHEAD: s.compareWithHEAD,
                            worktreeId: worktree.id,
                            appState: state,
                            codeFontFamily: state.config.code.fontFamily,
                            codeFontSize: CGFloat(state.config.code.fontSize),
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) },
                            onOpenFile: openAvailable
                                ? { state.openFile(relativePath: s.relativePath, worktreeId: worktree.id) }
                                : nil,
                            onRequestDiscardFile: {
                                let rps = state.rightPaneStore.activeState(worktreeId: worktree.id)
                                    ?? activateRightPaneStateForCenterTab()
                                rps.requestDiscardFile(path: s.relativePath)
                            }
                        )
                        .id(s.id)
                        .task(id: rightPaneActivationKey) {
                            activateRightPaneStateForCenterTab()
                        }
                    case .stashDiff(let s):
                        StashDiffTabView(
                            worktreePath: worktree.path,
                            state: s,
                            codeFontFamily: state.config.code.fontFamily,
                            codeFontSize: CGFloat(state.config.code.fontSize),
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                        .id(s.id)
                    case .checkpointDiff(let s):
                        let checkpointRightPaneState = state.rightPaneStore.activeState(worktreeId: worktree.id)
                            ?? activateRightPaneStateForCenterTab()
                        CheckpointDiffTabView(
                            state: s,
                            target: state.checkpointTarget(for: worktree),
                            codeFontFamily: state.config.code.fontFamily,
                            codeFontSize: CGFloat(state.config.code.fontSize),
                            currentGeneration: checkpointRightPaneState.changesGeneration,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                        .id(s.id)
                    case .turnDiff(let s):
                        ACPTurnDiffTabView(state: s, appState: state, worktree: worktree)
                            .id(s.id)
                    case .commit(let s):
                        CommitTabView(
                            worktreePath: worktree.path,
                            tabState: s,
                            worktreeId: worktree.id,
                            appState: state,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                        .id(s.viewID)
                    case .commitEditor(let s):
                        CommitEditorTabView(
                            worktreePath: worktree.path,
                            worktreeId: worktree.id,
                            tabState: s,
                            executionTarget: composerExecutionTarget,
                            appState: state,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                        .id(s.id)
                    case .draftCommit(let draftState):
                        DraftCommitTabView(
                            worktreePath: worktree.path,
                            worktreeId: worktree.id,
                            tabState: draftState,
                            executionTarget: composerExecutionTarget,
                            appState: state,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(draftState.id) }
                        )
                        .id(draftState.presentationID)
                        .task(id: rightPaneActivationKey) {
                            activateRightPaneStateForCenterTab()
                        }
                    case .draftReviewRequest(let draftState):
                        DraftReviewRequestTabView(
                            worktreePath: worktree.path,
                            worktreeId: worktree.id,
                            tabState: draftState,
                            executionTarget: composerExecutionTarget,
                            appState: state,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(draftState.id) }
                        )
                        .id(draftState.id)
                    case .reviewChanges(let reviewState):
                        ReviewChangesTabView(
                            worktree: worktree,
                            tabState: reviewState,
                            appState: state,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(reviewState.id) }
                        )
                        .id(reviewState.id)
                        .task(id: rightPaneActivationKey) {
                            activateRightPaneStateForCenterTab()
                        }
                    case .reviewPR(let prState):
                        ReviewTabView(
                            worktree: worktree,
                            tabState: prState,
                            appState: state,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(prState.id) }
                        )
                        .id(prState.id)
                        .task(id: rightPaneActivationKey) {
                            activateRightPaneStateForCenterTab()
                        }
                    case .reviewSession(let sessionState):
                        ReviewSessionTabView(
                            worktree: worktree,
                            tabState: sessionState,
                            appState: state,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(sessionState.id) }
                        )
                        .id(sessionState.viewID)
                    case .imagePreview(let s):
                        ImagePreviewTabView(worktreePath: worktree.path,
                                             relativePath: s.relativePath,
                                             onRevealInFiles: { path in
                                                 state.revealInFiles(
                                                     worktreeId: worktree.id,
                                                     path: path,
                                                     opensPane: !effectiveRightPaneVisible
                                                 )
                                             },
                                             onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) })
                    case .binaryPreview(let s):
                        BinaryPreviewTabView(worktreePath: worktree.path,
                                             relativePath: s.relativePath,
                                             onRevealInFiles: { path in
                                                 state.revealInFiles(
                                                     worktreeId: worktree.id,
                                                     path: path,
                                                     opensPane: !effectiveRightPaneVisible
                                                 )
                                             })
                    case .mergeConflict(let s):
                        MergeConflictTabView(
                            state: state,
                            worktree: worktree,
                            tabState: s,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                        .id(s.id)
                    case .fileSnapshot(let s):
                        FileSnapshotTabView(
                            worktreePath: worktree.path,
                            state: s,
                            codeFontFamily: state.config.code.fontFamily,
                            codeFontSize: CGFloat(state.config.code.fontSize),
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                    case .fileHistory(let s):
                        FileHistoryTabView(
                            worktreePath: worktree.path,
                            state: s,
                            onSelectCommit: { state.openCommitTab(worktreeId: worktree.id, commit: $0) },
                            onCopySHA: { Clipboard.copy($0.sha) },
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                    case .acpSession(let s):
                        let suggestionOwner = activeSharedOwner ?? .worktree(worktree.id)
                        ACPTabView(
                            sessionId: s.sessionId,
                            state: state,
                            worktree: worktree,
                            owner: activeSharedOwner,
                            onOpenPreview: selectedCheckoutForSharedOwner == nil ? nil : { openWebPreview() },
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) },
                            nextPromptOffer: state.nextPromptOwner == suggestionOwner && state.nextPromptSessionID == s.sessionId ? state.nextPromptOffer : nil,
                            takeNextPromptOffer: {
                                guard !state.nextPromptInputBlocked(owner: suggestionOwner, sessionID: s.sessionId) else { return nil }
                                return state.nextPromptCoordinator.takeOffer()
                            },
                            dismissNextPromptOffer: {
                                state.dismissNextPromptOffer(owner: suggestionOwner, sessionID: s.sessionId)
                            },
                            onNextPromptStateChange: { state.nextPromptComposerChanged($0, owner: suggestionOwner, sessionID: s.sessionId) },
                            nextPromptInputBlocked: { state.nextPromptInputBlocked(owner: suggestionOwner, sessionID: s.sessionId) }
                        )
                            .id(s.id)
                    case .ggLanding(let s):
                        GGLandingTabView(state: state, tabState: s)
                            .id(s.id)
                    case .webPreview(let s):
                        WebPreviewTabView(state: state, tab: s)
                            .id(s.id + (s.remoteHost ?? ""))
                            .onAppear { completeStartupRecoveryIfActive(s.id) }
                            .task { completeStartupRecoveryIfActive(s.id) }
                    case .virtualMachine(let s):
                        VirtualMachineTabView(state: state, tab: s)
                            .id(s.id)
                            .onAppear { completeStartupRecoveryIfActive(s.id) }
                    case .visualAid(let s):
                        VisualAidTabView(state: state, tab: s)
                            .id(s.id)
                            .onAppear { completeStartupRecoveryIfActive(s.id) }
                    case .artifact(let s):
                        ArtifactTabView(state: state, worktree: worktree, tab: s)
                            .id(s.id)
                            .onAppear { completeStartupRecoveryIfActive(s.id) }
                    case .plugin(let s):
                        PluginTabView(state: state, worktree: worktree, tab: s)
                            .id(s.id)
                            .onAppear { completeStartupRecoveryIfActive(s.id) }
                    case .runReport(let s):
                        RunReportTabView(state: state, tabState: s)
                            .id(s.id)
                    case .simulatorLogs(let s):
                        Group {
                            if let source = state.deviceLogSource(for: s) {
                                DeviceLogsTabView(tabState: s, source: source)
                            } else {
                                DevicesEmptyState(
                                    symbol: "candybarphone", title: "Android logs need the Android SDK", detail: AndroidPaneModel.noSDK
                                )
                            }
                        }
                        .id(s.id)
                    case .device(let s):
                        DeviceTabView(state: state, worktree: worktree, tab: s)
                            .id(s.id)
                            .onAppear { completeStartupRecoveryIfActive(s.id) }
                    case .ggInbox(let s):
                        GGInboxTabView(
                            state: state,
                            tabState: s,
                            onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                        )
                            .id(s.id)
                    case .ggSplitCommit(let s):
                        let capabilities = GGAvailability.shared.capabilities
                        if let rightPaneState = state.rightPaneStore.activeState(worktreeId: worktree.id) {
                            let hasBlockingGitOperation = rightPaneState.mergeOp.current != nil
                            let ggActionState = rightPaneState.ggActionState
                            let targetEntry = s.targetEntry(in: rightPaneState.ggStack)
                            // A `.split` in flight for *this tab's own target* is its
                            // own Apply; it stays "available" (the view manages it via
                            // `isApplying`) so the workflowAvailable-keyed `.id` below
                            // doesn't recreate the editor mid-apply and discard its
                            // inline error. Any other in-flight mutation — including a
                            // split started from a different tab — still gates it off.
                            let ownSplitApplying = ggActionState.inFlightAction == .split
                                && (rightPaneState.activeSplitTargetIdentity
                                    .map { s.matches(splitTarget: $0) } ?? false)
                            let otherActionInFlight = ggActionState.inFlightAction != nil
                                && !ownSplitApplying
                            let workflowAvailable = rightPaneState.ggContext.isActive
                                && targetEntry != nil
                                && targetEntry?.prState != .merged
                                && !otherActionInFlight
                                && ggActionState.pausedOperation == nil
                            GGSplitCommitTabView(
                                tabState: s,
                                worktreePath: worktree.path,
                                rightPaneState: rightPaneState,
                                capabilities: capabilities,
                                workflowAvailable: workflowAvailable,
                                hasBlockingGitOperation: hasBlockingGitOperation,
                                completesStartupRecoveryWhenUnavailable: Self
                                    .shouldCompleteGGSplitStartupRecoveryWhenUnavailable(
                                        hasLoadedSnapshot: rightPaneState.hasLoadedSnapshot,
                                        ggStackLoadState: rightPaneState.ggStackLoadState,
                                        ggAvailabilityHasProbed: GGAvailability.shared.hasProbed
                                    ),
                                initialDraft: state.tabs.ggSplitCommitDraft(worktreeId: worktree.id, tabId: s.id),
                                codeFontFamily: state.config.code.fontFamily,
                                codeFontSize: CGFloat(state.config.code.fontSize),
                                onCancel: {
                                    state.tabs.close(worktreeId: worktree.id, tabId: s.id)
                                },
                                onDraftChange: { draft in
                                    state.tabs.updateGGSplitCommitDraft(
                                        worktreeId: worktree.id,
                                        tabId: s.id,
                                        draft: draft
                                    )
                                },
                                onStartupRecoveryReady: { completeStartupRecoveryIfActive(s.id) }
                            )
                            .id("\(s.id):\(capabilities.structuredSplit):\(workflowAvailable):\(hasBlockingGitOperation)")
                            .task(id: rightPaneActivationKey) {
                                activateRightPaneStateForCenterTab()
                            }
                        } else {
                            ProgressView()
                                .task(id: rightPaneActivationKey) {
                                    activateRightPaneStateForCenterTab()
                                }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "Choose a Tab",
                        systemImage: "rectangle.stack",
                        description: Text("No tab was reopened after the previous session ended unexpectedly.")
                    )
                }
            }
            .environment(\.tabMaximize, composition.activeId.map { activeId in
                let maximized = state.maximizedTabID == activeId
                return TabMaximize(isMaximized: maximized) {
                    state.maximizedTabID = maximized ? nil : activeId
                }
            })
            .animation(.takeOff, value: tabs.isEmpty)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottomTrailing) {
                VStack(alignment: .trailing, spacing: scale.space[2]) {
                    InAppNotificationStack(store: state.inAppNotifications, worktreeID: worktree.id)
                        .frame(maxWidth: 360)
                        .onAppear {
                            state.rightPaneStore.flushPendingBulkResolveNotifications(to: worktree.id)
                        }
                    if !runScriptFailures.isEmpty {
                        ForEach(runScriptFailures, id: \.id) { failure in
                            RunScriptFailureBanner(
                                presentation: RunScriptFailureBannerPresentation(
                                    failure: failure,
                                    brief: state.runFailureBriefs.state(for: failure.runID)
                                ),
                                onOpen: { state.openRunReport(worktreeID: worktree.id, runID: failure.runID) },
                                onDismiss: { state.dismissRunScriptFailure(id: failure.id, worktreeID: worktree.id) }
                            )
                            .frame(width: 360)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }
                .padding(scale.space[3])
                .padding(.bottom, approvalNotificationInset)
                .animation(.easeOut(duration: 0.2), value: runScriptFailures.map(\.id))
            }
        }
        .onAppear {
            completeStartupRecoveryIfPaneIsStable()
        }
        .onChange(of: state.tabs.hasLoaded) { _, _ in
            completeStartupRecoveryIfPaneIsStable()
        }
        .onChange(of: state.tabs.activeTabId(forWorktree: worktree.id)) { _, _ in
            startupRecoveryReadyKey = nil
            completeStartupRecoveryIfPaneIsStable()
        }
        .onChange(of: sharedSessionOwner.flatMap { state.tabs.activeTabId(for: $0) }) { _, _ in
            startupRecoveryReadyKey = nil
            completeStartupRecoveryIfPaneIsStable()
        }
        .onChange(of: startupRecoveryActiveKey) { _, _ in
            startupRecoveryReadyKey = nil
            completeStartupRecoveryIfPaneIsStable()
        }
        .onChange(of: rightPaneStartupRecoveryReady) { _, _ in
            completeStartupRecoveryIfPaneIsStable()
        }
        .task(id: centerAgentAvailabilityTaskID) {
            await loadCenterAgentAvailability()
        }
        .background(theme.color("bg-1"))
    }

    static func showsLegacyRightSidebarReveal(
        rightPaneRailExists: Bool,
        rightPaneVisible: Bool,
        rightPaneStartupSuppressed: Bool = false
    ) -> Bool {
        !rightPaneRailExists && !rightPaneVisible && !rightPaneStartupSuppressed
    }

    private func completeStartupRecoveryIfPaneIsStable() {
        guard state.tabs.hasLoaded else { return }
        let composition = state.centerTabComposition(
            focusedWorktreeID: worktree.id,
            sharedSessionOwner: sharedSessionOwner
        )
        guard Self.shouldCompleteStartupRecoveryForCenterPane(
            activeTab: composition.activeTab,
            readyKey: startupRecoveryReadyKey,
            currentKey: startupRecoveryActiveKey
        ) else { return }
        state.completeStartupRecovery(rightPaneReady: rightPaneStartupRecoveryReady)
    }

    private var rightPaneStartupRecoveryReady: Bool {
        guard !rightPaneStartupSuppressed else { return false }
        let rightPaneState = state.rightPaneStore.activeState(worktreeId: worktree.id)
        return Self.shouldCompleteStartupRecoveryForRightPane(
            isRightPaneMounted: hasRightPaneRail || effectiveRightPaneVisible,
            hasLoadedSnapshot: rightPaneState?.hasLoadedSnapshot ?? false,
            isLoading: rightPaneState?.loading ?? false,
            ggStackLoadState: rightPaneState?.ggStackLoadState ?? .inactive,
            ggAvailabilityHasProbed: GGAvailability.shared.hasProbed,
            hasCompletedMountRefresh: state.hasCompletedStartupRightPaneRefresh(for: worktree.id)
        )
    }

    static func shouldCompleteStartupRecoveryForRightPane(
        isRightPaneMounted: Bool,
        hasLoadedSnapshot: Bool,
        isLoading: Bool,
        ggStackLoadState: GGStackLoadState,
        ggAvailabilityHasProbed: Bool,
        hasCompletedMountRefresh: Bool = true
    ) -> Bool {
        !isRightPaneMounted || (hasCompletedMountRefresh && hasLoadedSnapshot && !isLoading && ggAvailabilityHasProbed && ggStackLoadState != .loading)
    }

    static func shouldCompleteStartupRecoveryForCenterPane(
        activeTab: Tab?,
        readyKey: String?,
        currentKey: String?
    ) -> Bool {
        StartupRecoveryPaneCompletionPolicy.shouldComplete(activeTab: activeTab) || (readyKey != nil && readyKey == currentKey)
    }

    static func shouldCompleteGGSplitStartupRecoveryWhenUnavailable(
        hasLoadedSnapshot: Bool,
        ggStackLoadState: GGStackLoadState,
        ggAvailabilityHasProbed: Bool
    ) -> Bool {
        hasLoadedSnapshot && ggAvailabilityHasProbed && ggStackLoadState != .loading
    }

    private func completeStartupRecoveryIfActive(_ tabID: TabID) {
        guard state.selectedWorktreeId == worktree.id else { return }
        let composition = state.centerTabComposition(
            focusedWorktreeID: worktree.id,
            sharedSessionOwner: sharedSessionOwner
        )
        guard composition.activeId == tabID else { return }
        startupRecoveryReadyKey = startupRecoveryActiveKey
        state.completeStartupRecovery(rightPaneReady: rightPaneStartupRecoveryReady)
    }

    private var startupRecoveryActiveKey: String? {
        let composition = state.centerTabComposition(
            focusedWorktreeID: worktree.id,
            sharedSessionOwner: sharedSessionOwner
        )
        return Self.startupRecoveryActiveKey(
            activeTab: composition.activeTab,
            rightPaneState: state.rightPaneStore.activeState(worktreeId: worktree.id)
        )
    }

    static func startupRecoveryActiveKey(activeTab: Tab?, rightPaneState: RightPaneState?) -> String? {
        guard let activeTab else { return nil }
        let loadKey: String
        switch activeTab {
        case .draftCommit, .reviewChanges, .reviewPR, .ggSplitCommit:
            loadKey = rightPaneState.map(ReviewChangesLoadKey.fingerprint) ?? "no-right-pane-state"
        default:
            loadKey = "tab"
        }
        return [activeTab.id, loadKey].joined(separator: "\u{0}")
    }

    private var rightPaneActivationKey: String {
        "\(worktree.id)\u{0000}\(worktree.branch)\u{0000}\(state.config.worktrees.baseBranch)\u{0000}\(state.config.changes.comparisonMode.rawValue)"
    }

    @discardableResult
    private func activateRightPaneStateForCenterTab() -> RightPaneState {
        state.rightPaneStore.state(
            for: worktree,
            baseBranch: state.config.worktrees.baseBranch,
            comparisonMode: state.config.changes.comparisonMode
        )
    }

    private func runActivityInput(for worktree: Worktree) -> RunActivityInput {
        let records = state.runRecords.records(worktreeID: worktree.id)
        return RunActivityInput(
            records: records,
            failures: state.runScriptFailures(in: worktree.id),
            liveTerminalKeys: Set(records.filter(\.status.isActive).map(\.scriptKey).filter {
                state.runningScriptTab(scriptKey: $0, worktreeID: worktree.id) != nil
            }),
            reportRunIDs: Set(records.map(\.id).filter { state.runHistory.hasReport(worktreeID: worktree.id, runID: $0) })
        )
    }

    private func openTerminal() {
        Task { @MainActor in
            if let checkout = selectedCheckoutForSharedOwner {
                _ = try? await state.openWorkspaceCheckoutTerminalTab(checkout)
            } else {
                _ = try? await state.openTerminalTabPreparingRemoteZmxIfNeeded(for: worktree)
            }
        }
    }

    private func openWebPreview() {
        guard let checkout = selectedCheckoutForSharedOwner else { return }
        let owner = SessionOwnerID.workspaceCheckout(checkout.id, checkout.executionLocation)
        let tab = state.tabs.openWebPreview(owner: owner)
        state.activateComposedCenterTab(
            worktreeID: worktree.id,
            sharedSessionOwner: owner,
            tabID: tab.id
        )
    }

    private var selectedCheckoutForSharedOwner: WorkspaceCheckout? {
        guard let sharedSessionOwner,
              case .workspaceCheckout(let checkoutID, _) = sharedSessionOwner,
              let checkout = state.selectedWorkspaceCheckout,
              checkout.id == checkoutID
        else { return nil }
        return checkout
    }

    private var centerAgentAvailability: AgentAvailabilityState {
        if let checkout = selectedCheckoutForSharedOwner {
            return state.agentAvailability(
                worktreePath: URL(fileURLWithPath: checkout.rootPath),
                executionTarget: checkout.executionLocation.agentExecutionTarget
            )
        }
        return state.agentAvailability(for: worktree)
    }

    private var composerExecutionTarget: AgentExecutionTarget {
        if let checkout = selectedCheckoutForSharedOwner {
            return checkout.executionLocation.agentExecutionTarget
        }
        return state.agentExecutionTarget(for: worktree)
    }

    private var centerAgentAvailabilityTaskID: String {
        if let checkout = selectedCheckoutForSharedOwner {
            let root = URL(fileURLWithPath: checkout.rootPath)
            let generation = state.agentAvailabilityGeneration(
                worktreePath: root,
                executionTarget: checkout.executionLocation.agentExecutionTarget
            )
            return "\(checkout.executionLocation.identityComponent)\u{0000}\(root.path)\u{0000}\(generation)"
        }
        return "\(worktree.id)\u{0000}\(state.agentExecutionTarget(for: worktree))\u{0000}\(state.agentAvailabilityGeneration(for: worktree))"
    }

    private func loadCenterAgentAvailability(force: Bool = false) async {
        if let checkout = selectedCheckoutForSharedOwner {
            await state.loadAgentAvailability(
                worktreePath: URL(fileURLWithPath: checkout.rootPath),
                executionTarget: checkout.executionLocation.agentExecutionTarget,
                force: force
            )
        } else {
            await state.loadAgentAvailability(for: worktree, force: force)
        }
    }
}
