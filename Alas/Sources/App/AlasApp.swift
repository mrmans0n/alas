import AppKit
import SwiftUI

@main
struct AlasApp: App {
    @NSApplicationDelegateAdaptor(AlasApplicationDelegate.self) private var appDelegate
    @State private var state: AppState
    @State private var editorCommandAvailability = EditorCommandAvailability.shared
    @State private var fullScreenMenu = FullScreenMenuState()

    private static var isRunningUnitTests: Bool { AppState.isRunningUnitTests }

    /// Held for the app's life; the kernel releases it when the app exits.
    @MainActor private static var dataDirectoryLock: DataDirectoryLock?

    /// Takes the data directory's lock, or says who holds it and quits:
    /// the app never attaches to a running host nor stops it.
    @MainActor private static func takeDataDirectoryLock() {
        do {
            dataDirectoryLock = try DataDirectoryLock.acquire()
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            switch error {
            case .held:
                alert.messageText = "Alas is already running for this data directory"
                alert.informativeText = "\(error.localizedDescription) Quit it, then open Alas again."
            case .unavailable:
                // No other process to quit: the directory itself is the problem.
                alert.messageText = "Alas cannot use its data directory"
                alert.informativeText = "\(error.localizedDescription) Check that \(Paths.appSupportRoot.path) is writable."
            }
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            exit(0)
        }
    }

