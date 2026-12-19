import AlasComputerUseKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension EnvironmentValues {
    /// True when the chat tab draws a material behind the transcript, so
    /// chat surfaces must leave their background clear instead of painting
    /// the opaque theme gradient.
    @Entry var acpChatBackgroundIsMaterial = false
}

struct ACPStartupErrorPresentation: Equatable {
    let title: String
    let diagnostic: String?
    let details: String

    /// `setupMessage` is the agent's own account of a setup problem, such as
    /// a settings file it refused, shown when stderr says nothing. A session
    /// another process holds shows only the agent's account of where.
    /// `following` says Alas shows a held session's history read-only.
    init?(error: String, agentDisplayName: String?, setupMessage: String? = nil, held: ACPSessionHeld? = nil,
          following: Bool = false) {
        guard error.hasPrefix("ACP session attach failed:") else { return nil }
        let name = agentDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = name.flatMap { $0.isEmpty ? nil : $0 } ?? "Agent"
        title = held == nil ? "\(agent) couldn't start" : "\(agent) session is open elsewhere"
        details = error
        if let held {
            diagnostic = following
                ? held.message + "\nUntil then, Alas shows it read-only and keeps it up to date."
                : held.message
        } else if let separator = error.range(of: "\nstderr:") {
            let stderr = error[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            diagnostic = stderr.isEmpty ? setupMessage : stderr
        } else {
            diagnostic = setupMessage
        }
    }
}

struct ACPTabView: View {
    let sessionId: ACPSession.ID
    let state: AppState
    let worktree: Worktree
    var owner: SessionOwnerID? = nil
    var onOpenPreview: (() -> Void)? = nil
    var onStartupRecoveryReady: () -> Void = {}
    var nextPromptOffer: String? = nil
    var takeNextPromptOffer: () -> String? = { nil }
    var dismissNextPromptOffer: () -> Void = {}
    var onNextPromptStateChange: (NextPromptEligibilitySnapshot.Environment) -> Void = { _ in }
    var nextPromptInputBlocked: () -> Bool = { false }
    @State private var managerRebindingGeneration = 0

    var body: some View {
        Group {
            if let manager = managerForOwnerBoundary {
                ACPManagedTabView(
                    sessionId: sessionId,
                    state: state,
                    worktree: state.worktree(withId: worktree.id) ?? worktree,
                    owner: owner,
                    onOpenPreview: onOpenPreview,
                    onStartupRecoveryReady: onStartupRecoveryReady,
                    manager: manager,
                    nextPromptOffer: nextPromptOffer,
                    takeNextPromptOffer: takeNextPromptOffer,
                    dismissNextPromptOffer: dismissNextPromptOffer,
                    onNextPromptStateChange: onNextPromptStateChange,
                    nextPromptInputBlocked: nextPromptInputBlocked
                )
                .id(ObjectIdentifier(manager))
                .onReceive(manager.projectRebindingReadiness.filter { $0 }) { _ in
                    if managerForOwnerBoundary !== manager {
                        managerRebindingGeneration += 1
                    }
                }
            } else {
                unavailable
            }
        }
        .id(managerRebindingGeneration)
        .background { chatMaterialBackground }
        .environment(\.acpChatBackgroundIsMaterial, chatMaterial != .none)
        .task(id: agentAvailabilityTaskKey) {
            if let checkout = selectedWorkspaceCheckout {
                await state.loadAgentAvailability(
                    worktreePath: URL(fileURLWithPath: checkout.rootPath),
                    executionTarget: checkout.executionLocation.agentExecutionTarget
                )
            } else {
                await state.loadAgentAvailability(for: worktree)
            }
        }
    }

    private var chatMaterial: SidebarMaterialChoice {
        state.config.agents.chatBackgroundMaterial
    }

    /// With `.none` the transcript and connecting placeholder paint their own
    /// opaque gradient, exactly as before materials existed.
    @ViewBuilder
    private var chatMaterialBackground: some View {
        if chatMaterial != .none {
            SidebarMaterialBackground(
                choice: chatMaterial,
                backgroundOpacity: state.config
                    .contentMaterialOverride(forThemeId: state.themeStore.current.id)
                    .chatBackgroundOpacity
            )
        }
    }

    private var agentAvailabilityTaskKey: String {
        if let checkout = selectedWorkspaceCheckout {
            let root = URL(fileURLWithPath: checkout.rootPath)
            let generation = state.agentAvailabilityGeneration(
                worktreePath: root,
                executionTarget: checkout.executionLocation.agentExecutionTarget
            )
            return "\(checkout.executionLocation.identityComponent)\u{0000}\(root.path)\u{0000}\(generation)"
        }
        return "\(worktree.path.path):\(state.agentAvailabilityGeneration(for: worktree))"
    }

    private var selectedWorkspaceCheckout: WorkspaceCheckout? {
        state.workspaceCheckout(for: owner)
    }

    private var managerForOwnerBoundary: ACPSessionManager? {
        state.acpManagerForMountedTab(worktree: worktree, owner: owner)
    }

