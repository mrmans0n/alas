import Foundation

extension AppState {
    /// Watches bound pull and merge requests. It decides when and what; the
    /// effects installed here reach sessions, notifications and panes.
    var reviewShepherd: ReviewShepherd { core.reviewShepherd }

    // MARK: - Wiring

    func installReviewShepherdEffects() {
        reviewShepherd.effects = ReviewShepherd.Effects(
            worktreeContext: { [weak self] worktreeID in
                self?.shepherdWorktreeContext(worktreeID)
            },
            sessionState: { [weak self] sessionID, worktreeID in
                await self?.shepherdSessionState(sessionID: sessionID, worktreeID: worktreeID) ?? .missing
            },
            deliverPrompt: { [weak self] sessionID, worktreeID, prompt, isStillWanted in
                await self?.deliverShepherdPrompt(
                    sessionID: sessionID, worktreeID: worktreeID, prompt: prompt, isStillWanted: isStillWanted
                ) ?? .failed
            },
            rules: { [weak self] worktreeID in
                try await self?.shepherdRules(worktreeID: worktreeID) ?? ShepherdRules.none
            },
            notify: { [weak self] event in
                self?.notifyShepherdEvent(event)
            },
            refreshPaneIfCached: { [weak self] worktreeID in
                guard let self else { return }
                Task { await self.rightPaneStore.refresh(worktreeId: worktreeID, forceReviewLoopRemote: true) }
            },
            archiveWorktreeIfAllowed: { [weak self] worktreeID, sessionID, isStillWanted in
                await self?.archiveShepherdWorktreeIfAllowed(
                    worktreeID, sessionID: sessionID, isStillWanted: isStillWanted
                ) ?? .declined
            },
            reviewGate: { [weak self] in self?.core.reviewGate(for: $0) },
            unreviewedHead: { [weak self] in self?.core.noteUnreviewedHead($0, headSHA: $1) }
        )
        core.shipReviewNotice = { [weak self] id, message in
            self?.notifyShipReviewStop(id, message: message)
        }
    }

    /// Called once the worktree topology is loaded, because records resolve
    /// their worktrees against it.
    func startReviewShepherd() {
        reviewShepherd.start()
        stackShepherd.start()
        core.shipReviewer.start()
        core.tabReviewer.start()
    }

    // MARK: - Eligibility, rules and base

    /// Git worktrees, local or SSH, outside Workspace checkouts. On an SSH
    /// project git and `gh`/`glab` run on the remote host, which must have
    /// the CLI installed and signed in. Folders and checkout members are out
    /// of scope.
    func isShepherdEligible(_ worktree: Worktree) -> Bool {
        guard let project = projects.first(where: { $0.id == worktree.projectId }) else { return false }
        return !project.isFolder && !isWorkspaceCheckoutMember(worktree)
    }

    /// Whether a session tab offers Ship, as the toolbar pill and `/ship`:
    /// the shepherd's eligibility plus no Workspace checkout-owned sessions.
    func offersShip(in worktree: Worktree, isWorkspaceCheckoutOwner: Bool) -> Bool {
        !isWorkspaceCheckoutOwner && isShepherdEligible(worktree)
    }

    func shepherdRules(worktreeID: String) async throws -> ShepherdRules {
        guard let resolved = projectAndWorktree(withWorktreeId: worktreeID) else { return ShepherdRules.none }
        return try await ShepherdRulesResolver.load(
            worktreePath: resolved.worktree.path,
            projectSettings: resolved.project.shepherd
        )
    }

    /// The base the Changes pane reviews against: its per-worktree override
    /// when the pane is cached, else the global default.
    func shepherdBaseBranch(for worktree: Worktree) -> String {
        rightPaneStore.activeState(worktreeId: worktree.id)?.reviewLoop.currentBaseBranch
            ?? config.worktrees.baseBranch
    }

    // MARK: - Sessions