    init() {
        PlatformServices.install()
        // Applies the AppKit menu-crash workaround on the affected OS, and
        // is a no-op everywhere else; see SystemMenuItems.swift.
        AppKitMenuInjection.applyOptOut()
        #if DEBUG
        DesignCaptureBridge.install()
        #endif
        let appState: AppState
        if Self.isRunningUnitTests {
            appState = AppState()
        } else {
            // Before any state is read: one process writes a data directory
            // at a time, and a running `alas-host` keeps it.
            Self.takeDataDirectoryLock()
            try? WorkspaceEditJournal().cleanSuccessfulRecords(retaining: [])
            let recovery = StartupRecovery()
            appState = AppState(restoreActiveTabsOnStartup: !recovery.begin())
            AlasTerminationCoordinator.shared.finish = recovery.finish
            ACPDictationShortcutMonitor.install { [weak appState] in appState?.binding(for: .dictate) }
        }
        _state = State(initialValue: appState)
        #if DEBUG
        MainActor.assumeIsolated { DesignCaptureBridge.state = appState }
        #endif
        BundledFontRegistrar.registerFonts()
        // Refresh Gatekeeper cache when the user returns from System Settings
        // after granting permission to a blocked LSP binary.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                GatekeeperAssessor.shared.invalidateAll()
            }
        }
        if Self.isRunningUnitTests {
            NSApplication.shared.setActivationPolicy(.accessory)
            NSWindow.allowsAutomaticWindowTabbing = false
            NSAnimationContext.current.duration = 0
            NSAnimationContext.current.allowsImplicitAnimation = false
        }
    }

    var body: some Scene {
        Window("Alas", id: "main") {
            if Self.isRunningUnitTests {
                Color.clear
                    .frame(width: 1, height: 1)
                    .onAppear { Self.hideTestHostWindows() }
            } else {
                RootView(state: state)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 1320, height: 820)
        .commands {
            appCommands
            EditorCommands(availability: editorCommandAvailability)
            FindCommands(state: state)
        }

        Window("Settings", id: "settings") {
            SettingsWindow(state: state)
                .environment(\.designScale, .resolved(for: state.config.density))
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 880, height: 580)

        WindowGroup("Project VM Base", id: ProjectVMBaseWindow.sceneID, for: ProjectVMBaseWindow.Target.self) { $target in
            if let target {
                ProjectVMBaseWindow(state: state, target: target)
                    .environment(\.designScale, .resolved(for: state.config.density))
                    .environment(\.theme, state.themeStore.current)
            }
        }
        .defaultSize(width: 900, height: 660)
        .commandsRemoved()

        Window("Commit Prompt", id: "commit-prompt-editor") {
            CommitPromptEditorWindow(state: state)
                .environment(\.designScale, .resolved(for: state.config.density))
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 720, height: 560)

        Window("Review Request Prompt", id: "review-request-prompt-editor") {
            ReviewRequestPromptEditorWindow(state: state)
                .environment(\.designScale, .resolved(for: state.config.density))
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 720, height: 560)

        Window("Code Review Prompt", id: "code-review-prompt-editor") {
            CodeReviewPromptEditorWindow(state: state)
                .environment(\.designScale, .resolved(for: state.config.density))
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 720, height: 560)

        Window("Merge: Resolve All Prompt", id: "merge-bulk-prompt-editor") {
            MergeBulkResolvePromptEditorWindow(state: state)
                .environment(\.designScale, .resolved(for: state.config.density))
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 720, height: 560)

        Window("Merge: Single-File Prompt", id: "merge-single-prompt-editor") {
            MergeSingleResolvePromptEditorWindow(state: state)
                .environment(\.designScale, .resolved(for: state.config.density))
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 720, height: 560)
    }

    @MainActor
    private static func hideTestHostWindows() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            NSApplication.shared.windows.forEach { window in
                window.disableSnapshotRestoration()
                window.orderOut(nil)
            }
        }
    }

    /// Launch Agent and its chat variant: a covering peer worktree opens its
    /// host's New Session sheet instead of the local launcher.
    private var canLaunchAgent: Bool {
        state.peerCoversCenterPane
            ? state.nativePeerSessions?.canBeginNewSession == true
            : state.hasSessionTarget
    }

    @CommandsBuilder
    private var appCommands: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New File…") {
                NotificationCenter.default.post(name: .alasNewFile, object: nil)
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(state.peerCoversCenterPane && !state.canCreatePeerHostFile)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") {
                NotificationCenter.default.post(name: .alasSaveActiveTab, object: nil)
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!state.hasActiveEditorTab && !state.hasOpenPeerHostFile)
            Button("Save As…") {
                NotificationCenter.default.post(name: .alasSaveActiveTabAs, object: nil)
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(!state.hasActiveEditorTab)
            Button("Save All") {
                NotificationCenter.default.post(name: .alasSaveAllTabs, object: nil)
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(!state.hasAnyDirtyEditorTab && state.nativePeerSessions?.hasUnsavedHostFiles != true)
            Divider()
            Button("Revert") {
                NotificationCenter.default.post(name: .alasRevertActiveTab, object: nil)
            }
            .disabled(!state.hasActiveEditorTab && !state.hasOpenPeerHostFile)
            Divider()
            Button("Rename File…") {
                NotificationCenter.default.post(name: .alasRenameActiveFile, object: nil)
            }
            .disabled(!state.hasActiveEditorTab && !state.canRenamePeerHostFile)
        }
        Group {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    NotificationCenter.default.post(name: .alasOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    Task { await state.updates.checkManually() }
                }
                Divider()
                Button(AppQuitAction.terminateSessionsTitle) {
                    AppQuitAction.quitAfterTerminatingSessions(
                        terminateSessions: { state.terminateAllTerminalSessions() }
                    )
                }
                .keyboardShortcut(
                    AppQuitAction.terminateSessionsShortcutKey,
                    modifiers: AppQuitAction.terminateSessionsShortcutModifiers
                )
            }
            CommandGroup(before: .help) {
                Button("What's New…") { state.whatsNew.showLatest() }
                    .disabled(!state.whatsNew.hasLatest)
            }
        }
        CommandMenu("Spaces") {
            Button("Select Space 1") {
                _ = state.switchToSpace(atOneBasedIndex: 1)
            }
            .keyboardShortcut("1", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 1)
            Button("Select Space 2") {
                _ = state.switchToSpace(atOneBasedIndex: 2)
            }
            .keyboardShortcut("2", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 2)
            Button("Select Space 3") {
                _ = state.switchToSpace(atOneBasedIndex: 3)
            }
            .keyboardShortcut("3", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 3)
            Button("Select Space 4") {
                _ = state.switchToSpace(atOneBasedIndex: 4)
            }
            .keyboardShortcut("4", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 4)
            Button("Select Space 5") {
                _ = state.switchToSpace(atOneBasedIndex: 5)
            }
            .keyboardShortcut("5", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 5)
            Button("Select Space 6") {
                _ = state.switchToSpace(atOneBasedIndex: 6)
            }
            .keyboardShortcut("6", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 6)
            Button("Select Space 7") {
                _ = state.switchToSpace(atOneBasedIndex: 7)
            }
            .keyboardShortcut("7", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 7)
            Button("Select Space 8") {
                _ = state.switchToSpace(atOneBasedIndex: 8)
            }
            .keyboardShortcut("8", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 8)
            Button("Select Space 9") {
                _ = state.switchToSpace(atOneBasedIndex: 9)
            }
            .keyboardShortcut("9", modifiers: [.command, .option])
            .disabled(state.sidebarPages.count < 9)
            Divider()
            Button("Edit Spaces…") {
                state.pendingSettingsSection = .spaces
                NotificationCenter.default.post(name: .alasOpenSettings, object: SettingsSection.spaces)
            }
        }
        CommandGroup(after: .toolbar) {
            Button("Toggle Sidebar") {
                NotificationCenter.default.post(name: .alasToggleSidebar, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .toggleSidebar))
            Button("Toggle Right Sidebar") {
                NotificationCenter.default.post(name: .alasToggleRightPane, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .toggleRightPane))
            Button("Right Sidebar: Changes") {
                NotificationCenter.default.post(name: .alasSelectRightPaneTab,
                                                object: RightPaneTab.changes.rawValue)
            }
            .keyboardShortcut(state.shortcut(for: .rightPaneChangesTab))
            Button("Right Sidebar: Files") {
                NotificationCenter.default.post(name: .alasSelectRightPaneTab,
                                                object: RightPaneTab.files.rawValue)
            }
            .keyboardShortcut(state.shortcut(for: .rightPaneFilesTab))
            Button("Right Sidebar: Agent") {
                NotificationCenter.default.post(name: .alasSelectRightPaneTab,
                                                object: RightPaneTab.agent.rawValue)
            }
            .keyboardShortcut(state.shortcut(for: .rightPaneAgentTab))
            Button("Right Sidebar: Run") {
                NotificationCenter.default.post(name: .alasSelectRightPaneTab,
                                                object: RightPaneTab.run.rawValue)
            }
            .keyboardShortcut(state.shortcut(for: .rightPaneRunTab))
            Button("Right Sidebar: Schedules") {
                NotificationCenter.default.post(name: .alasSelectRightPaneTab,
                                                object: RightPaneTab.schedules.rawValue)
            }
            .keyboardShortcut(state.shortcut(for: .rightPaneSchedulesTab))
            Button("New Terminal Tab") {
                NotificationCenter.default.post(name: .alasNewTerminalTab, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .newTerminalTab))
            Button("Launch Agent…") {
                NotificationCenter.default.post(name: .alasOpenAgentLauncher,
                                                object: AgentLauncherRequest.picker)
            }
            .keyboardShortcut(state.shortcut(for: .launchAgent))
            .disabled(!canLaunchAgent)
            Button("Launch Agent in Chat…") {
                NotificationCenter.default.post(name: .alasOpenAgentLauncher,
                                                object: AgentLauncherRequest.locked(.acp))
            }
            .keyboardShortcut(state.shortcut(for: .launchAgentInChat))
            .disabled(!canLaunchAgent)
            Button("Launch Agent in Terminal…") {
                NotificationCenter.default.post(name: .alasOpenAgentLauncher,
                                                object: AgentLauncherRequest.locked(.terminal))
            }
            .keyboardShortcut(state.shortcut(for: .launchAgentInTerminal))
            .disabled(!state.hasSessionTarget || state.peerCoversCenterPane)
            Button("Close Tab") {
                NotificationCenter.default.post(name: .alasCloseTab, object: nil)
            }
            .keyboardShortcut("w", modifiers: .command)
            Button("Reopen Closed Tab") {
                NotificationCenter.default.post(name: .alasReopenClosedTab, object: nil)
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!state.canReopenClosedTab || state.peerCoversCenterPane)
            Divider()
            Button("Select Previous Tab") {
                NotificationCenter.default.post(
                    name: .alasActivateAdjacentTab,
                    object: CenterTabNavigationDirection.previous
                )
            }
            .keyboardShortcut(state.shortcut(for: .selectPreviousTab))
            Button("Select Next Tab") {
                NotificationCenter.default.post(
                    name: .alasActivateAdjacentTab,
                    object: CenterTabNavigationDirection.next
                )
            }
            .keyboardShortcut(state.shortcut(for: .selectNextTab))
            Divider()
            Button("Select Tab 1") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 1)
            }
            .keyboardShortcut("1", modifiers: .command)
            Button("Select Tab 2") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 2)
            }
            .keyboardShortcut("2", modifiers: .command)
            Button("Select Tab 3") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 3)
            }
            .keyboardShortcut("3", modifiers: .command)
            Button("Select Tab 4") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 4)
            }
            .keyboardShortcut("4", modifiers: .command)
            Button("Select Tab 5") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 5)
            }
            .keyboardShortcut("5", modifiers: .command)
            Button("Select Tab 6") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 6)
            }
            .keyboardShortcut("6", modifiers: .command)
            Button("Select Tab 7") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 7)
            }
            .keyboardShortcut("7", modifiers: .command)
            Button("Select Tab 8") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 8)
            }
            .keyboardShortcut("8", modifiers: .command)
            Button("Select Tab 9") {
                NotificationCenter.default.post(name: .alasActivateTabByNumber, object: 9)
            }
            .keyboardShortcut("9", modifiers: .command)
        }
        CommandMenu("Projects") {
            Button("Create Project…") {
                NotificationCenter.default.post(name: .alasCreateProject, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .createProject))
            Button("New Worktree…") {
                NotificationCenter.default.post(name: .alasNewWorktree, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .newWorktree))
            .disabled(state.peerCoversCenterPane
                ? state.nativePeerSessions?.canBeginNewSession != true
                : state.worktreeProjects.isEmpty)
            Button("Focus Main Worktree") {
                NotificationCenter.default.post(name: .alasFocusMainWorktree, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .focusMainWorktree))
            .disabled(!state.canFocusMainWorktreeForCurrentProject)
            Button("Switch Repository…") {
                NotificationCenter.default.post(name: .alasOpenRepoSelector, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .switchRepository))
            Button("Review Worktree…") {
                NotificationCenter.default.post(name: .alasOpenReviewPalette, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .openReviewPalette))
            .disabled(!state.canOpenReviewPalette)
            Button("Run Script…") {
                NotificationCenter.default.post(name: .alasOpenRunScriptPalette, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .runScript))
            .disabled(state.peerCoversCenterPane ? !state.peerServesRuns : state.userProjects.isEmpty)
            Divider()
            Button("Refresh Worktrees") {
                NotificationCenter.default.post(name: .alasRefreshWorktrees, object: nil)
            }
            .disabled(state.userProjects.isEmpty)
        }
        CommandMenu("Terminal") {
            Button("Split Right") {
                NotificationCenter.default.post(name: .alasSplitRight, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .splitTerminalRight))
            Button("Split Down") {
                NotificationCenter.default.post(name: .alasSplitDown, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .splitTerminalDown))
            Button("Close Pane") {
                NotificationCenter.default.post(name: .alasCloseTab, object: nil)
            }
            Divider()
            Button("Focus Pane Left") {
                NotificationCenter.default.post(name: .alasFocusPaneLeft, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .focusPaneLeft))
            Button("Focus Pane Right") {
                NotificationCenter.default.post(name: .alasFocusPaneRight, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .focusPaneRight))
            Button("Focus Pane Up") {
                NotificationCenter.default.post(name: .alasFocusPaneUp, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .focusPaneUp))
            Button("Focus Pane Down") {
                NotificationCenter.default.post(name: .alasFocusPaneDown, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .focusPaneDown))
            Divider()
            Button("Resize Pane Left") {
                NotificationCenter.default.post(name: .alasResizePaneLeft, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .resizePaneLeft))
            Button("Resize Pane Right") {
                NotificationCenter.default.post(name: .alasResizePaneRight, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .resizePaneRight))
            Button("Resize Pane Up") {
                NotificationCenter.default.post(name: .alasResizePaneUp, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .resizePaneUp))
            Button("Resize Pane Down") {
                NotificationCenter.default.post(name: .alasResizePaneDown, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .resizePaneDown))
            Divider()
            Button("Terminate All Terminal Sessions") {
                NotificationCenter.default.post(name: .alasTerminateAllTerminals, object: nil)
            }
        }
        CommandGroup(after: .toolbar) {
            Divider()
            let pluginTabs = state.pluginTabContributions()
            let pluginCommands = state.pluginCommands(.menubar, projectID: state.selectedPluginProjectID)
            // Always present, so View keeps the same item count when plugins start or stop.
            // Inserting into an open menu crashes AppKit on macOS 26; see `AppKitMenuInjection`.
            Menu("Plugins") {
                ForEach(pluginTabs) { tab in
                    Button(tab.title) { state.openPluginTab(tab) }
                }
                if !pluginTabs.isEmpty, !pluginCommands.isEmpty { Divider() }
                PluginCommandButtons(items: pluginCommands) { state.runPluginCommand($0, slot: .menubar) }
            }
            .disabled(pluginTabs.isEmpty && pluginCommands.isEmpty)
            Divider()
            Button("Increase Font Size") {
                NSApp.sendAction(#selector(FontSizeResponder.increaseFontSize(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(state.shortcut(for: .increaseFontSize))
            Button("Decrease Font Size") {
                NSApp.sendAction(#selector(FontSizeResponder.decreaseFontSize(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(state.shortcut(for: .decreaseFontSize))
            Button("Reset Font Size") {
                NSApp.sendAction(#selector(FontSizeResponder.resetFontSize(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(state.shortcut(for: .resetFontSize))
            if AppKitMenuInjection.isAffectedOS {
                Divider()
                Button(SystemMenuItems.fullScreenTitle(isFullScreen: fullScreenMenu.isKeyWindowFullScreen)) {
                    SystemMenuItems.toggleFullScreen()
                }
                .keyboardShortcut(SystemMenuItems.fullScreenShortcut)
            }
        }
        #if DEBUG
        CommandMenu("Debug") {
            Button("Memory Report…") {
                openMemoryReport(state: state)
            }
            .keyboardShortcut("M", modifiers: [.command, .shift, .control])
            Button("Plugins…") {
                PluginsWindowController.shared.show(state: state)
            }
        }
        #endif
    }
}

private struct FindCommands: Commands {
    let state: AppState
    @FocusedValue(\.reviewFind) private var reviewFind

    private var canFindInEditor: Bool { state.hasActiveCodeEditorTab || state.hasOpenPeerHostFile }
    private var canFind: Bool { reviewFind != nil || canFindInEditor }

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("Search Files…") {
                NotificationCenter.default.post(name: .alasOpenSearch, object: nil)
            }
            .keyboardShortcut(state.shortcut(for: .searchFiles))
            // A covering peer worktree is searched on its host, when it serves that.
            .disabled(state.peerCoversCenterPane && state.nativePeerSessions?.hostSearchTarget == nil)
            Divider()
            Button("Split Selection into Lines") {
                NSApp.sendAction(#selector(CodeTextView.splitSelectionIntoLines(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(state.shortcut(for: .splitSelectionIntoLines))
            .disabled(!canFindInEditor)
            Divider()
            Button("Find") { perform(.showFind) }
                .keyboardShortcut(state.shortcut(for: .findAndReplace))
                .disabled(!canFind)
            Button("Find and Replace") { perform(.showReplace) }
                .keyboardShortcut(state.shortcut(for: .replaceInEditor))
                .disabled(reviewFind != nil || !canFindInEditor)
            Button("Find Next") { perform(.findNext) }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!canFind)
            Button("Find Previous") { perform(.findPrevious) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!canFind)
            if AppKitMenuInjection.isAffectedOS {
                Divider()
                Button(SystemMenuItems.emojiAndSymbolsTitle) {
                    SystemMenuItems.showEmojiAndSymbols()
                }
                .keyboardShortcut(SystemMenuItems.emojiAndSymbolsShortcut)
            }
        }
    }

    private func perform(_ request: EditorFindRequest) {
        if let reviewFind, request != .showReplace {
            reviewFind.perform(request)
        } else {
            NotificationCenter.default.post(name: .alasShowFindReplace, object: request)
        }
    }
}

#if DEBUG
/// Design captures open dialogs without clicking: scripts/design/capture.sh
/// posts this distributed notification with a dialog name, and the bridge
/// reposts the app's own notification for it. Debug builds only.
enum DesignCaptureBridge {
    static let notification = Notification.Name("io.nlopez.alas.dev.capture.open")
    @MainActor static weak var state: AppState?

    /// Only an instance capture.sh launched on a demo profile may react; every other
    /// Debug instance also receives the distributed notification and must ignore it.
    static var isCaptureInstance: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["ALAS_DESIGN_CAPTURE"] == "1" && env["ALAS_APP_SUPPORT_DIR"] != nil
    }

    static func install() {
        guard isCaptureInstance else { return }
        DistributedNotificationCenter.default().addObserver(
            forName: notification, object: nil, queue: .main
        ) { note in
            guard let target = note.object as? String else { return }
            if target.hasPrefix("plugin-") {
                Task { @MainActor in
                    guard let state else { return }
                    await DesignCapturePlugins.open(target, state: state)
                }
            } else if target.hasPrefix("settings:") {
                let section = SettingsSection(rawValue: String(target.dropFirst("settings:".count)))
                if section == .plugins {
                    // The pane lists nothing until plugins run, so start the demo ones first.
                    Task { @MainActor in
                        if let state { await DesignCapturePlugins.start(state: state) }
                        NotificationCenter.default.post(name: .alasOpenSettings, object: section)
                    }
                } else {
                    NotificationCenter.default.post(name: .alasOpenSettings, object: section)
                }
            } else if target == "gg-inbox" || target == "gg-landing" {
                openGGTab(target)
            } else if target.hasPrefix("peer-") {
                openPeerView(target)
            } else if target.hasPrefix("snapshot:") {
                let directory = String(target.dropFirst("snapshot:".count))
                MainActor.assumeIsolated { DesignCaptureCode.snapshotWindows(to: directory) }
            } else if DesignCaptureSidebar.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureSidebar.open(target, state: state) } }
            } else if DesignCaptureWorkspace.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureWorkspace.open(target, state: state) } }
            } else if DesignCaptureAgentBadges.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureAgentBadges.open(target, state: state) } }
            } else if DesignCaptureVM.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureVM.open(target, state: state) } }
            } else if DesignCaptureDevices.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureDevices.open(target, state: state) } }
            } else if DesignCaptureLeftovers.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureLeftovers.open(target, state: state) } }
            } else if DesignCaptureAttention.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureAttention.shared.open(target, state: state) } }
            } else if DesignCaptureReview.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureReview.shared.open(target, state: state) } }
            } else if DesignCaptureDiff.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureDiff.open(target, state: state) } }
            } else if DesignCaptureUpdates.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureUpdates.open(target, state: state) } }
            } else if DesignCaptureCode.targets.contains(target) {
                MainActor.assumeIsolated { if let state { DesignCaptureCode.open(target, state: state) } }
            } else if let name = localNotification(for: target) {
                NotificationCenter.default.post(name: name, object: nil)
            }
        }
    }

    /// Opens a gg tab on the demo project once the scripted gg has been probed,
    /// so the inbox never captures its "checking gg" state.
    private static func openGGTab(_ target: String) {
        Task { @MainActor in
            guard let state else { return }
            let deadline = Date().addingTimeInterval(30)
            while !GGAvailability.shared.hasProbed || state.projects.isEmpty {
                guard Date() < deadline else { return }
                try? await Task.sleep(for: .milliseconds(200))
            }
            let projectId = state.projects[0].id
            if target == "gg-inbox" {
                state.openGGInbox(projectId: projectId)
            } else {
                seedGGLanding(state: state, projectId: projectId)
                state.openGGLanding(projectId: projectId)
            }
        }
    }

    @MainActor private static var demoPeer: DesignCaptureDemoPeer?

    /// Installs the scripted paired Macs once; later calls are no-ops.
    @MainActor static func installDemoPeer(state: AppState, sidebarVariants: Bool = false) {
        guard state.nativePeerSessions == nil else { return }
        let peer = DesignCaptureDemoPeer()
        peer.sidebarVariants = sidebarVariants
        let client = peer.makeClient { send in
            NativePeerConsoles(
                send: send,
                supportsConsoles: { _ in true },
                supportsTerminate: { _ in true },
                supportsOpen: { _ in true },
                makeSurface: { [weak state] executable, args, onExit in
                    guard let state else { throw CancellationError() }
                    return try state.terminal.makeTransientSurface(
                        cfg: state.config.terminal, theme: state.themeStore.current,
                        executable: executable, args: args, onExit: onExit
                    )
                }
            )
        }
        demoPeer = peer
        state.installNativePeerSessionsForTesting(client)
        client.start()
        peer.bringOnline()
    }

    /// Installs the scripted paired Macs (see `DesignCaptureDemoPeer`) and opens
    /// one of their views through the entry points the sidebar uses.
    private static func openPeerView(_ target: String) {
        Task { @MainActor in
            guard let state else { return }
            let deadline = Date().addingTimeInterval(30)
            while state.projects.isEmpty {
                guard Date() < deadline else { return }
                try? await Task.sleep(for: .milliseconds(200))
            }
            installDemoPeer(state: state)
            guard let client = state.nativePeerSessions else { return }
            @MainActor func eventually(_ condition: @MainActor () -> Bool) async {
                let limit = Date().addingTimeInterval(20)
                while !condition(), Date() < limit { try? await Task.sleep(for: .milliseconds(200)) }
            }
            let studio = DesignCaptureDemoPeer.studio.serverId
            func federated(_ id: String) -> String { RemoteFederatedSessionID.compose(serverId: studio, sessionId: id) }
            await eventually { client.snapshot.groups.flatMap(\.sessions).count >= 4 }
            switch target {
            case "peer-session", "peer-diff", "peer-file", "peer-new-session":
                client.select(federated("invoice"))
                await eventually { client.transcript?.messages.isEmpty == false }
                if target == "peer-diff" {
                    _ = client.openDocumentTab(.diff(path: "src/billing/Invoice.swift", stage: .unstaged))
                } else if target == "peer-file" {
                    _ = client.openDocumentTab(.file(path: "src/billing/InvoiceExporter.swift"))
                } else if target == "peer-new-session", let selection = client.selectedWorktree {
                    client.beginNewSession(in: selection)
                }
            case "peer-permission":
                client.select(federated("retry"))
            case "peer-console":
                await eventually { client.consoles?.consoles[studio]?.isEmpty == false }
                client.selectConsole(serverId: studio, consoleId: "demo-console-tests")
            default:
                break
            }
        }
    }

    /// A landing in progress for the invoice-export stack: two entries merged,
    /// the third waiting on approval, the fourth pending. The events are the
    /// ones `gg land --jsonl` emits; nothing is run.
    @MainActor
    private static func seedGGLanding(state: AppState, projectId: String) {
        guard let worktree = state.projectsManager.visibleWorktrees(projectId: projectId)
            .first(where: { $0.branch == "feat/invoice-export" })
        else { return }
        let titles = [
            "feat(billing): add CSV export for invoices",
            "feat(billing): stream large exports to disk",
            "feat(web): export button on the invoice list",
            "docs: describe the export format",
        ]
        let rows = titles.enumerated().map { index, title in
            GGLandingRow(
                position: index + 1, title: title, ggId: "c-invoi\(String(format: "%02d", index + 1))",
                prNumber: 412 + index
            )
        }
        let seed = GGLandingSession.Seed(
            projectId: projectId, worktreeId: worktree.id, stack: "invoice-export",
            base: "main", target: "4", rows: rows
        )
        let store = GGLandingStore.shared
        guard store.begin(seed, now: Date().addingTimeInterval(-512)) else { return }
        store.receive(.start(stack: "invoice-export", base: "main", totalEntries: rows.count), projectId: projectId)
        for row in rows.prefix(2) {
            store.receive(
                .entry(GGLandedEntry(
                    position: row.position, sha: nil, title: row.title, ggId: row.ggId,
                    prNumber: row.prNumber, action: "merged"
                )),
                projectId: projectId
            )
        }
        store.receive(
            .wait(GGLandWait(
                position: 3, prNumber: 414, phase: .readiness, poll: 17, elapsedSeconds: 94,
                ciStatus: "success", approved: false, mergeTrainStatus: nil, mergeTrainPosition: nil,
                pipelineRunning: nil, error: nil
            )),
            projectId: projectId
        )
    }

    static func localNotification(for target: String) -> Notification.Name? {
        switch target {
        case "new-project": .alasCreateProject
        case "new-worktree": .alasNewWorktree
        case "repo-selector": .alasOpenRepoSelector
        case "review-target": .alasOpenReviewPalette
        case "run-script": .alasOpenRunScriptPalette
        case "agent-launcher": .alasOpenAgentLauncher
        case "file-search": .alasOpenSearch
        case "settings": .alasOpenSettings
        default: nil
        }
    }
}
#endif