    private var unavailable: some View {
        VStack {
            Spacer()
            Text("ACP session unavailable").foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ACPManagedTabView: View {
    let sessionId: ACPSession.ID
    let state: AppState
    let worktree: Worktree
    let owner: SessionOwnerID?
    let onOpenPreview: (() -> Void)?
    let onStartupRecoveryReady: () -> Void
    @ObservedObject var manager: ACPSessionManager
    var nextPromptOffer: String? = nil
    var takeNextPromptOffer: () -> String? = { nil }
    var dismissNextPromptOffer: () -> Void = {}
    var onNextPromptStateChange: (NextPromptEligibilitySnapshot.Environment) -> Void = { _ in }
    var nextPromptInputBlocked: () -> Bool = { false }

    var body: some View {
        if let session = manager.placeholderSession(id: sessionId) {
            Group {
                if session.runtimeKind != .v1 {
                    ACPV2PreviewSessionView(session: session, manager: manager, worktree: worktree,
                        agentDisplayName: { state.agent(id: $0)?.displayName ?? $0 },
                        typography: .init(fontFamily: state.config.agents.chatFontFamily, fontSize: state.config.agents.chatFontSize),
                        onNewStandardSession: {
                            if let checkout = state.workspaceCheckout(for: owner) {
                                Task { _ = await state.openWorkspaceCheckoutACPSession(checkout: checkout, agentID: session.agentId) }
                            } else {
                                state.openNewACPSession(agentID: session.agentId, owner: manager.owner, projectId: worktree.projectId)
                            }
                        })
                } else {
            ACPSessionView(
                sessionId: sessionId,
                state: state,
                worktree: worktree,
                owner: owner,
                onOpenPreview: onOpenPreview,
                manager: manager,
                session: session,
                onStartupRecoveryReady: onStartupRecoveryReady,
                transcript: session.transcript,
                summaryCoordinator: state.sessionSummaryCoordinator,
                nextPromptOffer: nextPromptOffer,
                takeNextPromptOffer: takeNextPromptOffer,
                dismissNextPromptOffer: dismissNextPromptOffer,
                onNextPromptStateChange: onNextPromptStateChange,
                nextPromptInputBlocked: nextPromptInputBlocked
            )
                }
            }
            // Refcount this tab's hold on the cached `ACPSession`. When the
            // tab is dismissed (worktree switch, tab close, window close)
            // and no other UI surface still retains the same id, the manager
            // evicts it from `sessions` so its transcript + markdown caches
            // can be reclaimed. Reopening rehydrates from SQLite.
            .onAppear {
                manager.retainSession(id: sessionId)
                manager.markSessionVisible(id: sessionId)
                manager.markChatVisible(id: sessionId)
            }
            .onDisappear {
                manager.unmarkChatVisible(id: sessionId)
                manager.unmarkSessionVisible(id: sessionId)
                manager.releaseSession(id: sessionId)
            }
        } else {
            if manager.isKnownMissingSession(id: sessionId) {
                VStack {
                    Spacer()
                    Text("ACP session unavailable").foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task {
                    onStartupRecoveryReady()
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task {
                        _ = manager.placeholderSession(id: sessionId)
                    }
            }
        }
    }
}

/// Single-column Flow layout (no history sidebar). Transcript scrolls full
/// width; composer floats over the bottom with heavy blur. Setup nudge
/// and lastError banner sit between toolbar and transcript.
private struct ACPSessionView: View {
    let sessionId: ACPSession.ID
    let state: AppState
    let worktree: Worktree
    let owner: SessionOwnerID?
    let onOpenPreview: (() -> Void)?
    let manager: ACPSessionManager
    @ObservedObject var session: ACPSession
    let onStartupRecoveryReady: () -> Void
    /// Observed so the body re-evaluates when pending user action arrives.
    /// `scopeKey(for:)` reads the permission value through this and passes
    /// it down to `ACPMessageList`; otherwise the message list gets a stale
    /// `""` scope and persisted allow/reject_always decisions land under the
    /// wrong key.
    @ObservedObject var transcript: ACPTranscript
    /// Observed so the recap's next action reaches the composer's ghost prompt.
    @ObservedObject var summaryCoordinator: SessionSummaryCoordinator
    var nextPromptOffer: String? = nil
    var takeNextPromptOffer: () -> String? = { nil }
    var dismissNextPromptOffer: () -> Void = {}
    var onNextPromptStateChange: (NextPromptEligibilitySnapshot.Environment) -> Void = { _ in }
    var nextPromptInputBlocked: () -> Bool = { false }
    /// The recap next action the user accepted or dismissed as a ghost prompt.
    @State private var dismissedRecapNextAction: String?
    /// The agent message whose Ship offer the user accepted or dismissed.
    @State private var dismissedShipOfferMessage: UUID?
    @State private var pendingComposerDrops = 0
    /// Global frame of the chat area, side column included; drop zones and
    /// dock sizes are measured against it.
    @State private var sideQuestionSurface: CGRect = .zero
    /// Global pointer location while the `/btw` header is dragged.
    @State private var sideQuestionDrag: CGPoint?
    /// The `/btw` card's draft and collapse state, shared by its three docks.
    @State private var sideQuestionCardState = ACPSideQuestionCardState()
    @State private var adapterInstallStatus: ACPSetupNudgeBanner.Status = .idle
    @State private var updateState: AdapterUpdateState?
    @State private var dismissedLatest: String?
    /// Hides the install nudge for this view only. Never persisted: without
    /// the adapter the tab cannot run, so a lasting dismissal would leave no
    /// way to install it.
    @State private var isSetupNudgeDismissed = false
    /// Update state of the agent CLI itself when Alas detected it on PATH
    /// instead of installing it (omp, opencode, the pi CLI under pi-acp).
    @State private var agentUpdateState: AdapterUpdateState?
    @State private var agentDismissedLatest: String?
    @State private var agentUpdateOwner: ACPDetectedAgentOwner?
    /// A Reinstall from the launch-failure or setup-error banner is running.
    @State private var isReinstallingAdapter = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var composerFocusRequest: Int = 0
    /// The bottom composer's stack (notice banner, background tray, pill),
    /// measured, so the transcript's tail spacer keeps its last row clear.
    @State private var composerStackHeight: CGFloat = 0
    @StateObject private var composerDropRouter = ACPComposerDropRouter()
    @StateObject private var composerActions = ACPComposerActions()

    private var adapterTarget: ACPAdapterTarget {
        guard let host = RemoteHostRegistry.shared.host(forPath: worktree.path.path) else {
            return .local
        }
        return .ssh(host: host)
    }

    private var adapterUpdateKey: ACPAdapterUpdateKey {
        ACPAdapterUpdateKey(target: adapterTarget, agentID: session.agentId)
    }

    private var detectedAgentUpdateKey: ACPAdapterUpdateKey? {
        agentUpdateOwner.map { .detectedCLI(agentID: session.agentId, owner: $0) }
    }

    private var adapterTargetHost: String? {
        guard case .ssh(let host) = adapterTarget else { return nil }
        return host
    }

    var body: some View {
        VStack(spacing: 0) {
            if ACPFirstRunConnectingPolicy.showsChrome(firstRunConnecting: isFirstRunConnecting) {
                ACPToolbar(
                    session: session,
                    manager: manager,
                    agentLookup: { state.agent(id: $0) },
                    state: state,
                    worktree: worktree,
                    sessionSummaryCoordinator: state.sessionSummaryCoordinator,
                    sessionSummariesRequested: sessionSummariesRequested,
                    sessionSummariesRuntimeEnabled: state.sessionSummariesRuntimeEnabled,
                    localTextSupported: state.localTextSupported,
                    localTextModelState: state.localTextModelState,
                    owner: owner,
                    onOpenPreview: onOpenPreview
                )
                adapterBanner()
                repoMCPTrustBanner()
                contextRestoreBanner()
                if let retry = session.retryStatus {
                    retryBanner(retry)
                }
                if let limit = session.usageLimit {
                    usageLimitBanner(limit, resumeAt: session.usageLimitResumeItem?.scheduledAt)
                }
                if !isMirror {
                    ForEach(state.computerUse.pendingApprovals.filter { $0.sessionID == session.id }) { approval in
                        ComputerUseApprovalCard(
                            agentName: state.agent(id: session.agentId)?.displayName ?? session.agentId,
                            app: approval.app
                        ) { state.computerUse.answer(approval.id, $0) }
                        .padding(.horizontal, scale.space[3]).padding(.top, scale.space[2])
                    }
                    ForEach(state.vmSlotRequests.filter { $0.sessionID == session.id }) { request in
                        VMSlotCard(request: request) { state.answerVMSlot(requestID: request.id, choice: $0) }
                            .padding(.horizontal, scale.space[3]).padding(.top, scale.space[2])
                    }
                    if state.vmAutoStarter.isWaitingOnBoot(sessionID: session.id) {
                        VMStartingCard()
                            .padding(.horizontal, scale.space[3]).padding(.top, scale.space[2])
                    }
                }
                if let err = session.lastError {
                    errorBanner(err)
                } else if case .failed(let reason) = session.agentState,
                          showsGenericFailureBanner {
                    errorBanner(reason, dismissible: false)
                }
                if case .failed(let msg) = session.hydrationState {
                    hydrationFailureBanner(message: msg)
                }
            }
            transcriptAndComposer
        }
        .onChange(of: isFirstRunConnecting) { oldValue, newValue in
            composerFocusRequest = ACPComposerFocusPolicy.focusRequest(
                current: composerFocusRequest,
                oldFirstRunConnecting: oldValue,
                newFirstRunConnecting: newValue,
                composerReady: composerCanAcceptInput
            )
        }
        .onAppear {
            applySessionSummaryBinding(
                ACPSessionSummaryBindingPolicy.action(from: nil, to: sessionSummaryBindingInput)
            )
        }
        .onChange(of: sessionSummaryBindingInput) { previous, current in
            applySessionSummaryBinding(
                ACPSessionSummaryBindingPolicy.action(from: previous, to: current)
            )
        }
        .task(id: sessionId) {
            await hydrateAndAttach()
            onStartupRecoveryReady()
            // Optional and possibly slow (`brew outdated`); never gate startup
            // recovery on it.
            await refreshAdapterUpdateState()
        }
        .task(id: state.acpTranscriptAdapterUpdates.installedVersion(for: adapterUpdateKey)) {
            guard state.acpTranscriptAdapterUpdates.installedVersion(for: adapterUpdateKey) != nil else { return }
            await refreshManagedAdapterUpdateState()
        }
        .task(id: detectedAgentUpdateKey.flatMap { state.acpTranscriptAdapterUpdates.installedVersion(for: $0) }) {
            guard let key = detectedAgentUpdateKey,
                  state.acpTranscriptAdapterUpdates.installedVersion(for: key) != nil else { return }
            await refreshDetectedAgentUpdateState()
        }
        .onExitCommand {
            handleEscape()
        }
    }

    private var sessionSummariesRequested: Bool {
        state.config.sessionSummariesEnabled && !state.sessionSummaryDisableSavePending
    }

    private var sessionSummaryBindingInput: ACPSessionSummaryBindingPolicy.Input {
        .init(
            requested: sessionSummariesRequested,
            supported: state.localTextSupported,
            incarnation: session.incarnation
        )
    }

    private func applySessionSummaryBinding(_ action: ACPSessionSummaryBindingPolicy.Action) {
        switch action {
        case .none:
            break
        case .bind:
            state.sessionSummaryCoordinator.bind(to: session)
        case .teardown:
            state.sessionSummaryCoordinator.teardown()
        }
    }

    /// Esc cancels the in-flight request. Idempotent — safe to press
    /// when nothing's streaming.
    private func handleEscape() {
        // An open side question goes first: Esc discards it, and only the
        // next Esc cancels the main turn.
        if manager.sideQuestions[sessionId] != nil {
            Task { await manager.dismissSideQuestion(parentID: sessionId) }
            return
        }
        guard session.transcript.streamingState == .streaming || session.transcript.streamingState == .sending
              || session.transcript.streamingState == .awaitingPermission
              || session.transcript.streamingState == .awaitingInput
              // An optional question alone is not something to interrupt.
              || session.transcript.hasBlockingUserInput
              || session.hasCancellableBackgroundWork
        else { return }
        state.stopDelegatedChildren(of: sessionId)
        Task {
            if let runner = manager.runners[sessionId] {
                await runner.userCancel()
            }
        }
    }

    private var sideQuestionDockActions: ACPSideQuestionDockActions {
        ACPSideQuestionDockActions(
            onSelectDock: { setSideQuestionDock($0) },
            onHeaderDrag: { sideQuestionDrag = $0 },
            onHeaderDrop: { point in
                // Snap to the zone under the release point; outside every
                // zone the card stays where it was.
                if let target = sideQuestionDropTarget(for: point) {
                    setSideQuestionDock(target)
                }
                sideQuestionDrag = nil
            },
            onHeaderDragCancel: {
                guard sideQuestionDrag != nil else { return }
                sideQuestionDrag = nil
            }
        )
    }

    private func sideQuestionDropTarget(for global: CGPoint) -> ACPSideQuestionDock? {
        let local = CGPoint(x: global.x - sideQuestionSurface.minX, y: global.y - sideQuestionSurface.minY)
        return ACPSideQuestionDockLayout.dock(at: local, in: sideQuestionSurface.size)
    }

    private func setSideQuestionDock(_ dock: ACPSideQuestionDock) {
        guard state.config.sideQuestionDock.dock != dock else { return }
        withAnimation(.snappy(duration: 0.25)) {
            state.config.sideQuestionDock.dock = dock
        }
        state.saveConfig()
    }

    @ViewBuilder
    private func sideQuestionSlot(_ placement: ACPSideQuestionDock, contentMaxWidth: CGFloat) -> some View {
        // The side column sizes itself; the others follow the composer.
        if placement == .side {
            sideQuestionCard(placement)
        } else {
            ACPTranscriptColumnLayout(readingMax: contentMaxWidth, role: .composer) {
                sideQuestionCard(placement)
            }
        }
    }

    private func sideQuestionCard(_ placement: ACPSideQuestionDock) -> some View {
        ACPSideQuestionSlot(
            manager: manager,
            parentID: sessionId,
            typography: chatTypography,
            worktreeRoot: worktree.path.path,
            onInsert: insertSideAnswer,
            onKeep: {
                state.keepACPSideQuestion(worktree: worktree, owner: owner, parentID: sessionId)
            },
            placement: placement,
            preferences: state.config.sideQuestionDock,
            surfaceSize: sideQuestionSurface.size,
            dockActions: sideQuestionDockActions,
            onCommitPreferences: { next in
                state.config.sideQuestionDock = next
                state.saveConfig()
            }
        )
        .environment(\.acpSideQuestionCardState, sideQuestionCardState)
    }

    private func insertSideAnswer(_ answer: String) {
        var draft = session.composerDraft
        let separator = draft.isEmpty ? "" : "\n\n"
        draft.segments.append(.text(separator + answer))
        manager.persistComposerDraft(draft, for: session)
        composerFocusRequest += 1
    }

    private func insertStarterPrompt(_ starter: ACPStarterPrompt) {
        let next = starter.applying(to: session.composerDraft)
        manager.persistComposerDraft(next, for: session)
        composerFocusRequest += 1
    }

    /// True when we're actively spawning + initialising the agent on a
    /// fresh open. Don't show the empty transcript or "agent not yet
    /// attached" warning during this — render a skeleton instead.
    private var isConnecting: Bool {
        if session.hydrationState == .loading { return true }
        guard manager.runners[sessionId] == nil else { return false }
        if case .needsSetup = session.setupState { return false }
        if case .setupError = session.setupState { return false }
        if case .needsAuth = session.setupState { return false }
        if session.lastError != nil { return false }
        if session.agentState == .disconnected { return false }
        return session.transcript.messages.isEmpty
    }

    private var firstRunConnectingPhase: ACPFirstRunConnectingPhase? {
        ACPFirstRunConnectingPolicy.phase(for: session)
    }

    private var isFirstRunConnecting: Bool {
        firstRunConnectingPhase != nil
    }

    private var showsPreSessionUserInput: Bool {
        (isFirstRunConnecting || isConnecting)
            && (!session.transcript.pendingUserInputs.isEmpty
                || !session.transcript.urlElicitationWaits.isEmpty)
    }

    private var isNewEmptySession: Bool {
        ACPNewChatEmptyStatePolicy.isVisible(for: session)
    }

    private var isMirror: Bool { manager.isMirror(sessionId: sessionId) }
    /// The recap's next action, offered as the ghost prompt while this tab's
    /// recap strip shows it.
    private var recapGhostOffer: String? {
        guard !isMirror, summaryCoordinator.boundSessionIncarnation == session.incarnation else { return nil }
        return ACPSessionSummaryPresentation.ghostOffer(
            content: ACPSessionSummaryPresentation.cardContent(
                cardMode: summaryCoordinator.cardMode,
                phase: summaryCoordinator.phase
            ),
            dismissed: dismissedRecapNextAction
        )
    }

    /// The agent's closing message when it ends the transcript.
    private var closingAgentMessage: (id: UUID, text: String)? {
        for message in session.transcript.messages.reversed() {
            switch message {
            case .user: return nil
            case .agent(let id, _, let buffer):
                let text = buffer.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                return (id, String(text.suffix(ACPTurnCompletion.lastAgentTextLimit)))
            default: continue
            }
        }
        return nil
    }

    /// `/ship`, offered as the ghost prompt while the agent's last reply ends
    /// by offering to open a PR and Ship would open one. With no cached
    /// status, `/ship` fetches it and explains if it can't run.
    private var shipGhostOffer: (messageID: UUID, action: ACPNextPromptAction)? {
        guard offersShipCommand, session.transcript.streamingState == .idle,
              let closing = closingAgentMessage, closing.id != dismissedShipOfferMessage,
              ShepherdShipOffer.isOffered(in: closing.text) else { return nil }
        let detail: String
        if state.shipsStack(sessionID: sessionId, worktree: worktree) {
            // A live stack record means this session already ships the stack.
            let context = StackShepherdSessionContext(sessionID: sessionId, worktree: worktree, state: state)
            if let record = context.record, !record.isFinished { return nil }
            detail = "Ship gg stack \(state.shepherdStackName(for: worktree) ?? worktree.branch)"
        } else {
            let context = ShepherdSessionContext(sessionID: sessionId, worktree: worktree, state: state)
            switch ShepherdShipAction.resolve(
                record: context.record, otherRecord: context.otherRecord, request: context.request,
                snapshot: context.snapshot, isBusy: false
            ) {
            case .create(let kind):
                detail = kind == .gitlab ? "Create merge request" : "Create pull request"
            case .unavailable where context.snapshot == nil && context.record == nil && context.otherRecord == nil:
                detail = "Open a PR for \(worktree.branch)"
            default:
                return nil
            }
        }
        let messageID = closing.id
        return (messageID, ACPNextPromptAction(detail: detail, title: "Ship") {
            dismissedShipOfferMessage = messageID
            Task { @MainActor in await state.shipFromCommand(session: session, worktree: worktree) }
        })
    }

    /// `/ship` is offered wherever the toolbar shows the Ship pill.
    private var offersShipCommand: Bool {
        !isMirror && !session.readOnlyRestricted
            && state.offersShip(in: worktree, isWorkspaceCheckoutOwner: isWorkspaceCheckoutOwner)
    }

    private var composerCanAcceptInput: Bool {
        guard !isMirror else { return false }
        guard session.hydrationState == .ready else { return false }
        guard case .ready = session.setupState else { return false }
        guard case .ready = session.agentState else { return false }
        return true
    }

    private var composerPlacement: ACPComposerPlacement {
        ACPFirstRunConnectingPolicy.composerPlacement(
            firstRunConnecting: isFirstRunConnecting,
            newEmptySession: isNewEmptySession
        )
    }

    private var previewCreationAction: (() -> Void)? {
        guard manager.offersV2PreviewCreation else { return nil }
        return { createV2Preview() }
    }

    private func createV2Preview() {
        Task {
            do {
                let preview = try await manager.createV2PreviewSession(agentId: session.agentId)
                state.tabs.append(acpSession: .init(sessionId: preview.id, title: preview.title), to: manager.owner)
            } catch { session.lastError = error.localizedDescription }
        }
    }

    private var emptyStateAnimation: Animation {
        .spring(response: 0.32, dampingFraction: 0.86)
    }

    private var chatTypography: ACPChatTypography {
        ACPChatTypography(
            fontFamily: state.config.agents.chatFontFamily,
            fontSize: state.config.agents.chatFontSize,
            density: state.config.density
        )
    }

    private var transcriptAndComposer: some View {
        HStack(spacing: 0) {
            GeometryReader { chatProxy in
                let chatContentMaxWidth = ACPChatLayout.readingColumnWidth(scale: scale, columnWidth: chatProxy.size.width)
                let showMinimap = ACPTranscriptScrollerView.shouldShowMinimap(
                    preferred: state.config.harness.acpShowMinimap,
                    availableWidth: chatProxy.size.width
                )
                chatSurface(
                    contentMaxWidth: chatContentMaxWidth,
                    showMinimap: showMinimap
                )
                    .frame(width: chatProxy.size.width, height: chatProxy.size.height)
                    .animation(emptyStateAnimation, value: isNewEmptySession)
                    .animation(emptyStateAnimation, value: isFirstRunConnecting)
                    .onDrop(of: [.alasDropPayload], isTargeted: nil, perform: handleDrop)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !showsPreSessionUserInput {
                sideQuestionSlot(.side, contentMaxWidth: .infinity)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { sideQuestionSurface = $0 }
        .overlay {
            if let drag = sideQuestionDrag {
                ACPSideQuestionDropZones(
                    size: sideQuestionSurface.size,
                    highlighted: sideQuestionDropTarget(for: drag)
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !isMirror,
              composerDropRouter.isAttached,
              let provider = providers.first(where: {
                  $0.hasItemConformingToTypeIdentifier(UTType.alasDropPayload.identifier)
              })
        else { return false }

        dismissNextPromptOffer()
        pendingComposerDrops += 1
        provider.loadDataRepresentation(
            forTypeIdentifier: UTType.alasDropPayload.identifier
        ) { data, _ in
            Task { @MainActor in
                defer { pendingComposerDrops -= 1 }
                guard let data else { return }
                _ = composerDropRouter.insert(
                    encoded: data,
                    enabled: !manager.isMirror(sessionId: sessionId)
                )
            }
        }
        return true
    }

    private func chatSurface(
        contentMaxWidth: CGFloat,
        showMinimap: Bool
    ) -> some View {
        ZStack(alignment: .bottom) {
            if showsPreSessionUserInput {
                messageList(contentMaxWidth: contentMaxWidth, showMinimap: showMinimap)
                    .transition(.opacity)
                if isMirror {
                    composerView(
                        placement: .bottom,
                        contentMaxWidth: contentMaxWidth,
                        typography: chatTypography
                    )
                    .padding(.trailing, showMinimap ? MinimapView.width : 0)
                }
            } else if let phase = firstRunConnectingPhase {
                introStateAndComposer(contentMaxWidth: contentMaxWidth) {
                    ACPFirstRunConnectingView(
                        agentDisplayName: state.agent(id: session.agentId)?.displayName ?? session.agentId,
                        phase: phase,
                        connectionStartedAt: session.connectionAttemptStartedAt,
                        reconnectAvailable: !isMirror,
                        restartInProgress: session.connectionRestartInProgress,
                        onRestart: {
                            guard !isMirror else { return }
                            Task { await manager.reconnectNow(to: sessionId) }
                        },
                        bottomInset: 0
                    )
                }
            } else if isNewEmptySession {
                introStateAndComposer(contentMaxWidth: contentMaxWidth) {
                    ACPNewChatEmptyStateView(
                        agentDisplayName: state.agent(id: session.agentId)?.displayName ?? session.agentId,
                        bottomInset: 0,
                        onStarterPrompt: insertStarterPrompt,
                        onCreatePreview: previewCreationAction
                    )
                    .transition(
                        .opacity.combined(with: .move(edge: .top))
                    )
                }
            } else {
                if isConnecting {
                    ACPConnectingPlaceholder(
                        agentDisplayName: state.agent(id: session.agentId)?.displayName ?? session.agentId,
                        connectionStartedAt: session.connectionAttemptStartedAt,
                        reconnectAvailable: !isMirror,
                        restartInProgress: session.connectionRestartInProgress,
                        onRestart: {
                            guard !isMirror else { return }
                            Task { await manager.reconnectNow(to: sessionId) }
                        }
                    )
                } else {
                    messageList(contentMaxWidth: contentMaxWidth, showMinimap: showMinimap)
                        .transition(.opacity)
                }

                VStack(spacing: ACPComposerMetrics.sideQuestionCardGap) {
                    sideQuestionSlot(.composer, contentMaxWidth: contentMaxWidth)
                    composerView(
                        placement: composerPlacement,
                        contentMaxWidth: contentMaxWidth,
                        typography: chatTypography
                    )
                }
                .padding(.trailing, showMinimap && !isConnecting ? MinimapView.width : 0)
            }
        }
        .overlay(alignment: .top) {
            if let coordinator = session.codexHooksReview {
                ACPCodexHooksReviewView(coordinator: coordinator)
                    .padding(scale.space[3])
            } else if !showsPreSessionUserInput {
                sideQuestionSlot(.top, contentMaxWidth: contentMaxWidth)
                    .padding(.top, scale.space[3])
                    .padding(.trailing, showMinimap && !isConnecting ? MinimapView.width : 0)
            }
        }
    }

    /// Routes a clicked transcript link. A child's relative links resolve
    /// against the child's own directory when it reported one.
    private func openTranscriptLink(_ url: URL, baseDirectory: String?) -> Bool {
        if let target = ACPSymbolReference.target(fromURI: url.absoluteString) {
            // Symbol mentions are off in workspace checkouts: a link's
            // path is relative to the checkout root, not the focused member.
            guard !isWorkspaceCheckoutOwner else { return true }
            state.openFile(
                relativePath: target.path,
                worktreeId: worktree.id,
                revealLine: target.lineRange.lowerBound,
                revealEndLine: target.lineRange.upperBound,
                revealCharacter: 0
            )
            return true
        }
        switch state.transcriptLinkRoute(url, in: worktree, baseDirectory: baseDirectory) {
        case .opened, .ignored:
            return true
        case .systemOpen(let fileURL):
            // Claimed either way: the destination this came from is
            // a schemeless path (`/Users/me/notes.md` parses as a
            // relative URL), and handing that to the default action
            // only ever yields paramErr -50. The resolved `file:`
            // URL is the sole form the system can act on.
            _ = NSWorkspace.shared.open(fileURL)
            return true
        case .missing(let path):
            state.showFileActionError(
                title: "File Not Found",
                message: "Nothing exists at \(path). The agent may have linked a file that was moved, deleted, or never created."
            )
            return true
        case .unhandled:
            return false
        }
    }

    /// Opens the restore sheet for `checkpointID`, where the user picks what
    /// to restore and confirms.
    private func previewCheckpointRestore(_ checkpointID: CheckpointID) {
        guard let pane = state.rightPaneStore.activeState(worktreeId: worktree.id) else {
            session.lastError = "Checkpoint restore is unavailable for this worktree."
            return
        }
        Task {
            await pane.previewCheckpointRestore(id: checkpointID)
            if let error = pane.lastCheckpointError {
                session.lastError = error
            }
        }
    }

    private func messageList(contentMaxWidth: CGFloat, showMinimap: Bool) -> ACPMessageList {
        // A session another process holds shows the history it reads there.
        let shown = session.followedView ?? session
        return ACPMessageList(
            session: shown,
            transcript: shown.transcript,
            contentMaxWidth: contentMaxWidth,
            typography: chatTypography,
            onOpenDiff: { relativePath in
                state.openDiffTab(forFileInWorktree: worktree, relativePath: relativePath)
            },
            onOpenTranscriptLink: { url in
                openTranscriptLink(url, baseDirectory: nil)
            },
            // Use the runner's policy (where the agent's continuation
            // lives) so the user's click can resolve the pending permission
            // request.
            policy: manager.runners[sessionId]?.policy,
            trustedImageRoot: worktree.path,
            scopeKey: scopeKey(for: session.transcript.pendingPermission),
            onUserInputResponse: { token, action in
                manager.respondToUserInput(for: sessionId, token: token, action: action)
            },
            onPlanResponse: { requestId, response in
                manager.respondToPlan(for: sessionId, requestId: requestId, response)
            },
            onOpenElicitationURL: { token in
                await manager.openElicitationURL(for: sessionId, token: token)
            },
            onDismissElicitationURLWait: { elicitationId in
                manager.dismissElicitationURLWait(
                    for: sessionId,
                    elicitationId: elicitationId
                )
            },
            // Every queue callback below re-reads `isMirror` when it fires
            // rather than being swapped for a no-op up front: the AppKit
            // scroller retains a mounted queue row's closures until that
            // row's equality token changes, and the token cannot cover
            // callback identity. See
            // `ACPTranscriptQueuePolicy.allowsQueueMutation`.
            onQueueEdit: { item in
                guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror) else { return }
                // Return the pending item to the composer without losing its
                // structured draft. The manager also releases any model/mode
                // selection waiting for this queued item to dispatch.
                Task { @MainActor in
                    await manager.queueEditIntoComposer(for: sessionId, itemId: item.id)
                }
            },
            onQueueForceSend: { id in
                guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror) else { return }
                Task { await manager.queueForceSend(for: sessionId, itemId: id) }
            },
            onQueuePromote: { id in
                // Non-interrupting reorder: never touches an in-flight
                // turn, so unlike `onQueueForceSend` this runs synchronously
                // against the local session rather than through the
                // manager's writer-lease/reattach dance.
                guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror) else { return }
                guard session.forceQueueItem(id: id) else { return }
                manager.persistQueue(for: session)
                manager.runners[sessionId]?.flushQueueIfIdle()
            },
            onQueueRemove: { id in
                guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror) else { return }
                Task { @MainActor in
                    await manager.queueRemove(for: sessionId, itemId: id)
                }
            },
            onQueueRetry: { id in
                guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror) else { return }
                Task { await manager.queueRetry(for: sessionId, itemId: id) }
            },
            onQueueReorder: { src, dst in
                guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror) else { return }
                session.moveInQueue(from: src, to: dst)
                manager.persistQueue(for: session)
                manager.runners[sessionId]?.flushQueueIfIdle()
            },
            onQueueClearAll: {
                guard ACPTranscriptQueuePolicy.allowsQueueMutation(isMirror: isMirror) else { return }
                Task { @MainActor in
                    await manager.queueClear(for: sessionId)
                }
            },
            onRetryContextRecovery: {
                _ = manager.sendTranscriptAsContext(
                    sessionId: sessionId,
                    agentName: state.agent(id: session.agentId)?.displayName
                )
            },
            reconnectAvailable: !isMirror,
            onReconnect: {
                guard !isMirror else { return }
                Task { await manager.reconnectNow(to: sessionId) }
            },
            rememberedScrollAnchor: {
                manager.rememberedTranscriptScrollAnchor(for: sessionId)
            },
            onRememberScrollAnchor: { anchor, index, followsTail in
                manager.rememberTranscriptScrollAnchor(
                    sessionId: sessionId,
                    anchorMessageId: anchor,
                    anchorMessageIndex: index,
                    followsTail: followsTail
                )
            },
            onLoadFullToolCallContent: { toolCallId in
                await manager.reloadFullToolCallContent(
                    sessionId: sessionId, toolCallId: toolCallId)
            },
            // A followed message is not in this session's history to fork from.
            forkTargets: session.followedView != nil ? [] : state.acpForkTargets(
                sourceAgentID: session.agentId,
                worktreePath: acpForkTargetWorktreePath,
                executionTarget: acpForkTargetExecutionTarget
            ),
            onQuote: { message in
                composerActions.quote(message)
            },
            onFork: { boundary, targetAgentID in
                if let owner {
                    state.forkACPSession(
                        owner: owner,
                        sourceSessionID: sessionId,
                        boundary: boundary,
                        targetAgentID: targetAgentID
                    )
                } else {
                    state.forkACPSession(
                        worktree: worktree,
                        sourceSessionID: sessionId,
                        boundary: boundary,
                        targetAgentID: targetAgentID
                    )
                }
            },
            onRestoreCheckpoint: { checkpointID in
                previewCheckpointRestore(checkpointID)
            },
            messageMenuItems: { [isWorkspaceCheckoutOwner] in
                // Plugins run per project, so a workspace checkout's sessions have none.
                guard !isWorkspaceCheckoutOwner else { return [] }
                return state.pluginCommands(.messageMenu, projectID: worktree.projectId).map { item in
                    ACPMessageMenuItem(title: item.command.title, icon: item.command.icon) { markdown in
                        state.runPluginCommand(item, slot: .messageMenu, worktreeID: worktree.id, detail: sessionId, text: markdown)
                    }
                }
            },
            editMessageItem: { [manager, session] messageID in
                guard manager.canRewind(sessionID: sessionId, beforeUserMessage: messageID) else { return nil }
                return ACPMessageMenuItem(title: "Edit message…", icon: "pencil") { text in
                    let checkpointID = session.transcript.messages.lazy
                        .first { if case .user(let id, _, _, _, _, _) = $0 { id == messageID } else { false } }
                        .flatMap(ACPTranscriptRowContent.checkpointID(in:))
                    ACPMessageEdit.confirmAndRewind(
                        manager: manager, session: session, messageID: messageID, text: text,
                        restoreFiles: checkpointID.map { id in { previewCheckpointRestore(id) } }
                    )
                }
            },
            // Nil in a mirror so the row never draws a Cancel the reader
            // cannot use. The closure ALSO re-reads `isMirror` when it
            // fires, for the same reason the queue callbacks above do: a
            // mounted row keeps its closures until its equality token
            // changes, and that token cannot cover callback identity.
            onCancelSubagent: isMirror ? nil : { subagentSessionId in
                guard !isMirror else { return }
                Task { await manager.cancelSubagent(for: sessionId, subagentSessionId: subagentSessionId) }
            },
            onOpenSubagentLink: { url, subagentSessionId in
                // The rendered subagents are the followed view's while following.
                openTranscriptLink(url, baseDirectory: shown.subagentRun(subagentSessionId)?.cwd)
            },
            onOpenForkSource: { sourceSessionID in
                Task {
                    if let owner {
                        await state.openExistingACPSession(sessionId: sourceSessionID, owner: owner)
                    } else {
                        await state.openExistingACPSession(sessionId: sourceSessionID)
                    }
                }
            },
            agentDisplayName: { agentID in
                state.agent(id: agentID)?.displayName ?? agentID
            },
            showMinimap: showMinimap,
            collapsesFinishedToolCalls: state.config.harness.acpCollapseFinishedToolCalls,
            upstreamReferences: manager.upstreamReferences.store(for: worktree.path),
            promptCardContext: ACPPromptCardContext(
                reviewComments: .shared,
                perform: { action in state.performPromptCardAction(action) },
                alasCommands: {
                    // Mirrors the composer's list, so a sent `/btw` or `/ship`
                    // the agent handled keeps the agent's badge.
                    guard !isMirror, !session.readOnlyRestricted else { return [] }
                    return [ACPAlasSlashCommand.btwSuggestion]
                        + (offersShipCommand ? [ACPAlasSlashCommand.shipSuggestion] : [])
                },
                shipStatus: {
                    // Mounted rows keep this closure, so read the worktree live.
                    let worktree = state.worktree(withId: worktree.id) ?? worktree
                    guard !isMirror, !session.readOnlyRestricted,
                          state.offersShip(in: worktree, isWorkspaceCheckoutOwner: isWorkspaceCheckoutOwner)
                    else { return nil }
                    if state.shipsStack(sessionID: sessionId, worktree: worktree) {
                        let context = StackShepherdSessionContext(sessionID: sessionId, worktree: worktree, state: state)
                        let name = context.record?.id.stackName ?? state.shepherdStackName(for: worktree) ?? worktree.branch
                        return ACPShipStatus(presentation: context.presentation, branch: name, unshippedLabel: "Not shipped yet: gg stack")
                    }
                    let context = ShepherdSessionContext(sessionID: sessionId, worktree: worktree, state: state)
                    return ACPShipStatus(presentation: context.presentation, branch: worktree.branch)
                },
                openSkill: { openSkillFile($0) }
            ),
            visualAidActions: .driven(by: manager, session: session, popOut: { visual in
                let resolvedOwner = owner ?? .worktree(worktree.id)
                state.tabs.openOrFocusVisualAid(
                    owner: resolvedOwner,
                    state: VisualAidTabState(
                        ownerKey: resolvedOwner.storageKey, sessionId: sessionId, visualId: visual.id,
                        title: visual.title)
                )
            }),
            openArtifact: { reference in
                let resolvedOwner = owner ?? .worktree(worktree.id)
                state.tabs.openOrFocusArtifact(
                    owner: resolvedOwner,
                    state: ArtifactTabState(
                        ownerKey: resolvedOwner.storageKey, path: reference.path,
                        title: reference.title, version: reference.version)
                )
            },
            failureIncidentActions: .driven(by: manager, session: session, newSession: {
                if let checkout = state.workspaceCheckout(for: owner) {
                    Task { _ = await state.openWorkspaceCheckoutACPSession(checkout: checkout, agentID: session.agentId) }
                } else {
                    state.openNewACPSession(
                        agentID: session.agentId, owner: owner ?? .worktree(worktree.id), projectId: worktree.projectId)
                }
            }),
            delegatedChildActions: isMirror ? nil : ACPDelegatedChildActions(
                revision: { state.delegationRevision },
                summary: { childId in
                    await state.delegatedSessionSummaries(for: sessionId)
                        .first { $0.sessionId == childId && $0.relationship == "child" }
                },
                runtimeChanges: { state.delegatedRuntimeChanges($0) },
                agentName: { state.agent(id: $0)?.displayName ?? $0 },
                open: { summary in Task { await state.openDelegatedACPSession(summary) } }
            ),
            onOpenPlanFile: { path in
                // Read-only Markdown preview; a remote worktree's file opens
                // through its virtual path (a local path is unchanged).
                state.tabs.openExternalEditor(
                    worktreeId: worktree.id,
                    absoluteURL: URL(fileURLWithPath: RemotePath.virtualizing(path, like: worktree.path.path)),
                    revealLine: nil, revealCharacter: nil, editable: false)
            },
            reportedChangesActions: reportedChangesActions,
            composerSpacerHeight: transcriptTailSpacerHeight,
            turnCaptions: state.turnCaptions,
            onOpenTurnDiff: { diff in
                state.tabs.openOrFocusTurnDiff(owner: owner ?? .worktree(worktree.id), state: diff)
            }
        )
    }

    private var reportedChangesActions: ACPReportedChangesActions? {
        guard ACPReportedChangesPresentation.isOffered(isMirror: isMirror) else { return nil }
        let state = state
        let worktree = worktree
        let checkout = state.workspaceCheckout(for: owner)
        // A remote checkout's members are virtual, so its root must be too.
        let root = checkout.map { $0.inAppWorktreePath($0.rootPath) } ?? worktree.path.path
        func roots() -> ACPReportedPathRoots {
            ACPReportedPathRoots(
                root: root,
                physicalRoot: ACPReportedPathRoots.physicalRoot(of: root),
                memberRoots: checkout.map { checkout in checkout.members.map { checkout.inAppWorktreePath($0.worktreePath) } }
            )
        }
        /// Whether `relativePath` may open, telling the user why when it may not.
        func access(_ relativePath: String, allowsMissing: Bool) -> Bool {
            let path = root + "/" + relativePath
            let shown = ACPReportedPathResolver.sanitizedForDisplay(path)
            switch roots().access(toFileAt: path) {
            case .allowed:
                return true
            case .missing:
                guard !allowsMissing else { return true }
                state.showFileActionError(
                    title: "File Not Found",
                    message: "Nothing exists at \(shown). It may have been moved or deleted since this turn."
                )
            case .outside:
                state.showFileActionError(
                    title: "Outside this worktree",
                    message: "\(shown) leads outside this worktree through a symbolic link, so it was not opened."
                )
            }
            return false
        }
        return ACPReportedChangesActions(
            roots: roots,
            openFile: { relativePath in
                guard access(relativePath, allowsMissing: false) else { return }
                if checkout != nil {
                    state.tabs.openExternalEditor(
                        worktreeId: worktree.id, absoluteURL: URL(fileURLWithPath: root + "/" + relativePath),
                        revealLine: nil, revealCharacter: nil, editable: false)
                } else {
                    state.openFile(relativePath: relativePath, worktreeId: worktree.id)
                }
            },
            // A deleted file still has a diff to show.
            openDiff: checkout != nil ? nil : { relativePath in
                guard access(relativePath, allowsMissing: true) else { return }
                state.openDiffTab(forFileInWorktree: worktree, relativePath: relativePath)
            }
        )
    }

    /// Opens a skill command's `SKILL.md` on the session's host: an editor
    /// tab when it lives in the worktree, a read-only one otherwise. A local
    /// file that is gone gets a notice instead of an empty tab.
    private func openSkillFile(_ suggestion: ACPPromptSuggestion) {
        guard let skillPath = suggestion.presentation?.skillPath else { return }
        let root = worktree.path.path
        let route = ACPSkillFileRoute.route(skillPath: skillPath, worktreeRoot: root)
        if !worktree.path.isRemoteAlasPath {
            let localPath: String
            switch route {
            case .worktreeFile(let relativePath): localPath = root + "/" + relativePath
            case .external(let path): localPath = path
            }
            guard FileManager.default.fileExists(atPath: localPath) else {
                state.inAppNotifications.post(
                    "\(suggestion.command): SKILL.md not found", severity: .error,
                    worktreeID: worktree.id, detail: skillPath)
                return
            }
        }
        switch route {
        case .worktreeFile(let relativePath):
            state.openFile(relativePath: relativePath, worktreeId: worktree.id)
        case .external(let path):
            state.tabs.openExternalEditor(
                worktreeId: worktree.id, absoluteURL: URL(fileURLWithPath: path),
                revealLine: nil, revealCharacter: nil, editable: false)
        }
    }

    private func introStateAndComposer<Intro: View>(
        contentMaxWidth: CGFloat,
        @ViewBuilder intro: () -> Intro
    ) -> some View {
        VStack(spacing: 0) {
            intro()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // `/btw` can be the first thing asked in a new session.
            sideQuestionSlot(.composer, contentMaxWidth: contentMaxWidth)
                .padding(.bottom, scale.space[2])
            composerView(
                placement: .inFlow,
                contentMaxWidth: contentMaxWidth,
                typography: chatTypography
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var transcriptTailSpacerHeight: CGFloat {
        ACPComposerMetrics.tailSpacerHeight(composerStack: composerStackHeight)
    }

    private func composerView(
        placement: ACPComposerPlacement,
        contentMaxWidth: CGFloat = ACPChatLayout.defaultContentMaxWidth,
        typography: ACPChatTypography? = nil
    ) -> some View {
        ACPComposer(
            session: session,
            manager: manager,
            worktreeRoot: worktree.path,
            sendOnEnter: state.config.harness.acpSendOnEnter,
            dictationPreferences: state.config.harness.dictationPreferences,
            onChangeDictationPreferences: { [state] preferences in
                state.config.harness.dictationPreferences = preferences
                state.saveConfig()
            },
            focusRequest: composerFocusRequest,
            dropRouter: composerDropRouter,
            placement: placement,
            contentMaxWidth: contentMaxWidth,
            typography: typography ?? chatTypography,
            actions: composerActions,
            filesProvider: { [state, worktree] in
                await state.fileIndex.invalidate(forWorktreePath: worktree.path)
                async let entries = try? state.fileIndex.entries(
                    forWorktreePath: worktree.path, isFolder: state.isFolderWorktree(worktree))
                guard let entries = await entries else { return [] }
                return MentionFuzzy.pickerFiles(forEntryPaths: entries.map(\.relativePath), root: worktree.path)
            },
            sessionMentions: isWorkspaceCheckoutOwner ? nil : sessionMentions,
            // A checkout's runner resolves symbol paths against the checkout
            // root, but `worktree` is the focused member repo.
            symbolMentions: isWorkspaceCheckoutOwner ? nil : symbolMentions,
            referenceCandidates: { [state, worktree, session] remote in
                state.core.upstreamReferenceCandidates(
                    worktreeId: worktree.id, remote: remote, transcript: session.transcript)
            },
            nextPromptOffer: shipGhostOffer != nil ? ACPAlasSlashCommand.shipSuggestion.command : recapGhostOffer ?? nextPromptOffer,
            nextPromptAction: shipGhostOffer?.action,
            takeNextPromptOffer: {
                if let ship = shipGhostOffer {
                    dismissedShipOfferMessage = ship.messageID
                    return ACPAlasSlashCommand.shipSuggestion.command
                }
                if let recap = recapGhostOffer {
                    dismissedRecapNextAction = recap
                    return recap
                }
                return takeNextPromptOffer()
            },
            dismissNextPromptOffer: {
                // Dismissing the Ship offer or the recap's next action leaves
                // the model's suggestion intact so it can take the ghost slot back.
                if let ship = shipGhostOffer {
                    dismissedShipOfferMessage = ship.messageID
                } else if let recap = recapGhostOffer {
                    dismissedRecapNextAction = recap
                } else {
                    dismissNextPromptOffer()
                }
            },
            onNextPromptStateChange: { environment in
                // The text view skips the model's gates while it shows the
                // recap's next action; the model's presentation still needs them.
                var environment = environment
                environment.isInputBlocked = environment.isInputBlocked || nextPromptInputBlocked()
                onNextPromptStateChange(environment)
            },
            nextPromptInputBlocked: {
                (shipGhostOffer == nil && recapGhostOffer == nil && nextPromptInputBlocked())
                    || pendingComposerDrops > 0 || !composerCanAcceptInput
            },
            offersShip: offersShipCommand,
            pluginPrompts: pluginPrompts.map(\.suggestion),
            contextProviders: isWorkspaceCheckoutOwner ? [] : state.pluginContextProviders(projectID: worktree.projectId),
            recapCoordinator: summaryCoordinator,
            tailSpacerHeight: transcriptTailSpacerHeight,
            onStackHeightChange: { height in
                if composerStackHeight != height { composerStackHeight = height }
            },
            openSkill: { openSkillFile($0) },
            onStop: { [state, sessionId] in state.stopDelegatedChildren(of: sessionId) },
            modelCuration: state.modelCurationControls(agentID: session.agentId)
        ) { text, attachments, intent, draft, onPromptFinished -> Bool in
            // `intent` is already resolved by the composer for keyboard
            // submits; the toolbar send button bypasses the keyboard
            // inversion and supplies its own intent directly. No
            // further resolution here.
            //
            // The eager in-memory clear happens AFTER `manager.submit`
            // returns but BEFORE the completion closure can run (the
            // submit's completion is always dispatched via a Task,
            // so it runs on a later main-actor tick). The
            // suspendedRevision captured below identifies the post-
            // clear state - if the user has typed a new draft by the
            // time the completion fires, the conditional checks in
            // purge/reinstate skip and the new draft survives.
            // `/btw` never reaches the main session: it opens a side question.
            switch ACPSideQuestionSubmitRoute.resolve(
                text: text,
                hasAttachments: !attachments.isEmpty,
                intent: intent,
                isAvailable: !isMirror && !session.readOnlyRestricted
            ) {
            case .passThrough:
                break
            case .refuse(let reason):
                session.lastError = reason
                return false
            case .ask(let question):
                // Complete the composer's submission like a sent prompt, so
                // its persisted draft is cleared and `/btw …` doesn't come
                // back. Deferred: the composer records the pending submit
                // only after this handler returns.
                Task { @MainActor in onPromptFinished(true) }
                Task { @MainActor in
                    if question.isEmpty {
                        await manager.composeSideQuestion(parentID: sessionId)
                    } else {
                        _ = try? await manager.startSideQuestion(parentID: sessionId, question: question)
                    }
                }
                return true
            }
            // `/ship` runs the toolbar's Ship action instead of reaching the agent.
            if offersShipCommand, case .ship(let arguments)? = ACPAlasSlashCommand.parse(text) {
                if !arguments.isEmpty {
                    session.lastError = "/ship doesn't take arguments."
                    return false
                }
                if !attachments.isEmpty {
                    session.lastError = "/ship doesn't take attachments. Remove them to ship."
                    return false
                }
                if case .schedule = intent {
                    session.lastError = "/ship can't be scheduled. Send it now to ship."
                    return false
                }
                // Completed like a sent prompt so `/ship` doesn't stay in the draft.
                Task { @MainActor in onPromptFinished(true) }
                Task { @MainActor in await state.shipFromCommand(session: session, worktree: worktree) }
                return true
            }
            // Claude refuses a typed `/clear`, `/reset` or `/new` since 0.117.1:
            // start over in a new session with the same agent, model and mode.
            if !isMirror,
               let command = ACPAlasSlashCommand.contextClearCommand(
                   text, agentId: session.agentId, offered: session.promptSuggestions) {
                if !attachments.isEmpty {
                    session.lastError = "\(command) doesn't take attachments. Remove them to start a new session."
                    return false
                }
                if case .schedule = intent {
                    session.lastError = "\(command) can't be scheduled. Send it now to start a new session."
                    return false
                }
                Task { @MainActor in onPromptFinished(true) }
                let model = session.currentModel
                // The chip, not `currentMode`: a config-backed mode chip never updates `currentMode`.
                let mode = session.chipState.mode
                Task { @MainActor in
                    let opened: ACPSessionTabState?
                    if let checkout = state.workspaceCheckout(for: owner) {
                        opened = await state.openWorkspaceCheckoutACPSession(checkout: checkout, agentID: session.agentId)
                    } else {
                        opened = state.openNewACPSession(
                            agentID: session.agentId, owner: owner ?? .worktree(worktree.id), projectId: worktree.projectId)
                    }
                    guard let newId = opened?.sessionId else { return }
                    // Queued before the first await, while the new session can't have attached yet.
                    if let mode, let modeId = mode.currentId, case .configOption(let configId) = mode.source {
                        manager.queueInitialConfigOption(for: newId, configId: configId, value: .string(modeId))
                    }
                    if let model { await manager.setModel(for: newId, modelId: model) }
                    if let mode, let modeId = mode.currentId, mode.source == .mode {
                        await manager.setMode(for: newId, modeId: modeId)
                    }
                }
                return true
            }
            // A plugin's slash prompt is expanded by its plugin into the draft, so the user sees what would go out.
            if !isMirror, !session.readOnlyRestricted, let match = PluginPromptItem.match(text, in: pluginPrompts) {
                guard attachments.isEmpty else {
                    session.lastError = "/\(match.item.prompt.name) doesn't take attachments. Remove them to expand it."
                    return false
                }
                let revision = session.composerDraftRevision
                Task { @MainActor in
                    switch await state.expandPluginPrompt(
                        match.item, projectID: worktree.projectId, args: match.args, session: sessionId) {
                    case .text(let expanded):
                        // Only over the draft it came from: someone who kept typing keeps their text.
                        guard session.composerDraftRevision == revision else { return }
                        manager.persistComposerDraft(ACPComposerDraft(segments: [.text(expanded)]), for: session)
                    case .failed(let reason):
                        session.lastError = reason
                    case .busy:
                        break
                    }
                }
                return false
            }
            let suspendedRevision = ACPSuspendedRevisionBox()
            let accepted = manager.submit(
                sessionId: sessionId,
                text: text,
                attachments: attachments,
                intent: intent,
                draft: draft
            ) { succeeded in
                if suspendedRevision.value >= 0 {
                    if succeeded {
                        manager.purgeSuspendedComposerDraft(
                            for: session,
                            suspendedRevision: suspendedRevision.value
                        )
                    } else {
                        manager.reinstateSuspendedComposerDraft(
                            draft,
                            for: session,
                            suspendedRevision: suspendedRevision.value
                        )
                    }
                }
                onPromptFinished(succeeded)
            }
            if accepted {
                suspendedRevision.value = manager.suspendComposerDraftForSubmission(
                    draft, for: session
                )
            }
            return accepted
        }
    }

    @ViewBuilder
    private func repoMCPTrustBanner() -> some View {
        // Workspace-checkout sessions plan their attachments from frozen
        // descriptors and never gain repo servers, so a trust decision made
        // here could not join the displayed session while still affecting
        // ordinary live sessions later.
        if !isWorkspaceCheckoutOwner,
           let project = state.projects.first(where: { $0.id == worktree.projectId }) {
            let decision = state.repoMCPTrustDecision(
                worktreeRoot: worktree.path,
                project: project
            )
            if decision.isVisible {
                RepoMCPTrustBanner(
                    pendingServers: decision.pendingServers,
                    approvalQueue: state.repoHookApprovalQueue,
                    onApproveAll: {
                        state.approveRepoMCPServers(projectId: project.id, servers: decision.pendingServers)
                    },
                    onDeclineAll: {
                        state.declineRepoMCPServers(projectId: project.id, servers: decision.pendingServers)
                    },
                    onApproveServer: { server in
                        state.approveRepoMCPServers(projectId: project.id, servers: [server])
                    },
                    onDeclineServer: { server in
                        state.declineRepoMCPServers(projectId: project.id, servers: [server])
                    }
                )
            }
        }
    }

    /// Slash prompts of the plugins running in this session's project; plugins run per project, so a workspace
    /// checkout has none.
    private var pluginPrompts: [PluginPromptItem] {
        isWorkspaceCheckoutOwner ? [] : state.pluginPrompts(projectID: worktree.projectId)
    }

    private var isWorkspaceCheckoutOwner: Bool {
        guard case .workspaceCheckout = owner else { return false }
        return true
    }

    /// Other sessions of this project, attachable from the composer.
    private var sessionMentions: ACPSessionMentionSource {
        ACPSessionMentionSource(
            candidates: { [state, worktree, sessionId] in
                await state.acpSessionMentionCandidates(projectId: worktree.projectId, excluding: sessionId)
            },
            candidate: { [state, worktree, sessionId] id in
                guard id != sessionId, let candidate = await state.acpSessionMentionCandidate(sessionId: id),
                      candidate.projectId == worktree.projectId
                else { return nil }
                return candidate
            },
            agents: { [state, worktree, sessionId] in
                await ACPAgentMentionCandidate.candidates(
                    from: state.acpOrchestration.mentionableAgents(
                        origin: .init(sessionId: sessionId, projectId: worktree.projectId, worktreeId: worktree.id)),
                    curation: state.config.agents.modelCuration)
            }
        )
    }

    private var symbolMentions: ACPSymbolMentionSource {
        let root = worktree.path
        let fileIndex = state.fileIndex
        let symbolIndex = state.symbolIndex
        let isFolder = state.isFolderWorktree(worktree)
        var index: (@MainActor () async -> AsyncStream<WorktreeSymbolIndex.Snapshot>)?
        if !root.isRemoteAlasPath {
            index = {
                // Fresh listing on every open, like the file provider does;
                // nil on a failed enumeration: the index replays its cache.
                await symbolIndex.updates(root: root) {
                    await fileIndex.invalidate(forWorktreePath: root)
                    return (try? await fileIndex.entries(forWorktreePath: root, isFolder: isFolder))?.map(\.relativePath)
                }
            }
        }
        return ACPSymbolMentionSource(
            index: index,
            fileSymbols: { fileQuery in
                await ACPSymbolMentionSource.symbols(
                    ofFileMatching: fileQuery, root: root, fileIndex: fileIndex, isFolder: isFolder)
            }
        )
    }

    private var showsGenericFailureBanner: Bool {
        ACPAdapterUpdateBannerDecider.showsGenericFailure(
            setupState: session.setupState,
            setupNudgeDismissed: isSetupNudgeDismissed
        )
    }

    @ViewBuilder
    private func adapterBanner() -> some View {
        if case .needsAuth(let methods, let reason) = session.setupState {
            ACPAuthNudgeBanner(
                agentDisplayName: state.agent(id: session.agentId)?.displayName
                    ?? AgentBuiltins.entry(id: session.agentId)?.displayName
                    ?? session.agentId,
                methods: methods,
                reason: reason,
                onSignIn: { method in launchAuth(method) },
                onReconnect: { Task { await reattachAndRefreshAdapterUpdateState() } }
            )
        } else {
            let decision = ACPAdapterUpdateBannerDecider.decide(
                setupState: session.setupState,
                updateState: updateState,
                dismissedLatest: dismissedLatest,
                agentUpdateState: agentUpdateState,
                agentDismissedLatest: agentDismissedLatest)

            switch decision {
            case .showInstall where !isSetupNudgeDismissed:
                if ACPManagedAdapterDescriptor.descriptor(for: session.agentId) != nil {
                    ACPSetupNudgeBanner(
                        agentDisplayName: AgentBuiltins.entry(id: session.agentId)?.displayName ?? session.agentId,
                        targetHost: adapterTargetHost,
                        status: adapterInstallStatus,
                        onDismiss: { dismissNudge() },
                        onInstall: installMissingAdapter
                    )
                } else if case .needsSetup(let reason) = session.setupState {
                    setupReasonBanner(reason: reason)
                }
            case .none:
                if case .setupError(let reason) = session.setupState {
                    setupReasonBanner(reason: reason) {
                        Task { await reattachAndRefreshAdapterUpdateState() }
                    }
                } else {
                    EmptyView()
                }
            case .showUpdate(let current, let latest):
                if ACPManagedAdapterDescriptor.descriptor(for: session.agentId) != nil {
                    ACPSetupNudgeBanner(
                        agentDisplayName: AgentBuiltins.entry(id: session.agentId)?.displayName ?? session.agentId,
                        targetHost: adapterTargetHost,
                        mode: .update(current: current, latest: latest),
                        status: state.acpTranscriptAdapterUpdates.status(for: adapterUpdateKey, latest: latest),
                        onDismiss: { dismissUpdate(latest: latest) },
                        onInstall: { updateAdapter(latest: latest) }
                    )
                }
            case .showAgentUpdate(let current, let latest):
                if let owner = agentUpdateOwner {
                    ACPSetupNudgeBanner(
                        agentDisplayName: AgentBuiltins.entry(id: session.agentId)?.displayName ?? session.agentId,
                        mode: .agentUpdate(current: current, latest: latest, manager: owner.managerName),
                        status: state.acpTranscriptAdapterUpdates.status(
                            for: .detectedCLI(agentID: session.agentId, owner: owner), latest: latest
                        ),
                        onDismiss: { dismissAgentUpdate(latest: latest, owner: owner) },
                        onInstall: { updateAdapter(latest: latest, detectedOwner: owner) }
                    )
                }
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func contextRestoreBanner() -> some View {
        if session.contextRecoveryStatus == nil, let warning = session.contextRestoreWarning {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                    .foregroundStyle(theme.color("warn"))
                Text(warning.message)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg"))
                Spacer()
                if warning.canSendTranscript {
                    Button("Send transcript as context") {
                        _ = manager.sendTranscriptAsContext(
                            sessionId: sessionId,
                            agentName: state.agent(id: session.agentId)?.displayName
                        )
                    }
                    .buttonStyle(.borderless)
                    .disabled(
                        session.agentState != .ready
                            || session.transcript.streamingState != .idle
                            || manager.runners[sessionId] == nil
                    )
                }
            }
            .padding(.horizontal, scale.space[3])
            .padding(.vertical, scale.space[2])
            .background(theme.color("bg-1").opacity(0.7))
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.color("line")).frame(height: 0.5)
            }
        }
    }

    private func scopeKey(for pending: ACPSession.PendingPermission?) -> String {
        guard let p = pending else { return "" }
        return "tool:\(p.params.toolCall.title ?? p.params.toolCall.toolCallId)"
    }

    private func reattach() async {
        await state.reattachACP(manager: manager, sessionId: sessionId)
    }

    private func launchAuth(_ method: ACPInitializeResult.ACPAuthMethod) {
        guard let spec = ACPLaunchCatalog.spec(for: session.agentId),
              let command = ACPAuthTerminalCommand.resolve(
                method: method,
                launchSpec: spec
              )
        else {
            session.lastError = "Failed to launch auth terminal: unsupported sign-in method."
            return
        }
        Task { @MainActor in
            do {
                _ = try await state.openACPAuthTerminalTabPreparingRemoteZmxIfNeeded(
                    for: worktree,
                    acpSessionId: sessionId,
                    command: command
                ) {
                    Task { @MainActor in
                        session.pendingAuthMethodId = method.id
                        await reattachAndRefreshAdapterUpdateState()
                    }
                }
            } catch {
                session.lastError = "Failed to launch auth terminal: \(error.localizedDescription)"
            }
        }
    }

    private func dismissNudge() {
        isSetupNudgeDismissed = true
    }

    private func dismissUpdate(latest: String) {
        let key = adapterUpdateKey
        Task {
            await state.acpAdapterUpdateStore.dismiss(key: key, latest: latest)
            await MainActor.run { dismissedLatest = latest }
        }
    }

    private func dismissAgentUpdate(latest: String, owner: ACPDetectedAgentOwner) {
        let key = ACPAdapterUpdateKey.detectedCLI(agentID: session.agentId, owner: owner)
        Task {
            await state.acpAdapterUpdateStore.dismiss(key: key, latest: latest)
            await MainActor.run { agentDismissedLatest = latest }
        }
    }

    private func installAdapter(mode: ACPAdapterInstallMode) async throws {
        try await state.acpAdapterInstallCoordinator.install(
            target: adapterTarget,
            agentID: session.agentId,
            mode: mode
        )
    }

    private func installMissingAdapter() {
        adapterInstallStatus = .installing
        Task {
            do {
                try await installAdapter(mode: .reinstall)
                adapterInstallStatus = .installed
                await reattachAfterAdapterChange()
                adapterInstallStatus = .idle
            } catch {
                adapterInstallStatus = .error(error.localizedDescription)
            }
        }
    }

    private func updateAdapter(latest: String, detectedOwner: ACPDetectedAgentOwner? = nil) {
        state.startACPTranscriptAdapterUpdate(
            target: adapterTarget,
            agentID: session.agentId,
            agentDisplayName: AgentBuiltins.entry(id: session.agentId)?.displayName ?? session.agentId,
            latest: latest,
            detectedOwner: detectedOwner,
            manager: manager,
            sessionId: sessionId
        )
    }

    /// Whether this tab can reinstall its agent's adapter: Alas manages it
    /// and the session runs here rather than mirroring another Mac's.
    private var canReinstallAdapter: Bool {
        !isMirror && ACPManagedAdapterDescriptor.descriptor(for: session.agentId) != nil
    }

    private var hasSetupError: Bool {
        if case .setupError = session.setupState { return true }
        return false
    }

    /// Uninstalls and installs the adapter again, then reconnects. Failures
    /// land in the error banner, which keeps offering the button.
    private func reinstallAdapter() {
        guard !isReinstallingAdapter else { return }
        isReinstallingAdapter = true
        Task {
            do {
                try await installAdapter(mode: .reinstall)
            } catch {
                await MainActor.run {
                    isReinstallingAdapter = false
                    session.lastError = "Couldn't reinstall the adapter: \(error.localizedDescription)"
                }
                return
            }
            await MainActor.run {
                isReinstallingAdapter = false
                session.lastError = nil
            }
            await reattachAfterAdapterChange()
        }
    }

    private var reinstallAdapterButton: some View {
        Button(isReinstallingAdapter ? "Reinstalling…" : "Reinstall adapter") { reinstallAdapter() }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isReinstallingAdapter)
            .help("Uninstall the adapter and install it again. Sessions that already run on it may fail meanwhile.")
    }

    private var acpForkTargetWorktreePath: URL {
        if let checkout = state.workspaceCheckout(for: owner) {
            return URL(fileURLWithPath: checkout.rootPath)
        }
        return worktree.path
    }

    private var acpForkTargetExecutionTarget: AgentExecutionTarget {
        if let checkout = state.workspaceCheckout(for: owner) {
            return checkout.executionLocation.agentExecutionTarget
        }
        return state.agentExecutionTarget(for: worktree)
    }

    private func reattachAfterAdapterChange() async {
        await state.acpAdapterUpdateStore.clear(key: adapterUpdateKey)
        await MainActor.run {
            updateState = nil
            dismissedLatest = nil
        }
        await reattach()
        await refreshAdapterUpdateState()
    }

    private func reattachAndRefreshAdapterUpdateState() async {
        await reattach()
        await refreshAdapterUpdateState()
    }

    private func setupReasonBanner(
        reason: String,
        onRetry: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(theme.color("fg-faint"))
            Text(reason).font(scale.metaFont).foregroundStyle(theme.color("fg-muted"))
            Spacer()
            if let onRetry {
                Button("Retry", action: onRetry)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            if case .setupError = session.setupState, canReinstallAdapter {
                reinstallAdapterButton
            }
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("bg-1").opacity(0.6))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.color("line")).frame(height: 0.5)
        }
    }

    /// Drive a session from `.loading` through `.ready` (or `.failed`)
    /// and, on success, attach the runner. Callers refresh update state
    /// afterwards. Used by both the initial
    /// `.task(id:)` and the failure banner's Retry button so a successful
    /// retry doesn't leave the session unattached with a disabled composer.
    private func hydrateAndAttach() async {
        await state.hydrateAndAttachACP(manager: manager, sessionId: sessionId)
    }

    /// After attach: if the adapter is ready, ask the store for the cached
    /// update state of its npm package and of a detected agent CLI (or
    /// compute them on cache miss). Silent on failure.
    private func refreshAdapterUpdateState() async {
        guard case .ready = session.setupState else { return }
        await refreshManagedAdapterUpdateState()
        await refreshDetectedAgentUpdateState()
    }

    private func refreshDetectedAgentUpdateState() async {
        guard ACPDetectedAgentUpdater.runsLocally(
                adapterTarget: adapterTarget,
                checkoutLocation: state.workspaceCheckout(for: owner)?.executionLocation),
              let binary = ACPDetectedAgentUpdater.binaryName(
                agentID: session.agentId,
                binaryOverride: state.agent(id: session.agentId)?.binaryOverride)
        else { return }
        let owner = await Task.detached { ACPDetectedAgentUpdater.owner(ofBinary: binary) }.value
        guard let owner else {
            agentUpdateOwner = nil
            agentUpdateState = nil
            return
        }

        let store = state.acpAdapterUpdateStore
        let key = ACPAdapterUpdateKey.detectedCLI(agentID: session.agentId, owner: owner)
        let result = await store.checkOrCompute(key: key) {
            await ACPDetectedAgentUpdater().check(owner: owner)
        }
        var dismissed: String? = nil
        if case .available(_, let latest) = result,
           await store.isDismissed(key: key, latest: latest) {
            dismissed = latest
        }

        await MainActor.run {
            self.agentUpdateOwner = owner
            self.agentUpdateState = result
            self.agentDismissedLatest = dismissed
        }
    }

    private func refreshManagedAdapterUpdateState() async {
        guard let spec = ACPLaunchCatalog.spec(for: session.agentId),
              let pkg = spec.npmPackageName
        else { return }

        let store = state.acpAdapterUpdateStore
        let checker = ACPAdapterVersionChecker()
        let key = adapterUpdateKey
        let result = await store.checkOrCompute(key: key) {
            switch key.target {
            case .local:
                return await checker.check(packageName: pkg)
            case .ssh(let host):
                guard let descriptor = ACPManagedAdapterDescriptor.descriptor(for: key.agentID) else {
                    return .unknown
                }
                return await checker.check(host: host, descriptor: descriptor)
            }
        }
        var dismissed: String? = nil
        if case .available(_, let latest) = result,
           await store.isDismissed(key: key, latest: latest) {
            dismissed = latest
        }

        await MainActor.run {
            self.updateState = result
            self.dismissedLatest = dismissed
        }
    }

    private func hydrationFailureBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(theme.color("del"))
            Text("Failed to load session history: \(message)")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg"))
                .textSelection(.enabled)
            Spacer()
            Button("Retry") {
                session.hydrationState = .loading
                // Mirror the initial `.task(id:)` so a successful retry
                // continues into `attach`. Without this, the runner stays
                // nil and the composer can't send.
                Task {
                    await hydrateAndAttach()
                    await refreshAdapterUpdateState()
                }
            }
            .buttonStyle(.plain)
            .font(scale.meta.font(weight: .medium))
            .padding(.horizontal, scale.space[2]).padding(.vertical, scale.space[1])
            .background(theme.color("del").opacity(0.18))
            .clipShape(Capsule())
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("del").opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.color("del").opacity(0.3)).frame(height: 0.5)
        }
    }

    private func errorBanner(_ err: String, dismissible: Bool = true) -> some View {
        let startup = ACPStartupErrorPresentation(
            error: err,
            agentDisplayName: state.agent(id: session.agentId)?.displayName,
            setupMessage: session.settingsFailure?.message,
            held: session.heldElsewhere,
            following: session.followedView != nil
        )
        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(theme.color("del"))
            if let startup {
                VStack(alignment: .leading, spacing: 6) {
                    Text(startup.title)
                        .font(scale.meta.font(weight: .semibold))
                    if let diagnostic = startup.diagnostic {
                        Text(diagnostic)
                            .font(scale.metaFont)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    DisclosureGroup("Details") {
                        Text(startup.details)
                            .font(scale.meta.font(design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(scale.metaFont)
                }
                .foregroundStyle(theme.color("fg"))
            } else {
                Text(err)
                    .font(scale.metaFont)
                    .textSelection(.enabled)
                    .foregroundStyle(theme.color("fg"))
            }
            Spacer()
            if case .failed = session.agentState,
               session.connectionRecoveryState == nil,
               !isMirror {
                Button("Try again") { Task { await manager.reconnectNow(to: sessionId) } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(theme.color("accent"))
                    .disabled(session.connectionRestartInProgress)
            }
            // An SSH agent's settings file is on its host: a file at the
            // same path here would be another machine's.
            if case .failed = session.agentState, acpForkTargetExecutionTarget == .local,
               let file = session.settingsFailure?.files.first(where: { FileManager.default.fileExists(atPath: $0) }) {
                Button("Reveal File") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file)])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            // A launch that keeps failing can be a damaged adapter install.
            // A setup error shows the button in its own banner instead.
            if case .failed = session.agentState,
               session.connectionRecoveryState == nil,
               canReinstallAdapter,
               !hasSetupError,
               session.heldElsewhere == nil {
                reinstallAdapterButton
            }
            if dismissible {
                Button {
                    session.lastError = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-faint"))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("del").opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.color("del").opacity(0.3)).frame(height: 0.5)
        }
    }

    private func usageLimitBanner(_ limit: ACPUsageLimit, resumeAt: Date?) -> some View {
        func time(_ date: Date) -> String { date.formatted(ACPUsageLimit.resetTimeFormat(for: date)) }
        let detail: String = if let resumeAt {
            if let resetsAt = limit.resetsAt {
                "resets \(time(resetsAt)) · resuming automatically"
            } else {
                "checking again at \(time(resumeAt))"
            }
        } else if let resetsAt = limit.resetsAt {
            "resets \(time(resetsAt))"
        } else {
            ""
        }
        return HStack(spacing: 8) {
            LovebirdView(pose: .sleeping, size: 40)
                .padding(.vertical, -8)
            Text(detail.isEmpty ? "Usage limit reached" : "Usage limit reached · \(detail)")
                .font(scale.metaFont)
                .textSelection(.enabled)
                .foregroundStyle(theme.color("fg"))
            Spacer()
            if !isMirror {
                Button("Resume now") { Task { await manager.usageLimitResumeNow(for: sessionId) } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(theme.color("accent"))
                if resumeAt != nil {
                    Button("Cancel auto-resume") { Task { await manager.usageLimitCancelAutoResume(for: sessionId) } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("warn").opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.color("warn").opacity(0.3)).frame(height: 0.5)
        }
    }

    private func retryBanner(_ retry: ACPRetryStatus) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                .foregroundStyle(theme.color("warn"))
            Text(retry.bannerText)
                .font(scale.metaFont)
                .textSelection(.enabled)
                .foregroundStyle(theme.color("fg"))
            Spacer()
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("warn").opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.color("warn").opacity(0.3)).frame(height: 0.5)
        }
    }
}

/// `submit`'s completion deliberately observes a revision assigned *after*
/// `submit` returns, so the value cannot be a captured `let`. The completion is
/// `@MainActor` and so is the assignment, so main-actor isolation is enough to
/// make the box safe to capture — no lock required.
@MainActor
private final class ACPSuspendedRevisionBox {
    var value: Int = -1
}

/// Hosts the parent's `/btw` card, if any. Observes the manager so the card
/// appears, updates, and goes away with the side question.
private struct ACPSideQuestionSlot: View {
    @ObservedObject var manager: ACPSessionManager
    let parentID: ACPSession.ID
    let typography: ACPChatTypography
    /// The parent's worktree path, for relative paths in approval diffs.
    let worktreeRoot: String
    let onInsert: (String) -> Void
    let onKeep: () -> Void
    /// The dock this slot renders; it shows nothing unless the card is docked here.
    let placement: ACPSideQuestionDock
    let preferences: ACPSideQuestionDockPreferences
    /// The whole chat area, side column included.
    let surfaceSize: CGSize
    let dockActions: ACPSideQuestionDockActions
    /// Stores a resized dock once the drag ends.
    let onCommitPreferences: (ACPSideQuestionDockPreferences) -> Void

    /// The size while a resize drag runs; committed on release.
    @State private var liveSize: CGFloat?
    @State private var dragStartSize: CGFloat?
    /// The card's height in the composer and top docks, which hugs content
    /// shorter than `size`.
    @State private var renderedHeight: CGFloat?
    @Environment(\.acpSideQuestionCardState) private var cardState
    @Environment(\.designScale) private var scale

    var body: some View {
        if let entry = manager.sideQuestions[parentID], preferences.dock == placement {
            docked(sideQuestionCard(entry))
                .environment(\.acpSideQuestionDockActions, dockActions)
                .transition(.move(edge: transitionEdge).combined(with: .opacity))
                // A new side question starts with an empty draft, expanded.
                .onAppear { cardState?.adopt(entry.id) }
                .onChange(of: entry.id) { _, id in cardState?.adopt(id) }
                // The slot outlives its card. A resize cut short by the card
                // going away never reaches `onEnded`, so drop its uncommitted size.
                .onDisappear {
                    dragStartSize = nil
                    liveSize = nil
                }
        }
    }

    @ViewBuilder
    private func sideQuestionCard(_ entry: ACPSideQuestion) -> some View {
        let side = entry.sessionID.flatMap { manager.liveSession(for: $0) }
        ACPSideQuestionCard(
            entry: entry,
            side: side,
            enforcesReadOnly: manager.liveSession(for: parentID).map {
                ACPSideQuestionSupportPolicy.enforcesReadOnly(agentId: $0.agentId)
            } ?? true,
            policy: { side.flatMap { manager.permissionPolicy(for: $0.id) } },
            typography: typography,
            worktreeRoot: worktreeRoot,
            onAsk: { text, completion in
                if let side {
                    let accepted = manager.submit(
                        sessionId: side.id,
                        text: text,
                        attachments: [],
                        intent: .auto,
                        onCompleted: completion
                    )
                    // The card shows the session's last prompt error as a
                    // failure; a new turn supersedes it.
                    if accepted { side.lastError = nil }
                    return accepted
                }
                Task { _ = try? await manager.startSideQuestion(parentID: parentID, question: text) }
                return true
            },
            onDismiss: {
                Task { await manager.dismissSideQuestion(parentID: parentID) }
            },
            onInsert: onInsert,
            onKeep: onKeep,
            onRetryQueued: { itemID in
                guard let side else { return }
                side.lastError = nil
                Task { await manager.queueRetry(for: side.id, itemId: itemID) }
            },
            onRemoveQueued: { itemID in
                guard let side else { return }
                Task { await manager.queueRemove(for: side.id, itemId: itemID) }
            },
            onCancelTurn: {
                guard let side, let runner = manager.runners[side.id] else { return }
                Task { await runner.userCancel() }
            },
            inputActions: ACPSideQuestionInputActions(
                onUserInput: { token, action in
                    guard let side else { return }
                    manager.respondToUserInput(for: side.id, token: token, action: action)
                },
                onPlan: { requestId, response in
                    guard let side else { return }
                    manager.respondToPlan(for: side.id, requestId: requestId, response)
                },
                onOpenURL: { token in
                    guard let side else { return false }
                    return await manager.openElicitationURL(for: side.id, token: token)
                },
                onDismissURLWait: { elicitationId in
                    guard let side else { return }
                    manager.dismissElicitationURLWait(for: side.id, elicitationId: elicitationId)
                }
            )
        )
        .id(entry.id)
    }

    private var transitionEdge: Edge {
        switch placement {
        case .composer: .bottom
        case .top: .top
        case .side: .trailing
        }
    }

    private var storedSize: CGFloat {
        switch placement {
        case .composer: CGFloat(preferences.composerHeight)
        case .top: CGFloat(preferences.topHeight)
        case .side: CGFloat(preferences.sideWidth)
        }
    }

    /// Clamped against the live surface, so a window that shrank since the
    /// size was stored still fits the card.
    private var size: CGFloat {
        let raw = liveSize ?? storedSize
        return placement == .side
            ? ACPSideQuestionDockLayout.clampedSideWidth(raw, surfaceWidth: surfaceSize.width)
            : ACPSideQuestionDockLayout.clampedHeight(raw, surfaceHeight: surfaceSize.height)
    }

    /// `sign` is +1 when dragging along the axis grows the card.
    private func resize(by translation: CGFloat, sign: CGFloat) {
        let start = dragStartSize ?? dragStart(shrinking: sign * translation < 0)
        if dragStartSize == nil { dragStartSize = start }
        liveSize = placement == .side
            ? ACPSideQuestionDockLayout.clampedSideWidth(start + sign * translation, surfaceWidth: surfaceSize.width)
            : ACPSideQuestionDockLayout.clampedHeight(start + sign * translation, surfaceHeight: surfaceSize.height)
    }

    /// Shrinking a card that hugs short content starts from the height it
    /// shows, so the edge moves right away. Growing starts from the chosen
    /// height, so it never lowers it. A collapsed card shows only its header,
    /// so it always starts from the chosen height.
    private func dragStart(shrinking: Bool) -> CGFloat {
        guard shrinking, placement != .side, cardState?.isCollapsed != true, let renderedHeight else { return size }
        return min(size, renderedHeight)
    }

    private func commitResize() {
        defer {
            dragStartSize = nil
            liveSize = nil
        }
        guard let liveSize else { return }
        var next = preferences
        switch placement {
        case .composer: next.composerHeight = Double(liveSize)
        case .top: next.topHeight = Double(liveSize)
        case .side: next.sideWidth = Double(liveSize)
        }
        onCommitPreferences(next)
    }

    @ViewBuilder
    private func docked(_ card: some View) -> some View {
        switch placement {
        case .composer:
            card
                .environment(\.acpSideQuestionCardLayout, .init(
                    dock: .composer,
                    cap: size,
                    limit: ACPSideQuestionDockLayout.maxHeight(surfaceHeight: surfaceSize.height)
                ))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { renderedHeight = $0 }
                // Dragging up grows a card that sits above the composer.
                .overlay(alignment: .top) {
                    ACPSideQuestionResizeGrip(
                        onDragChanged: { resize(by: $0, sign: -1) },
                        onDragEnded: commitResize
                    )
                    .offset(y: -6)
                }
        case .top:
            card
                .environment(\.acpSideQuestionCardLayout, .init(
                    dock: .top,
                    cap: size,
                    limit: ACPSideQuestionDockLayout.maxHeight(surfaceHeight: surfaceSize.height)
                ))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { renderedHeight = $0 }
                .overlay(alignment: .bottom) {
                    ACPSideQuestionResizeGrip(
                        onDragChanged: { resize(by: $0, sign: 1) },
                        onDragEnded: commitResize
                    )
                    .offset(y: 6)
                }
        case .side:
            let columnHeight = max(0, surfaceSize.height - 24)
            HStack(spacing: 0) {
                // Dragging left grows the column.
                DragHandle(
                    axis: .horizontal,
                    onDragChanged: { resize(by: $0, sign: -1) },
                    onDragEnded: commitResize
                )
                card
                    .environment(\.acpSideQuestionCardLayout, .init(
                        dock: .side, cap: columnHeight, limit: columnHeight
                    ))
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(scale.space[3])
            }
            .frame(width: size)
        }
    }
}
