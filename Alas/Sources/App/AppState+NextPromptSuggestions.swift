import AppKit
import Combine
import Foundation
import os

extension AppState {
    /// Suggestions are on and the local model may write them: always on-device,
    /// or automatically for sessions whose agent predicts nothing.
    var nextPromptUsesLocalModel: Bool {
        config.nextPromptSuggestionsEnabled && config.nextPromptSource != .agent
    }

    /// Suggestions are on and agents that predict write them.
    var nextPromptUsesAgent: Bool {
        config.nextPromptSuggestionsEnabled && config.nextPromptSource != .onDevice
    }

    /// Tells every session manager whether user turns ask the agent for a prediction.
    func applyPredictedPromptRequests() {
        for manager in core.sessionManagers.values {
            manager.requestsPredictedPrompts = nextPromptUsesAgent
        }
    }

    /// The prediction store of the live session a request names.
    func agentPrediction(for id: NextPromptRequestID) -> NextPromptAgentPrediction? {
        guard let session = acpManager(forSession: id.sessionID)?.sessions[id.sessionID],
              session.incarnation == id.incarnation else { return nil }
        return session.agentPrediction
    }

    func ensureNextPromptObserversStarted() {
        if config.nextPromptSuggestionsEnabled, !localTextObservers.nextPromptStarted {
            localTextObservers.nextPromptStarted = true
            localTextRuntimeStarted = true
            let runtime = nextPromptInference
            localTextObservers.tasks.append(Task { [weak self] in
                for await value in await runtime.states() {
                    guard !Task.isCancelled else { return }
                    guard let self else { return }
                    if value == .unavailable || value == .retryRequired, self.nextPromptUsesLocalModel {
                        self.invalidateLocalModelSuggestions()
                    }
                    self.nextPromptInferenceState = value
                }
            })
            localTextObservers.notifications.append(nextPromptCoordinator.$offer.sink { [weak self] value in
                self?.nextPromptOffer = value
            })
            for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
                let token = NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.suspendNextPromptPresentation() }
                }
                localTextObservers.notifications.append(
                    AnyCancellable { NotificationCenter.default.removeObserver(token) }
                )
            }
            for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
                let token = NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reconsiderNextPromptPresentation() }
                }
                localTextObservers.notifications.append(
                    AnyCancellable { NotificationCenter.default.removeObserver(token) }
                )
            }
        }
    }

    func enableNextPromptSuggestions() async {
        // Without a supported local model, automatic still gets the agents' predictions.
        let usesLocalModel = config.nextPromptSource != .agent && localTextSupported
        guard usesLocalModel || config.nextPromptSource != .onDevice, !nextPromptShuttingDown, !nextPromptDisableSavePending,
              !localTextRemovalInProgress else { return }
        localTextRuntimeStarted = true
        let previous = config.nextPromptSuggestionsEnabled
        beginNextPromptSettingsChange()
        let generation = nextPromptSettingsGeneration
        config.nextPromptSuggestionsEnabled = true
        guard saveConfig() else {
            config.nextPromptSuggestionsEnabled = previous
            nextPromptSettingsError = "Could not save next-prompt settings. Suggestions remain off."
            return
        }
        applyPredictedPromptRequests()
        ensureLocalTextObserversStarted()
        // The agent's predictions need no local model, only the presentation.
        if nextPromptUsesAgent { ensureNextPromptObserversStarted() }
        guard usesLocalModel else { return }
        await trackLocalTextReadiness { await self.prepareNextPromptSuggestions(generation: generation) }
    }

    /// Switches where suggestions come from. Takes effect from the next turn:
    /// whatever the old source had in flight is dropped.
    func setNextPromptSource(_ source: NextPromptSource) async {
        guard source != config.nextPromptSource, !nextPromptShuttingDown, !localTextRemovalInProgress else { return }
        let previous = config.nextPromptSource
        beginNextPromptSettingsChange()
        let generation = nextPromptSettingsGeneration
        config.nextPromptSource = source
        guard saveConfig() else {
            config.nextPromptSource = previous
            nextPromptSettingsError = "Could not save next-prompt settings."
            return
        }
        applyPredictedPromptRequests()
        if nextPromptUsesAgent { ensureNextPromptObserversStarted() }
        await drainNextPromptWork()
        guard generation == nextPromptSettingsGeneration, nextPromptUsesLocalModel, localTextSupported,
              !nextPromptDisableSavePending else { return }
        ensureLocalTextObserversStarted()
        await trackLocalTextReadiness { await self.prepareNextPromptSuggestions(generation: generation) }
    }

    func retryNextPromptSuggestions() async {
        guard !localTextRemovalInProgress else { return }
        if nextPromptDisableSavePending {
            await disableNextPromptSuggestions()
            return
        }
        guard nextPromptUsesLocalModel, localTextSupported, !nextPromptShuttingDown else { return }
        beginNextPromptSettingsChange()
        let generation = nextPromptSettingsGeneration
        await trackLocalTextReadiness { await self.prepareNextPromptSuggestions(generation: generation) }
    }

    private func prepareNextPromptSuggestions(generation: UInt64) async {
        await drainNextPromptWork()
        guard generation == nextPromptSettingsGeneration, !nextPromptShuttingDown else { return }
        await inspectLocalTextModel()
        guard generation == nextPromptSettingsGeneration, !nextPromptShuttingDown else { return }
        guard generation == nextPromptSettingsGeneration, !nextPromptShuttingDown,
              nextPromptUsesLocalModel, localTextModelAvailable,
              !nextPromptDisableSavePending else { return }
        let modelGeneration = localTextModelGeneration
        await nextPromptInference.retryAfterFailure()
        guard generation == nextPromptSettingsGeneration, localTextModelAvailable,
              modelGeneration == localTextModelGeneration, !nextPromptShuttingDown else { return }
        let inferenceState = await nextPromptInference.state
        guard generation == nextPromptSettingsGeneration, localTextModelAvailable,
              modelGeneration == localTextModelGeneration, !nextPromptShuttingDown else { return }
        nextPromptInferenceState = inferenceState
        nextPromptRuntimeEnabled = inferenceState == .ready
    }

    func disableNextPromptSuggestions() async {
        beginNextPromptSettingsChange()
        config.nextPromptSuggestionsEnabled = false
        // A peer session's offer, or its answer still in flight, goes too.
        nativePeerSessions?.dismissNextPromptSuggestion()
        nextPromptDisableSavePending = !saveConfig()
        applyPredictedPromptRequests()
        nextPromptSettingsError = nextPromptDisableSavePending
            ? "Could not save disabling. Retry before quitting or suggestions may turn on again after relaunch."
            : nil
        await drainNextPromptWork()
    }

    func beginNextPromptSettingsChange() {
        if localTextRuntimeStarted { nextPromptCoordinator.invalidateAll() }
        nextPromptSettingsGeneration &+= 1
        nextPromptRuntimeEnabled = false
        if !nextPromptDisableSavePending { nextPromptSettingsError = nil }
        localTextRemovalFailure = nil
    }

    private func drainNextPromptWork() async {
        await nextPromptCoordinator.shutdown()
    }

    func observeNextPromptSessions(_ manager: ACPSessionManager, owner: SessionOwnerID) {
        manager.requestsPredictedPrompts = nextPromptUsesAgent
        localTextObservers.managers[owner] = manager.$sessions.sink { [weak self] sessions in
            guard let self else { return }
            for session in sessions.values where self.localTextObservers.sessions[session.incarnation] == nil {
                let incarnation = session.incarnation
                let sessionID = session.id
                self.localTextObservers.sessions[incarnation] = [
                    session.nextPromptActivity.sink { [weak self] in
                        guard let self else { return }
                        self.nextPromptCoordinator.invalidate(incarnation: incarnation, reason: "session activity")
                        if let parentID = self.delegatedSessionParents[sessionID] {
                            self.nextPromptCoordinator.invalidate(sessionID: parentID)
                        }
                        if self.nextPromptActiveIncarnation == incarnation {
                            self.nextPromptComposerEpochs[incarnation, default: 0] &+= 1
                        }
                    },
                    session.nextPromptVisibilityChanged.sink { [weak self] isVisible in
                        guard let self, self.nextPromptActiveIncarnation == incarnation else { return }
                        if isVisible {
                            self.nextPromptCoordinator.reconsider(incarnation: incarnation)
                        } else {
                            self.nextPromptCoordinator.suspend(incarnation: incarnation)
                        }
                    },
                    session.nextPromptTeardown.sink { [weak self] in
                        guard let self else { return }
                        if self.nextPromptCompletedTurns[sessionID]?.incarnation == incarnation {
                            self.nextPromptCompletedTurns[sessionID] = nil
                            self.remoteNextPromptSuggestions[sessionID] = nil
                        }
                        self.nextPromptCoordinator.sessionEnded(incarnation: incarnation)
                        self.nextPromptComposerEpochs[incarnation] = nil
                        self.localTextObservers.sessions[incarnation] = nil
                        if self.nextPromptActiveIncarnation == incarnation {
                            self.clearNextPromptPresentationContext()
                        }
                    }
                ]
            }
        }
    }

    func nextPromptCompleted(_ turn: NextPromptCompletedTurn, owner: SessionOwnerID) {
        nextPromptCompletedTurns[turn.sessionID] = turn
        nextPromptCoordinator.completed(turn)
    }

    /// A suggestion for the turn `sessionID` last completed, for a Remote
    /// client's composer. The session's own gates apply as for this Mac's
    /// composer; the client stands in for its focus and window. The engines
    /// run one request at a time, so this can supersede one for this Mac.
    func remoteNextPromptSuggestion(sessionID: String) async -> String? {
        await remoteNextPromptSuggestion(sessionID: sessionID) { [weak self] in
            self?.acpManager(forSession: sessionID)?.sessions[sessionID]
        }
    }

    func remoteNextPromptSuggestion(sessionID: String, session liveSession: @MainActor () -> ACPSession?) async -> String? {
        // The transcript goes idle, and the client asks, before the runner
        // records the completed turn; wait briefly for the latest prompt's.
        let recordDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !nextPromptShuttingDown, ContinuousClock.now < recordDeadline, let session = liveSession(),
              session.nextPromptID > 0, nextPromptCompletedTurns[sessionID]?.promptID != session.nextPromptID - 1 {
            // ponytail: polls instead of a per-session waiter; fine at one request per finished turn.
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !nextPromptShuttingDown, let turn = nextPromptCompletedTurns[sessionID] else { return nil }
        func snapshot() -> NextPromptEligibilitySnapshot? {
            guard let session = liveSession() else { return nil }
            var environment = NextPromptEligibilitySnapshot.Environment()
            environment.isAppActive = true
            environment.isActiveVisibleWriter = true
            environment.hasComposerFocus = true
            environment.hasKeyWindow = true
            return nextPromptSnapshot(session: session, turn: turn, environment: environment)
        }
        guard let current = snapshot() else { return nil }
        if let cached = remoteNextPromptSuggestions[sessionID], cached.id == current.id { return cached.text }
        let engine = NextPromptSourceRouter(
            onDevice: nextPromptInference,
            agent: NextPromptAgentEngine { [weak self] id in self?.agentPrediction(for: id) }
        )
        let request = NextPromptRequest(id: current.id, turns: current.turns)
        let deadline = current.id.source.suggestionDeadline
        let text = await withTaskGroup(of: String?.self) { group in
            group.addTask { (try? await engine.generate(request)) ?? nil }
            group.addTask {
                try? await Task.sleep(for: deadline)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // The turn moved on while it ran: the suggestion answers an old one.
        guard let text, snapshot()?.id == current.id else { return nil }
        remoteNextPromptSuggestions[sessionID] = (current.id, text)
        return text
    }

    func nextPromptComposerChanged(_ environment: NextPromptEligibilitySnapshot.Environment,
                                   owner: SessionOwnerID, sessionID: String) {
        guard environment.hasComposerFocus, environment.hasKeyWindow else {
            if nextPromptOwner == owner, nextPromptSessionID == sessionID {
                nextPromptComposerEnvironment = environment
                suspendNextPromptPresentation()
            }
            return
        }
        if nextPromptOwner != owner || nextPromptSessionID != sessionID {
            suspendNextPromptPresentation()
            nextPromptOwner = owner
            nextPromptSessionID = sessionID
        }
        guard let session = acpManager(for: owner)?.sessions[sessionID] else {
            clearNextPromptPresentationContext()
            return
        }
        let incarnation = session.incarnation
        nextPromptActiveIncarnation = incarnation
        nextPromptComposerEnvironment = environment
        // Pickers, drops, IME, dictation, selection and typing consume the turn even while
        // another blocker (runtime starting, a submit awaiting its turn) is closed.
        if environment.hasPendingInput || environment.hasSelection || environment.hasMarkedText ||
            environment.isDictating || environment.isPickerPresented {
            nextPromptCoordinator.invalidate(incarnation: incarnation, throughPromptID: session.nextPromptID - 1,
                                             reason: "composer input")
            nextPromptComposerEpochs[incarnation, default: 0] &+= 1
            return
        }
        if environment.isInputBlocked {
            nextPromptCoordinator.suspend(incarnation: incarnation)
            return
        }
        nextPromptCoordinator.reconsider(incarnation: incarnation)
    }

    func dismissNextPromptOffer(owner: SessionOwnerID, sessionID: String) {
        guard nextPromptOwner == owner, nextPromptSessionID == sessionID,
              let session = acpManager(for: owner)?.sessions[sessionID],
              session.incarnation == nextPromptActiveIncarnation else { return }
        nextPromptCoordinator.invalidate(
            incarnation: session.incarnation,
            throughPromptID: session.nextPromptID - 1,
            reason: "dismissed"
        )
        nextPromptComposerEpochs[session.incarnation, default: 0] &+= 1
    }

    func suspendNextPromptPresentation() {
        guard let incarnation = nextPromptActiveIncarnation else { return }
        nextPromptCoordinator.suspend(incarnation: incarnation)
    }

    func reconsiderNextPromptPresentation() {
        guard let incarnation = nextPromptActiveIncarnation else { return }
        nextPromptCoordinator.reconsider(incarnation: incarnation)
    }

    /// Only the local model's suggestions depend on its runtime and files;
    /// the agents' suggestions survive its failures and downloads.
    func invalidateLocalModelSuggestions() {
        if config.nextPromptSource == .onDevice {
            nextPromptCoordinator.invalidateAll()
        } else {
            nextPromptCoordinator.invalidateAll(source: .onDevice)
        }
    }

    /// Memory pressure unloads the local model, so its suggestions go; an agent's
    /// suggestion is only text and stays, with the composer context that shows it.
    func relieveNextPromptMemoryPressure() {
        guard config.nextPromptSource == .onDevice else {
            invalidateLocalModelSuggestions()
            return
        }
        nextPromptCoordinator.invalidateAll()
        clearNextPromptPresentationContext()
    }

    private func clearNextPromptPresentationContext() {
        nextPromptOwner = nil
        nextPromptSessionID = nil
        nextPromptActiveIncarnation = nil
        nextPromptComposerEnvironment = .init()
    }

    func nextPromptInputBlocked(owner: SessionOwnerID, sessionID: String) -> Bool {
        guard !nextPromptShuttingDown,
              nextPromptUsesAgent || (nextPromptUsesLocalModel && nextPromptRuntimeEnabled && localTextSupported),
              NSApp.isActive,
              let manager = acpManager(for: owner), manager.isWriter(for: sessionID),
              let worktreeID = selectedWorktreeId else { return true }
        let sharedOwner = selectedWorkspaceCheckout.map { SessionOwnerID.workspaceCheckout($0.id, $0.executionLocation) }
        guard case .acpSession(let tab) = centerTabComposition(focusedWorktreeID: worktreeID, sharedSessionOwner: sharedOwner).activeTab,
              tab.sessionId == sessionID,
              owner == (sharedOwner.flatMap { tabs.tabs(for: $0).contains(where: { $0.id == tab.id }) ? $0 : nil } ?? .worktree(worktreeID))
        else { return true }
        return false
    }

    func nextPromptSnapshot(for turn: NextPromptCompletedTurn) -> NextPromptEligibilitySnapshot? {
        guard let owner = nextPromptOwner, let id = nextPromptSessionID,
              let session = acpManager(for: owner)?.sessions[id],
              session.incarnation == turn.incarnation else {
            NextPromptIneligibility.log(turn, "composer shows another session")
            return nil
        }
        guard !nextPromptInputBlocked(owner: owner, sessionID: id) else {
            NextPromptIneligibility.log(turn, "app gate closed")
            return nil
        }
        guard let native = NSApp.keyWindow?.firstResponder as? ACPNSTextView else {
            NextPromptIneligibility.log(turn, "composer is not first responder")
            return nil
        }
        var environment = native.nextPromptInputState
        environment.isAppActive = NSApp.isActive
        environment.isActiveVisibleWriter = environment.hasKeyWindow
        return nextPromptSnapshot(session: session, turn: turn, environment: environment)
    }

    func nextPromptSnapshot(session: ACPSession, turn: NextPromptCompletedTurn,
                            environment: NextPromptEligibilitySnapshot.Environment) -> NextPromptEligibilitySnapshot? {
        var environment = environment
        let usesAgent = config.nextPromptSource.resolved(agentPredicts: session.supportsPredictedPrompt) == .agent
        environment.source = config.nextPromptSource
        environment.isEnabled = usesAgent ? nextPromptUsesAgent : nextPromptRuntimeEnabled && nextPromptUsesLocalModel
        environment.hasVerifiedModel = localTextModelState == .ready
        // Requests can queue behind a native drain. The async state observer
        // may still carry .unloading after enable/retry has established readiness;
        // consuming a completed turn here would permanently lose its suggestion.
        environment.isRuntimeAvailable = nextPromptInferenceState != .unavailable &&
            nextPromptInferenceState != .retryRequired
        environment.hasForkOrDelegationWork = environment.hasForkOrDelegationWork || nextPromptHasDelegatedWork(parentID: session.id)
        environment.composerEpoch = nextPromptComposerEpochs[session.incarnation, default: 0]
        environment.settingsGeneration = nextPromptSettingsGeneration
        // The local model's state changes must not make an agent's suggestion stale.
        environment.modelGeneration = usesAgent ? 0 : localTextModelGeneration
        return .live(session: session, turn: turn, environment: environment)
    }
}