    /// Sessions that can own a request in this worktree: not archived, most
    /// recently active first (the sessions popover sorts by last opened).
    /// Reads the manager's recent rows; a menu calls `refreshRecent()` on the
    /// manager as it opens, as `ACPSessionsButton` does.
    func shepherdSessionCandidates(worktree: Worktree) -> [ACPSessionRow] {
        guard let manager = acpManager(for: worktree) else { return [] }
        return manager.sessionRows
            .filter { !$0.archived }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// `shepherdSessionCandidates` as menu items naming each session's agent,
    /// for the Changes drawer and the Changes tab's "Shepherd with" line.
    /// Empty when the worktree can't be shepherded.
    func shepherdCandidateItems(worktreeID: String) -> [ReviewShepherdDrawerModel.Candidate] {
        guard let worktree = worktree(withId: worktreeID), isShepherdEligible(worktree) else { return [] }
        return shepherdSessionCandidates(worktree: worktree).map {
            ReviewShepherdDrawerModel.Candidate(id: $0.id, title: $0.title, agentName: agent(id: $0.agentId)?.displayName)
        }
    }

    /// Reloads the worktree's recent sessions, which `shepherdCandidateItems` reads.
    func refreshShepherdCandidates(worktreeID: String) {
        guard let worktree = worktree(withId: worktreeID) else { return }
        acpManager(for: worktree)?.refreshRecent()
    }

    /// Binds a request the Changes tab just created to the session picked in
    /// its "Shepherd with" line. `snapshot` is the review state the tab read
    /// after creating, and must describe the request at `url`. The request
    /// stays created whatever happens here: a failure only posts a message.
    func shepherdCreatedRequest(url: URL, sessionID: String, worktreeID: String, snapshot: ReviewLoopSnapshot?) async {
        guard let worktree = worktree(withId: worktreeID) else { return }
        guard let request = snapshot?.reviewRequest, request.url == url else {
            let label = snapshot?.remote?.kind.reviewRequestLabel ?? "PR"
            inAppNotifications.post(
                "Couldn't start shepherding the new \(label). Use Shepherd with… in the review drawer.",
                severity: .error,
                worktreeID: worktreeID
            )
            return
        }
        await shepherdWithSession(sessionID, worktree: worktree, request: request)
    }

    func deliverShepherdPrompt(
        sessionID: String,
        worktreeID: String,
        prompt: ShepherdPrompt,
        isStillWanted: @MainActor () -> Bool
    ) async -> ReviewShepherd.Delivery {
        guard let worktree = worktree(withId: worktreeID),
              let manager = acpManager(for: worktree)
        else { return .failed }
        return await core.deliverShepherdPrompt(
            sessionID: sessionID,
            worktreeID: worktreeID,
            prompt: prompt,
            isStillWanted: isStillWanted,
            in: manager
        )
    }

    func shepherdSessionState(sessionID: String, worktreeID: String) async -> ShepherdSessionState {
        guard let worktree = worktree(withId: worktreeID),
              let manager = acpManager(for: worktree)
        else { return .missing }
        return await core.shepherdSessionState(sessionID: sessionID, in: manager)
    }

    /// Runs `work` behind the loading state of Ship's prompt card: Ship
    /// reads git, gg or the code host before its card lands, and without it
    /// the click looks ignored. `work` sends its prompt with the card id it
    /// is given and returns whether the session took it; the recorded card
    /// then replaces the loading row in place. The row only appears once
    /// preparing outlasts `preparingShipRevealDelay`, so a fast Ship shows
    /// its card directly. A Ship already preparing for the session absorbs a
    /// repeat instead of sending a second prompt.
    func preparingShip(session: ACPSession?, _ work: (_ cardID: UUID) async -> Bool) async {
        let cardID = UUID()
        guard let session else {
            _ = await work(cardID)
            return
        }
        guard preparingShipSessionIDs.insert(session.id).inserted else { return }
        let reveal = Task { @MainActor in
            try? await Task.sleep(for: Self.preparingShipRevealDelay)
            guard !Task.isCancelled else { return }
            session.preparingAppAction = .init(id: cardID, status: Self.preparingShipStatus)
        }
        let handedOff = await work(cardID)
        reveal.cancel()
        preparingShipSessionIDs.remove(session.id)
        if !handedOff {
            Self.endPreparingShip(cardID, in: session)
        }
    }

    private static let preparingShipRevealDelay: Duration = .milliseconds(300)
    private static let preparingShipStatus = "Preparing to ship…"

    /// Shows the card's loading row as soon as the session takes its prompt:
    /// the runner records the card only after its own async preparation, and
    /// `preparingShip` stops its delayed reveal at the handoff. Runs before
    /// anything the runner scheduled, so the card or `endPreparingShip` still
    /// clears the row; a queued prompt's card shows in the queue instead.
    static func showPreparingShip(_ cardID: UUID, in session: ACPSession?) {
        guard let session, session.preparingAppAction == nil else { return }
        let row = ACPSession.PreparingAppAction(id: cardID, status: preparingShipStatus)
        guard !session.transcript.messages.contains(where: { $0.stableId == row.stableId }) else { return }
        session.preparingAppAction = row
    }

    /// Drops the card's loading row when its prompt ended without being
    /// recorded, such as when it was queued or failed to send.
    static func endPreparingShip(_ cardID: UUID, in session: ACPSession?) {
        guard let session, session.preparingAppAction?.id == cardID else { return }
        session.preparingAppAction = nil
    }

    /// The popover's Ship with agent button records an Alas action while
    /// asking the agent to commit what belongs to the work and call `pr_create`.
    /// `review` is the popover's review before push choice for this ship.
    func requestShepherdCreatePR(
        sessionID: String, worktree: Worktree, review: (enabled: Bool, reviewer: ReviewerChoice?)
    ) {
        core.shipReviewer.prepare(
            ShipReviewID(worktreeID: worktree.id, sessionID: sessionID),
            enabled: review.enabled,
            reviewer: review.reviewer
        )
        let session = acpManager(for: worktree)?.liveSession(for: sessionID)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await preparingShip(session: session) { cardID in
                await sendShepherdCreatePrompt(sessionID: sessionID, worktree: worktree, cardID: cardID)
            }
        }
    }

    /// Returns once the session took the prompt (true) or it was refused.
    private func sendShepherdCreatePrompt(sessionID: String, worktree: Worktree, cardID: UUID) async -> Bool {
        guard let manager = acpManager(for: worktree) else { return false }
        let remotes = (try? await GitService().remotes(worktreePath: worktree.path)) ?? []
        guard let kind = CodeHostRemoteDetector.detect(from: remotes)?.kind else {
            inAppNotifications.post(
                "No GitHub or GitLab remote for \(worktree.branch).",
                severity: .error,
                worktreeID: worktree.id
            )
            return false
        }
        let session = manager.liveSession(for: sessionID)
        var accepted = false
        await manager.sendPrompt(
            for: sessionID,
            text: ShepherdPromptBuilder.createPrompt(kind: kind),
            attachments: [],
            delegatedSource: .shipCreate(kind: kind, branch: worktree.branch, messageID: cardID),
            normalUserTurn: false,
            onAccepted: { [weak session] in
                accepted = true
                Self.showPreparingShip(cardID, in: session)
            }
        ) { [weak self, weak session] sent in
            Self.endPreparingShip(cardID, in: session)
            guard !sent else { return }
            self?.inAppNotifications.post(
                "Could not send the Ship with agent prompt to this session.",
                severity: .error,
                worktreeID: worktree.id
            )
        }
        return accepted
    }

    /// `/ship`: runs what the Ship popover would offer this session, fetching
    /// the branch's status first when nothing has it cached. In a gg stack
    /// worktree that is the stack's Ship.
    func shipFromCommand(session: ACPSession, worktree: Worktree) async {
        await preparingShip(session: session) { cardID in
            if shipsStack(sessionID: session.id, worktree: worktree) {
                await shipStackFromCommand(session: session, worktree: worktree, cardID: cardID)
            } else {
                await shipPRFromCommand(session: session, worktree: worktree, cardID: cardID)
            }
        }
    }

    private func shipPRFromCommand(session: ACPSession, worktree: Worktree, cardID: UUID) async -> Bool {
        var context = ShepherdSessionContext(sessionID: session.id, worktree: worktree, state: self)
        if context.request == nil, let bound = context.record ?? context.otherRecord {
            let fetched = await reviewShepherd.statusSnapshot(for: bound.id)
            context = ShepherdSessionContext(sessionID: session.id, worktree: worktree, state: self, fetched: fetched)
        } else if context.snapshot == nil {
            let fetched = await reviewShepherd.fetchSnapshot(
                worktreePath: worktree.path,
                baseBranch: shepherdBaseBranch(for: worktree)
            )
            context = ShepherdSessionContext(sessionID: session.id, worktree: worktree, state: self, fetched: fetched)
        }
        switch ShepherdShipAction.resolve(
            record: context.record,
            otherRecord: context.otherRecord,
            request: context.request,
            snapshot: context.snapshot,
            isBusy: session.transcript.streamingState != .idle
        ) {
        case .shepherding(let number):
            session.lastError = "This session already shepherds \(number). Its status is in the toolbar's \(number) button."
        case .adopt(let request):
            await shepherdWithSession(session.id, worktree: worktree, request: request)
        case .create:
            return await sendShepherdCreatePrompt(sessionID: session.id, worktree: worktree, cardID: cardID)
        case .unavailable(let reason):
            session.lastError = reason
        }
        return false
    }

    /// Binds `request` to an existing session and sends it the context
    /// prompt. A rebind keeps the record's toggles; a new binding starts from
    /// the Settings defaults.
    func shepherdWithSession(_ sessionID: String, worktree: Worktree, request: ReviewRequest) async {
        guard let rules = await shepherdRulesForBinding(worktree: worktree) else { return }
        core.releaseStackShepherds(forStandaloneBindOf: request, sessionID: sessionID, worktreeID: worktree.id)
        let toggles = shepherdToggles(worktree: worktree, request: request)
        await reviewShepherd.bind(
            sessionID: sessionID,
            worktreeID: worktree.id,
            request: request,
            baseBranch: request.baseRefName,
            autoFix: toggles.autoFix,
            autoMerge: toggles.autoMerge,
            maxFixAttempts: toggles.maxFixAttempts,
            contextRules: rules
        )
    }

    /// "New session" in the Changes drawer: launches the project's default
    /// chat agent with the context prompt as its first message (which also
    /// titles the session), then binds the request to that session.
    func shepherdWithNewSession(worktree: Worktree, request: ReviewRequest) async {
        guard let project = projects.first(where: { $0.id == worktree.projectId }) else { return }
        guard let agentID = defaultAgentID(projectId: project.id, worktreeRoot: worktree.path),
              ACPLaunchCatalog.spec(for: agentID) != nil
        else {
            inAppNotifications.post(
                "No chat agent is set up for \(project.name).",
                severity: .error,
                worktreeID: worktree.id
            )
            return
        }
        guard let rules = await shepherdRulesForBinding(worktree: worktree) else { return }
        let prompt = ShepherdPromptBuilder.bindPrompt(
            request: request,
            fix: ShepherdPolicy.problems(in: request, handled: []),
            rules: rules
        )
        let prepared = PreparedWorktreeACPPrompt(
            sessionID: UUID().uuidString, promptID: UUID(), text: prompt.text, card: prompt.card)
        do {
            try await launchWorktreeSurface(
                .acp(agentId: agentID, preparedPrompt: prepared),
                worktree: worktree,
                project: project
            )
        } catch {
            inAppNotifications.post(
                "Could not start \(agentID): \(error.localizedDescription)",
                severity: .error,
                worktreeID: worktree.id
            )
            return
        }
        // The launch returns normally when the session could not be opened
        // or its agent did not start, so check what it left behind, as
        // plugin tasks do.
        guard let session = acpManager(for: worktree)?.liveSession(for: prepared.sessionID) else {
            inAppNotifications.post(
                "Could not open a chat session for \(agentID) in \(worktree.branch).",
                severity: .error,
                worktreeID: worktree.id
            )
            return
        }
        if let reason = session.lastError {
            inAppNotifications.post(
                "\(agentID) could not start in \(worktree.branch): \(reason)",
                severity: .error,
                worktreeID: worktree.id
            )
            return
        }
        core.releaseStackShepherds(forStandaloneBindOf: request, sessionID: prepared.sessionID, worktreeID: worktree.id)
        let toggles = shepherdToggles(worktree: worktree, request: request)
        await reviewShepherd.bind(
            sessionID: prepared.sessionID,
            worktreeID: worktree.id,
            request: request,
            baseBranch: request.baseRefName,
            autoFix: toggles.autoFix,
            autoMerge: toggles.autoMerge,
            maxFixAttempts: toggles.maxFixAttempts,
            contextRules: nil
        )
    }

    // MARK: - Effects

    /// The rules a binding's context prompt carries, or nil after posting
    /// why they could not be read: binding without them would hide the
    /// repository's instructions from the session.
    func shepherdRulesForBinding(worktree: Worktree) async -> ShepherdRules? {
        do {
            return try await shepherdRules(worktreeID: worktree.id)
        } catch {
            inAppNotifications.post(
                "Couldn't start shepherding: \(error.localizedDescription)",
                severity: .error,
                worktreeID: worktree.id
            )
            return nil
        }
    }

    private func shepherdToggles(
        worktree: Worktree,
        request: ReviewRequest
    ) -> (autoFix: Bool, autoMerge: Bool, maxFixAttempts: Int) {
        let id = ShepherdRecordID(worktreeID: worktree.id, request: request)
        if let record = reviewShepherd.records[id], !record.phase.isTerminal {
            return (record.autoFix, record.autoMerge, record.fixAttemptBudget)
        }
        let defaults = config.changes.shepherd
        return (defaults.autoFix, defaults.autoMerge, defaults.maxFixAttempts)
    }

    private func shepherdWorktreeContext(_ worktreeID: String) -> ReviewShepherd.WorktreeContext? {
        guard let resolved = projectAndWorktree(withWorktreeId: worktreeID),
              !projectsManager.isWorktreeHidden(projectId: resolved.project.id, path: resolved.worktree.path)
        else { return nil }
        return ReviewShepherd.WorktreeContext(
            worktreeID: resolved.worktree.id,
            projectID: resolved.project.id,
            path: resolved.worktree.path,
            baseBranch: shepherdBaseBranch(for: resolved.worktree),
            isEligible: isShepherdEligible(resolved.worktree)
        )
    }

    /// Same membership test the worktree cleanup scanner uses: a checkout
    /// lists a member of this project at this path.
    private func isWorkspaceCheckoutMember(_ worktree: Worktree) -> Bool {
        let path = worktree.path.standardizedFileURL.path
        return workspacesManager.checkouts.contains { checkout in
            checkout.members.contains { member in
                member.projectID == worktree.projectId
                    && URL(fileURLWithPath: checkout.inAppWorktreePath(member.worktreePath)).standardizedFileURL.path == path
            }
        }
    }

    private func notifyShepherdEvent(_ event: ReviewShepherd.Event) {
        let message = ShepherdNotification.review(for: event) { record in
            projectAndWorktree(withWorktreeId: record.id.worktreeID)?.project.host
        }
        let record = message.record
        guard let resolved = projectAndWorktree(withWorktreeId: record.id.worktreeID) else { return }
        appendShepherdOutcomeCard(
            ShepherdNotification.outcomeCard(for: event), sessionID: record.sessionID, worktreeID: record.id.worktreeID)
        let agent = shepherdAgentKind(sessionID: record.sessionID, worktreeID: record.id.worktreeID)
        harness.notifications.notifyAlas(
            body: message.body,
            title: message.title,
            agent: agent,
            projectId: resolved.project.id,
            worktreeId: resolved.worktree.id,
            sessionId: record.sessionID,
            owner: record.owner
        )
        guard let escalation = message.escalation else { return }
        if escalation == .ownerGone {
            // No session left to flag: keep it in the worktree's attention history.
            guard let context = attentionContext(for: resolved.worktree) else { return }
            attentionStore.appendHistory(AttentionHistoryEvent(
                sourceKey: AttentionSourceKey(rawValue: "shepherd:\(record.id.storageKey):owner-gone"),
                fingerprint: "\(record.id.storageKey)|owner-gone|\(record.sessionID)",
                owner: context.owner,
                kind: .actionableFeedback,
                title: message.title,
                body: message.body,
                jumpTarget: .reviewRequest(number: record.id.requestNumber),
                display: context.display
            ))
        } else {
            // Same as MCP `notify` at attention level.
            harness.setExternalActivity(
                sessionId: record.sessionID,
                owner: record.owner,
                agent: agent,
                state: .awaitingInput,
                body: message.body,
                requiresUserInput: true
            )
        }
    }

    /// Adds a finished request's or stack's card to the owning session's
    /// transcript. Only a session this instance has live gets it; the
    /// notification goes out either way.
    func appendShepherdOutcomeCard(_ outcome: (card: ACPPromptCard, text: String)?, sessionID: String, worktreeID: String) {
        guard let outcome, let manager = acpManager(forWorktreeId: worktreeID) else { return }
        let card = ACPOutcomeCard(card: outcome.card, text: outcome.text)
        Task { @MainActor in
            _ = await manager.appendOutcomeCard(card, into: sessionID)
        }
    }

    func shepherdAgentKind(sessionID: String, worktreeID: String) -> AgentKind {
        let manager = acpManager(forWorktreeId: worktreeID)
        let agentID = manager?.liveSession(for: sessionID)?.agentId
            ?? manager?.cachedPersistedSessionRow(id: sessionID)?.agentId
        return agentID.map { ACPHarnessBridge.agentKind(for: $0) } ?? .codex
    }

    /// Settings > Changes > "Archive worktree after its PR merges": the
    /// normal archive path, which hides the worktree and stops its tabs
    /// without touching disk. `sessionID` owns the finished record; the
    /// worktree may hold other records owned by other sessions. A busy owner
    /// defers quietly: the shepherd tries again when its turn ends.
    /// `isStillWanted` false (the record was stopped or rebound while the
    /// owner's state was read) declines without archiving.
    func archiveShepherdWorktreeIfAllowed(
        _ worktreeID: String,
        sessionID: String,
        isStillWanted: @MainActor () -> Bool
    ) async -> ReviewShepherd.ArchiveResult {
        guard config.changes.shepherd.archiveAfterMerge,
              let resolved = projectAndWorktree(withWorktreeId: worktreeID),
              !projectsManager.isMain(resolved.worktree, in: resolved.project),
              !projectsManager.isWorktreeHidden(projectId: resolved.project.id, path: resolved.worktree.path)
        else { return .declined }
        let worktree = resolved.worktree
        // Archiving hides the worktree, and the shepherd then drops every record
        // in it, including one still watching another open request.
        if hasActiveShepherdRecord(worktreeID: worktreeID) {
            inAppNotifications.post(
                "Kept \(worktree.branch): another pull request in it is still shepherded.",
                severity: .information,
                worktreeID: worktreeID
            )
            return .declined
        }
        if await shepherdSessionState(sessionID: sessionID, worktreeID: worktreeID) == .busy {
            return .deferredBusy
        }
        // `archiveWorktree` would ask about unsaved edits in a modal prompt.
        guard tabs.tabIdsWithUnsavedChanges(forWorktree: worktreeID).isEmpty else {
            inAppNotifications.post(
                "Kept \(worktree.branch): it has unsaved editor changes.",
                severity: .information,
                worktreeID: worktreeID
            )
            return .declined
        }
        // The session state read suspends: the record, the setting or the
        // worktree may have changed meanwhile.
        guard isStillWanted(),
              config.changes.shepherd.archiveAfterMerge,
              !projectsManager.isWorktreeHidden(projectId: resolved.project.id, path: worktree.path),
              !hasActiveShepherdRecord(worktreeID: worktreeID)
        else { return .declined }
        archiveWorktree(worktree)
        return .archived
    }

    private func hasActiveShepherdRecord(worktreeID: String) -> Bool {
        reviewShepherd.records.values.contains { $0.id.worktreeID == worktreeID && !$0.phase.isTerminal }
            || stackShepherd.records.values.contains { $0.id.worktreeID == worktreeID && !$0.isFinished }
    }
}
