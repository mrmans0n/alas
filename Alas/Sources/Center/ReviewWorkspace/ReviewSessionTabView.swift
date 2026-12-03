import SwiftUI

struct ReviewSessionTabLoadToken: Equatable {
    private let id = UUID()
}

struct ReviewSessionTabLoadCoordinator {
    private(set) var activeToken: ReviewSessionTabLoadToken?

    mutating func begin() -> ReviewSessionTabLoadToken {
        let token = ReviewSessionTabLoadToken()
        activeToken = token
        return token
    }

    func canPublish(_ token: ReviewSessionTabLoadToken) -> Bool {
        activeToken == token
    }

    mutating func finish(_ token: ReviewSessionTabLoadToken) {
        guard activeToken == token else { return }
        activeToken = nil
    }
}

struct ReviewSessionCommentJumpConsumer {
    private var consumedSessionID: ReviewSessionID?
    private var consumedRequest: DiffReviewDraftCommentScrollCommand?

    mutating func consume(_ request: DiffReviewDraftCommentScrollCommand?, sessionID: ReviewSessionID, isLoaded: Bool) -> DiffReviewDraftCommentScrollCommand? {
        guard isLoaded, let request,
              consumedSessionID != sessionID || consumedRequest != request else { return nil }
        consumedSessionID = sessionID
        consumedRequest = request
        return request
    }
}

struct ReviewSessionTabLoadPublication {
    let record: ReviewSessionRecord
    let loaded: ReviewSessionLoadedContext
    let selectedFileID: DiffReviewFileID?
    let focusedDraftCommentID: String?
    let shouldPersistSelectionState: Bool

    static func initial(
        record: ReviewSessionRecord,
        loaded: ReviewSessionLoadedContext
    ) -> ReviewSessionTabLoadPublication {
        let fileIDs = loaded.session.summary.files.map(\.id)
        return ReviewSessionTabLoadPublication(
            record: record,
            loaded: loaded,
            selectedFileID: DiffReviewSurfaceSelectionSync.synchronizedSelection(
                current: record.selectedFileID,
                fileIDs: fileIDs
            ),
            focusedDraftCommentID: record.focusedCommentID,
            shouldPersistSelectionState: false
        )
    }
}

struct ProviderReviewPublishConfirmationState: Equatable {
    let commentID: String?
    let providerName: String
    let reviewIdentity: String
    let commentCount: Int
    let unpublishableMessages: [String]
    let allowedDecisions: [ProviderReviewDecision]
    /// "3 from Codex · 1 from you"; nil when the user wrote every comment.
    var authorBreakdown: String? = nil
}

struct ReviewSessionTabView: View {
    @Environment(\.designScale) private var scale
    let worktree: Worktree?
    let tabState: ReviewSessionTabState
    let appState: AppState?
    var onStartupRecoveryReady: () -> Void = {}
    var sessionStore: ReviewSessionStore
    var draftCommentStore: ReviewDraftCommentStore
    var loader: ReviewSessionLoader
    var feedbackSender: ReviewFeedbackAgentSender
    var providerRegistry: CodeHostProviderRegistry
    var loadsOnAppear: Bool
    var persistsState: Bool
    var now: () -> Date

    @Environment(\.theme) private var theme
    @State private var record: ReviewSessionRecord?
    @State private var loaded: ReviewSessionLoadedContext?
    /// The stored record while the first load runs, so the header can show
    /// before `record` is published.
    @State private var loadingRecord: ReviewSessionRecord?
    /// The review's files, still without diffs, while the first load runs.
    @State private var pendingSession: DiffReviewLoadedSession?
    @State private var loadedTrackedResolvedSHA: String?
    @State private var lspLeases = LSPServerLeaseSet()
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var selectedFileID: DiffReviewFileID?
    @State private var railCollapsed = false
    @State private var reviewSummaryCollapsed = false
    @State private var localLayoutMode = DiffLayoutMode.split
    @State private var localWrapLines = false
    @State private var localShowWhitespace = false
    @State private var draftCommentController: ReviewDraftCommentController?
    @State private var loadedDraftSessionID: ReviewDraftSessionID?
    @State private var focusedDraftCommentID: String?
    @State private var draftCommentScrollCommand: DiffReviewDraftCommentScrollCommand?
    @State private var draftCommentScrollController = DiffReviewDraftCommentScrollController()
    @State private var commentJumpConsumer = ReviewSessionCommentJumpConsumer()
    @State private var attentionCommentCommand: (submitted: DiffReviewDraftCommentScrollCommand, requested: DiffReviewDraftCommentScrollCommand)?
    @State private var focusedFeedbackID: String?
    @State private var inlineFeedbackScrollCommand: DiffReviewInlineFeedbackScrollCommand?
    @State private var inlineFeedbackScrollController = DiffReviewInlineFeedbackScrollController()
    @State private var loadCoordinator = ReviewSessionTabLoadCoordinator()
    @State private var loadGeneration = 0
    @State private var selectionPersister = ReviewSessionSelectionPersister()
    @State private var providerPublishConfirmation: ProviderReviewPublishConfirmationState?
    @State private var selectedProviderDecision = ProviderReviewDecision.comment
    @State private var providerReviewSummaryBody = ""
    /// The reviewed head is on no remote ref: the header says it isn't pushed.
    @State private var reviewedHeadIsLocalOnly = false
    @State private var isProviderPublishing = false
    @State private var providerPublishError: String?
    /// What a publish or thread change that went through could not finish:
    /// shown apart from failures, as a warning.
    @State private var providerPublishWarning: String?
    /// Threads with a reply or (un)resolve on its way to the provider: a
    /// second click on one is ignored until the first returns.
    @State private var providerThreadsInFlight: Set<String> = []
    /// What the tab's target is at now, for the agent review's stale check.
    @State private var tabReviewRevision: String?

    init(
        worktree: Worktree,
        tabState: ReviewSessionTabState,
        appState: AppState,
        onStartupRecoveryReady: @escaping () -> Void = {}
    ) {
        self.worktree = worktree
        self.tabState = tabState
        self.appState = appState
        self.onStartupRecoveryReady = onStartupRecoveryReady
        self.sessionStore = ReviewSessionStore()
        self.draftCommentStore = ReviewDraftCommentStore()
        self.loader = ReviewSessionLoader.production(appState: appState, worktree: worktree)
        self.feedbackSender = ReviewFeedbackAgentSender.production(appState: appState, worktreeID: worktree.id)
        self.providerRegistry = .live()
        self.loadsOnAppear = true
        self.persistsState = true
        self.now = Date.init
        self._selectedFileID = State(initialValue: tabState.selectedFileID)
        self._focusedDraftCommentID = State(initialValue: tabState.focusedCommentID)
    }

    private init(
        tabState: ReviewSessionTabState,
        record: ReviewSessionRecord?,
        loaded: ReviewSessionLoadedContext?,
        sessionStore: ReviewSessionStore = ReviewSessionStore(),
        draftCommentStore: ReviewDraftCommentStore = ReviewDraftCommentStore(),
        loader: ReviewSessionLoader = ReviewSessionLoader(),
        feedbackSender: ReviewFeedbackAgentSender,
        providerRegistry: CodeHostProviderRegistry = .live(),
        loadsOnAppear: Bool,
        persistsState: Bool,
        now: @escaping () -> Date = Date.init
    ) {
        self.worktree = nil
        self.tabState = tabState
        self.appState = nil
        self.sessionStore = sessionStore
        self.draftCommentStore = draftCommentStore
        self.loader = loader
        self.feedbackSender = feedbackSender
        self.providerRegistry = providerRegistry
        self.loadsOnAppear = loadsOnAppear
        self.persistsState = persistsState
        self.now = now
        self._record = State(initialValue: record)
        self._loaded = State(initialValue: loaded)
        self._loadedTrackedResolvedSHA = State(initialValue: Self.trackedResolvedSHA(in: record))
        self._selectedFileID = State(initialValue: record?.selectedFileID ?? tabState.selectedFileID)
        self._focusedDraftCommentID = State(initialValue: record?.focusedCommentID ?? tabState.focusedCommentID)
        if let record {
            let controller = ReviewDraftCommentController(
                sessionID: record.target.draftSessionID,
                store: draftCommentStore,
                didChange: Self.draftsDidChange(appState: appState, worktreeID: tabState.worktreeId, persistsState: persistsState)
            )
            try? controller.load()
            self._draftCommentController = State(initialValue: controller)
            self._loadedDraftSessionID = State(initialValue: record.target.draftSessionID)
        }
    }

    static func preview(record: ReviewSessionRecord, loaded: ReviewSessionLoadedContext) -> some View {
        ReviewSessionTabView(
            tabState: ReviewSessionTabState(worktreeId: record.target.worktreeID, record: record),
            record: record,
            loaded: loaded,
            feedbackSender: ReviewFeedbackAgentSender(availableTargets: { [] }, send: { _, _, _ in }),
            loadsOnAppear: false,
            persistsState: false
        )
    }

    static func testView(
        record: ReviewSessionRecord,
        loaded: ReviewSessionLoadedContext,
        sessionStore: ReviewSessionStore = ReviewSessionStore(),
        draftCommentStore: ReviewDraftCommentStore = ReviewDraftCommentStore(),
        provider: any CodeHostProvider
    ) -> some View {
        ReviewSessionTabView(
            tabState: ReviewSessionTabState(worktreeId: record.target.worktreeID, record: record),
            record: record,
            loaded: loaded,
            sessionStore: sessionStore,
            draftCommentStore: draftCommentStore,
            feedbackSender: ReviewFeedbackAgentSender(availableTargets: { [] }, send: { _, _, _ in }),
            providerRegistry: CodeHostProviderRegistry(providers: [provider.kind: provider]),
            loadsOnAppear: false,
            persistsState: false
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(theme.color("line"))
            if let context = tabReviewContext,
               let line = ReviewTabReviewPresentation.line(
                   context.record, reviewerName: context.labeler.name(context.record?.reviewer),
                   fileCount: loaded?.session.files.count
               ) {
                ShipReviewLineView(line: line) { performTabReviewAction($0) }
                    .padding(.horizontal, scale.space[4])
                    .padding(.vertical, scale.space[2])
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.color("bg-2"))
                    .accessibilityIdentifier("review-tab-review-status")
                Divider().overlay(theme.color("line"))
            }
            if let verdict = record?.verdict {
                ReviewVerdictBanner(
                    verdict: verdict,
                    context: verdictContext,
                    actions: verdictActions,
                    now: now
                )
                Divider().overlay(theme.color("line"))
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.color("bg-1"))
        .overlay(providerPublishConfirmationOverlay)
        .task(id: loadTaskID) {
            guard loadsOnAppear else { return }
            let token = beginLoadReviewSession()
            if await loadReviewSession(token: token) {
                onStartupRecoveryReady()
            }
        }
        .task(id: reviewedHeadCheckID) {
            await checkReviewedHeadOnRemote()
        }
        .task(id: tabReviewRevisionCheckID) {
            guard !tabReviewRevisionCheckID.isEmpty, let target = headerRecord?.target else {
                tabReviewRevision = nil
                return
            }
            tabReviewRevision = await appState?.core.tabReviewer.currentRevision(of: target)
        }
        .onReceive(NotificationCenter.default.publisher(for: .alasReviewDraftCommentsDidChangeExternally)) { _ in
            selectionPersister.flush()
            try? draftCommentController?.load()
            if let refreshed = try? sessionStore.load(id: tabState.sessionID) {
                record = refreshed
            }
        }
        .onChange(of: tabState.sessionID) { _, _ in
            rekeyDraftControllerForCurrentSession()
        }
        .onChange(of: tabState.commentScrollRequest, initial: true) { _, request in
            revealRequestedComment(request)
        }
        .onDisappear {
            selectionPersister.flush()
        }
    }

    // MARK: - Verdict banner

    /// The ship review round this session holds, with its record.
    private var shipRound: (id: ShipReviewID, record: ShipReviewRecord, round: ShipReviewRound)? {
        guard let appState, let sessionID = record?.id else { return nil }
        for (id, shipRecord) in appState.core.shipReviewer.records {
            if let round = shipRecord.rounds.last(where: { $0.reviewSessionID == sessionID }) {
                return (id, shipRecord, round)
            }
        }
        return nil
    }

    /// A ship round's context, or else the tab's own agent review's.
    private var verdictContext: ReviewVerdictContext? {
        if shipRound != nil { return shipVerdictContext }
        guard let appState, let record = tabReviewRecord, let round = record.rounds.last else { return nil }
        let reviewerLive = record.reviewerSessionID.flatMap { appState.acpManager(forSession: $0)?.liveSession(for: $0) } != nil
        let reviewAgain: ReviewAgainEmphasis? = if record.phase.isReviewing {
            nil
        } else if ReviewTabReviewPresentation.isStale(record, currentRevision: tabReviewRevision) {
            .primary
        } else {
            .normal
        }
        return ReviewVerdictContext(
            reviewerLabel: round.reviewerLabel,
            metaPrefix: ReviewTabReviewPresentation.metaPrefix(round: round, currentRevision: tabReviewRevision),
            reviewAgain: reviewAgain,
            reviewerSessionLive: reviewerLive
        )
    }

    private var verdictActions: ReviewVerdictBannerActions {
        if shipRound != nil { return shipActions }
        guard let appState, let worktree else { return ReviewVerdictBannerActions() }
        let sessionID = tabState.sessionID
        return ReviewVerdictBannerActions(
            reviewAgain: { appState.startTabReview(sessionID, worktree: worktree) },
            openReviewerSession: { appState.openTabReviewerSession(sessionID) }
        )
    }

    private var shipVerdictContext: ReviewVerdictContext? {
        guard let appState, let sessionID = record?.id, let ship = shipRound else { return nil }
        let shipRecord = ship.record
        let isLive = ShipReviewPresentation.isLiveRound(shipRecord, roundSessionID: sessionID)
        let actions = ShipReviewPresentation.bannerActions(record: shipRecord, roundSessionID: sessionID)
        let sent: Bool = {
            guard !ship.round.isClean else { return false }
            guard isLive else { return true }
            switch shipRecord.phase {
            case .awaitingFix, .pushing: return true
            case .idle, .reviewing, .stopped: return false
            }
        }()
        let ownerTitle = appState.acpManager(forSession: ship.id.sessionID)?
            .liveSession(for: ship.id.sessionID)?.title
        let reviewerLive = shipRecord.reviewerSessionID.flatMap { id in
            appState.acpManager(forSession: id)?.liveSession(for: id)
        } != nil
        return ReviewVerdictContext(
            reviewerLabel: ship.round.reviewerLabel,
            metaPrefix: "reviewed \(ship.round.headSHA.prefix(7)) · round \(ship.round.number) of \(shipRecord.maxRounds)",
            note: sent ? "Sent to \(ownerTitle ?? "owner") session" : nil,
            reviewAgain: actions.contains(.retry) ? .normal : nil,
            canShipAnyway: actions.contains(.shipAnyway),
            reviewerSessionLive: reviewerLive
        )
    }

    private var shipActions: ReviewVerdictBannerActions {
        guard let appState, let ship = shipRound else { return ReviewVerdictBannerActions() }
        let id = ship.id
        let headSHA = ship.round.headSHA
        return ReviewVerdictBannerActions(
            reviewAgain: { appState.retryShipReview(id) },
            shipAnyway: { appState.shipReviewedHead(id, headSHA: headSHA) },
            openReviewerSession: { appState.openReviewerSession(id) }
        )
    }

    // MARK: - Agent review

    private var tabReviewRecord: ReviewTabReviewRecord? {
        appState?.core.tabReviewer.record(for: tabState.sessionID)
    }

    /// Nil for a ship round's session, which Ship reviews, and in previews.
    private var tabReviewContext: ReviewTabReviewContext? {
        guard let appState, let worktree, shipRound == nil else { return nil }
        return ReviewTabReviewContext(sessionID: tabState.sessionID, worktree: worktree, state: appState)
    }

    /// Reruns the stale check when the tab reloads or a round lands, and for
    /// targets that follow the working tree when the worktree's changes
    /// move: the tab doesn't reload its diff on edits. Other targets only
    /// move with HEAD or the provider, which a reload already covers.
    private var tabReviewRevisionCheckID: String {
        guard let latest = tabReviewRecord?.rounds.last else { return "" }
        let followsWorkingTree = switch headerRecord?.target.kind {
        case .localChanges, .draftCommit, .branchWithLocalChanges, .sinceSnapshot, .draftReviewRequest: true
        default: false
        }
        let changes = followsWorkingTree
            ? appState?.rightPaneStore.activeState(worktreeId: tabState.worktreeId)?.changesGeneration ?? 0
            : 0
        return "\(loadTaskID):\(changes):\(latest.number)"
    }

    private func performTabReviewAction(_ action: ShipReviewLineAction) {
        guard let appState else { return }
        switch action {
        case .openSession: appState.openTabReviewerSession(tabState.sessionID)
        case .stop: appState.stopTabReview(tabState.sessionID)
        case .retry, .reviewNow: appState.retryTabReview(tabState.sessionID)
        case .openReview, .shipAnyway, .sendToSession, .allow: break
        }
    }

    /// Reruns the remote check once the ship review pushes or passes the head.
    private var reviewedHeadCheckID: String {
        guard let sha = reviewedHeadSHA else { return "" }
        let ship = shipRound?.record
        let passed = ship?.passedSHAs.contains(sha) ?? false
        return "\(sha):\(passed):\(ship.map { String(describing: $0.phase) } ?? "")"
    }

    /// The head a commit or range review is pinned to.
    private var reviewedHeadSHA: String? {
        switch headerRecord?.target.payload {
        case .commit(let sha): sha
        case .commitRange(_, let head): head
        case .branch(_, let head) where head.count == 40 && head.allSatisfy(\.isHexDigit): head
        default: nil
        }
    }

    /// `git branch -r --contains <sha>` once per head: empty means no push has it.
    private func checkReviewedHeadOnRemote() async {
        guard let sha = reviewedHeadSHA, let path = headerRecord?.target.repositoryPath else {
            reviewedHeadIsLocalOnly = false
            return
        }
        guard let result = try? await Process.git(["branch", "-r", "--contains", sha], cwd: path),
              result.exitCode == 0 else {
            reviewedHeadIsLocalOnly = false
            return
        }
        reviewedHeadIsLocalOnly = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var loadTaskID: String {
        let revisionGeneration: Int
        if let appState, case .trackedCommit = record?.target.payload {
            revisionGeneration = appState.revisionChangeGeneration(worktreeID: tabState.worktreeId)
        } else {
            revisionGeneration = 0
        }
        let retargetGeneration = appState?.reviewSessionRetargetGeneration(sessionID: tabState.sessionID) ?? 0
        return "\(tabState.sessionID.rawValue):\(loadGeneration):\(revisionGeneration):\(retargetGeneration)"
    }

    private var lspLeaseInputs: [LSPServerLeaseSet.Input] {
        guard let appState, let worktree, let files = loaded?.session.files else { return [] }
        return LSPServerLeaseSet.inputs(
            worktreeRoot: worktree.path,
            relativePaths: files.map(\.summary.path),
            registry: appState.lsp.activeRegistry
        )
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: scale.space[3]) {
                Image(systemName: "text.badge.checkmark")
                    .font(scale.emphasisFont)
                    .foregroundColor(theme.color("accent"))
                VStack(alignment: .leading, spacing: scale.space[0]) {
                    Text(headerRecord?.target.title ?? tabState.title)
                        .font(scale.titleFont)
                        .foregroundColor(theme.color("fg"))
                        .lineLimit(1)
                        .accessibilityLabel(headerRecord?.target.title ?? tabState.title)
                    if let sourceDescription = headerRecord?.target.sourceDescription {
                        Text(sourceDescription + (reviewedHeadIsLocalOnly ? " · local, not pushed" : ""))
                            .font(scale.metaFont)
                            .foregroundColor(theme.color("fg-muted"))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                if let appState {
                    LSPServerChipStrip(chips: lspLeases.chips, appState: appState)
                }
                if let providerDescription = headerRecord?.target.providerDescription {
                    Text(providerDescription)
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(theme.color("fg-muted"))
                        .lineLimit(1)
                }
                if let context = tabReviewContext, let appState, let worktree {
                    let sessionID = tabState.sessionID
                    ReviewTabReviewButton(
                        context: context,
                        start: { appState.startTabReview(sessionID, worktree: worktree) },
                        stop: { appState.stopTabReview(sessionID) },
                        setReviewer: { appState.core.tabReviewer.setReviewer($0, for: sessionID, worktreeID: worktree.id) }
                    )
                }
            }
            if showsTrackedRevisionRow {
                trackedRevisionRow.padding(.top, scale.space[2])
            }
        }
        .padding(.horizontal, scale.space[4])
        .padding(.vertical, scale.space[2])
        .background(theme.color("bg-2"))
        .lspServerLeases(lspLeases, inputs: lspLeaseInputs, manager: appState?.lsp)
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "review-session-title",
                label: headerRecord?.target.title ?? tabState.title
            )
        )
    }

    private var headerRecord: ReviewSessionRecord? {
        record ?? loadingRecord
    }

    private var trackedRevision: TrackedRevision? {
        guard case .trackedCommit(let revision) = record?.target.payload else { return nil }
        return revision
    }

    private var showsTrackedRevisionRow: Bool {
        trackedRevision != nil || record?.target.kind == .commit
    }

    private var trackedRevisionRow: some View {
        RevisionFollowControl(
            presentation: RevisionFollowPresentation(
                fixedSHA: fixedReviewSHA,
                revision: trackedRevision,
                refreshError: trackedRevision == nil ? nil : loadError
            ),
            worktreeID: worktree?.id ?? tabState.worktreeId,
            tabID: tabState.id,
            accessibilityPrefix: "review-session-revision",
            appState: appState,
            followedTarget: trackedRevision?.target,
            isRefreshing: isLoading && trackedRevision != nil,
            onAcceptPendingCheckout: acceptPendingCheckout,
            onRetry: { loadGeneration += 1 }
        )
    }

    private var fixedReviewSHA: String {
        if case .commit(let sha) = record?.target.payload { return sha }
        return trackedRevision?.resolvedSHA ?? "commit"
    }

    @MainActor
    private func acceptPendingCheckout() {
        guard let worktree, let appState else { return }
        appState.acceptTrackedRevisionCheckout(worktreeID: worktree.id, tabID: tabState.id)
    }

    /// The loaded review or, while the first load runs, its file list. One
    /// branch for both, so the surface keeps its state as the diffs arrive.
    private var displayedContext: (context: ReviewSessionLoadedContext, isPartial: Bool)? {
        if let loaded { return (loaded, false) }
        guard isLoading, let pendingSession, let target = headerRecord?.target else { return nil }
        return (
            ReviewSessionLoadedContext(session: pendingSession, target: target, providerContext: nil),
            true
        )
    }

    @ViewBuilder
    private var content: some View {
        if let displayed = displayedContext, !displayed.context.session.files.isEmpty {
            reviewSurface(displayed.context, isPartial: displayed.isPartial)
        } else if isLoading {
            DiffReviewLoadingSkeleton(railCollapsed: railCollapsed)
        } else if let loaded, loaded.session.files.isEmpty {
            emptyReviewState()
        } else if let loadError {
            stateView(title: "Could not load review session", detail: loadError, color: theme.color("del"), showsRetry: loadsOnAppear)
        } else {
            stateView(title: "No review session loaded", detail: nil, color: theme.color("fg-dim"), showsRetry: false)
        }
    }

    private func emptyReviewState() -> some View {
        VStack(spacing: 0) {
            if trackedRevision == nil, let loadError, !loadError.isEmpty {
                trackedRefreshErrorBanner(loadError)
            }
            stateView(title: "No files to review", detail: "This review session has no file diffs.", color: theme.color("fg-dim"), showsRetry: false)
        }
    }

    private func stateView(title: String, detail: String?, color: Color, showsRetry: Bool) -> some View {
        VStack(spacing: scale.space[3]) {
            Text(title)
                .font(scale.titleFont)
                .foregroundColor(color)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-muted"))
                    .multilineTextAlignment(.center)
            }
            if showsRetry {
                Button("Retry") {
                    loadGeneration += 1
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.color("bg-1"))
    }

    /// A partial review lists files whose diffs are still loading; commenting
    /// and feedback wait for the full load.
    private func reviewSurface(_ loaded: ReviewSessionLoadedContext, isPartial: Bool) -> some View {
        VStack(spacing: 0) {
            if let providerPublishError, !providerPublishError.isEmpty {
                providerBanner(providerPublishError, color: "del", identifier: "review-session-provider-error") {
                    self.providerPublishError = nil
                }
            }
            if let providerPublishWarning, !providerPublishWarning.isEmpty {
                providerBanner(providerPublishWarning, color: "warn", identifier: "review-session-provider-warning") {
                    self.providerPublishWarning = nil
                }
            }
            if trackedRevision == nil, let loadError, !loadError.isEmpty {
                trackedRefreshErrorBanner(loadError)
            }
            DiffReviewSurface(
                session: loaded.session,
                selectedFileID: Binding(
                    get: { selectedFileID },
                    set: { setSelectedFileID($0, persist: true) }
                ),
                railCollapsed: $railCollapsed,
                reviewSummaryCollapsed: $reviewSummaryCollapsed,
                layoutMode: layoutModeBinding,
                wrapLines: wrapLinesBinding,
                showWhitespace: showWhitespaceBinding,
                codeFontFamily: appState?.config.code.fontFamily ?? "",
                codeFontSize: CGFloat(appState?.config.code.fontSize ?? 13),
                showsSourceBadges: true,
                showsRailDisplayControls: true,
                showsDraftSummaryRail: true,
                allowsDraftCommentCreation: !isPartial,
                allowsNonLineDraftCommentCreation: !isPartial,
                lspContextForFile: makeLSPContext,
                inlineFeedbackByFileID: inlineFeedbackByFileID(for: loaded),
                focusedFeedbackID: focusedFeedbackID,
                inlineFeedbackScrollCommand: inlineFeedbackScrollCommand,
                inlineFeedbackActions: isPartial ? DiffReviewInlineFeedbackActions() : inlineFeedbackActions(for: loaded),
                onSelectInlineFeedback: selectInlineFeedback,
                reviewFeedbackTarget: loaded.feedbackTarget,
                draftCommentsByFileID: ReviewDraftCommentGrouping.commentsByFileID(draftCommentController?.comments ?? []),
                focusedDraftCommentID: focusedDraftCommentID,
                draftCommentScrollCommand: draftCommentScrollCommand,
                draftCommentActions: isPartial ? ReviewDraftCommentActions() : draftCommentActions(for: loaded),
                onSelectDraftComment: selectDraftComment,
                onSaveDraftComment: saveDraftComment,
                onDraftCommentReveal: { command, succeeded in
                    let requested = attentionCommentCommand?.submitted == command ? attentionCommentCommand?.requested : nil
                    completeAttentionCommentReveal(requested ?? command, succeeded: succeeded)
                }
            )
            .environment(\.reviewDraftSummaryRailStatus, ReviewDraftSummaryRailStatus(record: record))
        }
    }

    private func trackedRefreshErrorBanner(_ message: String) -> some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "exclamationmark.triangle")
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(theme.color("del"))
            Text(message)
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg"))
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("Retry") {
                loadGeneration += 1
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .accessibilityIdentifier("review-session-revision-error-retry")
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .background(theme.color("del").opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.color("line"))
                .frame(height: 1)
        }
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "review-session-revision-error",
                label: message
            )
        )
    }

    private func providerBanner(
        _ message: String, color: String, identifier: String, dismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "exclamationmark.triangle")
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(theme.color(color))
            Text(message)
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg"))
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(scale.meta.font(weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundColor(theme.color("fg-muted"))
            .help("Dismiss")
            .accessibilityIdentifier("\(identifier)-dismiss")
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .background(theme.color(color).opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.color("line"))
                .frame(height: 1)
        }
        .background(
            DiffReviewAccessibilityMarker(
                identifier: identifier,
                label: message
            )
        )
    }

    private var layoutModeBinding: Binding<DiffLayoutMode> {
        guard let appState else { return $localLayoutMode }
        return DiffPreferenceBindings(
            appState: appState,
            wrapLines: $localWrapLines,
            showWhitespace: $localShowWhitespace
        ).layoutMode
    }

    private var wrapLinesBinding: Binding<Bool> {
        guard let appState else { return $localWrapLines }
        return DiffPreferenceBindings(
            appState: appState,
            wrapLines: $localWrapLines,
            showWhitespace: $localShowWhitespace
        ).wrapLines
    }

    private var showWhitespaceBinding: Binding<Bool> {
        $localShowWhitespace
    }

    private func makeLSPContext(_ file: DiffReviewFileSectionModel) -> DiffPaneLSPContext? {
        guard let appState, let worktree else { return nil }
        let relativePath = file.summary.path
        let fileURL = worktree.path.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let language = appState.lsp.language(forPath: relativePath)
        else {
            return nil
        }
        return DiffPaneLSPContext(
            worktreeId: worktree.id,
            worktreeRoot: worktree.path,
            relativePath: relativePath,
            language: language,
            lsp: appState.lsp,
            openTarget: { url, line, character in
                openLSPTarget(
                    url: url,
                    originatingRelativePath: relativePath,
                    language: language,
                    line: line,
                    character: character
                )
            }
        )
    }

    private func openLSPTarget(
        url: URL,
        originatingRelativePath: String,
        language: String,
        line: Int,
        character: Int
    ) {
        guard let appState, let worktree else { return }
        let prefix = worktree.path.path + "/"
        if url.path.hasPrefix(prefix) {
            let relativeTarget = String(url.path.dropFirst(prefix.count))
            appState.tabs.openEditor(
                worktreeId: worktree.id,
                relativePath: relativeTarget,
                revealLine: line,
                revealCharacter: character
            )
        } else {
            appState.tabs.openExternalEditor(
                worktreeId: worktree.id,
                absoluteURL: url,
                revealLine: line,
                revealCharacter: character,
                originatingRelativePath: originatingRelativePath,
                originatingWorktreeRoot: worktree.path,
                language: language
            )
        }
    }

    private func beginLoadReviewSession() -> ReviewSessionTabLoadToken {
        let token = loadCoordinator.begin()
        isLoading = loaded == nil
        pendingSession = nil
        loadError = nil
        return token
    }

    private func loadReviewSession(token: ReviewSessionTabLoadToken) async -> Bool {
        selectionPersister.flush()
        do {
            guard let storedRecord = try sessionStore.load(id: tabState.sessionID) else {
                throw ReviewSessionTabError.missingSession(tabState.sessionID)
            }
            if record == nil { loadingRecord = storedRecord }

            let resolvedRecord: (record: ReviewSessionRecord, paused: Bool)
            let refreshError: String?
            do {
                resolvedRecord = try await resolveTrackedRecordForLoad(storedRecord)
                refreshError = nil
            } catch {
                guard case .trackedCommit = storedRecord.target.payload else { throw error }
                resolvedRecord = (storedRecord, false)
                refreshError = error.localizedDescription
            }
            guard loadCoordinator.canPublish(token) else { return false }
            var refreshedRecord = mergeLatestMutableFields(into: resolvedRecord.record, fallback: storedRecord)
            if let loaded,
               Self.canReuseLoadedTrackedDiff(
                   loadedTrackedResolvedSHA: loadedTrackedResolvedSHA,
                   refreshedRecord: refreshedRecord
               ) {
                if refreshedRecord.target != storedRecord.target {
                    try sessionStore.save(refreshedRecord)
                }
                record = refreshedRecord
                self.loaded = loaded.replacingFeedbackTarget(for: refreshedRecord.target)
                loadedTrackedResolvedSHA = Self.trackedResolvedSHA(in: refreshedRecord)
                loadError = refreshError
                loadDraftCommentController(for: refreshedRecord)
                isLoading = false
                loadCoordinator.finish(token)
                revealRequestedComment(tabState.commentScrollRequest)
                return true
            }
            if resolvedRecord.paused, refreshedRecord.target != storedRecord.target {
                try sessionStore.save(refreshedRecord)
            }

            let seed = appState?.tabs.takeReviewSessionSeed(sessionID: tabState.sessionID, target: refreshedRecord.target)
            let loadedContext: ReviewSessionLoadedContext
            if let seed {
                loadedContext = ReviewSessionLoadedContext(session: seed.session, target: refreshedRecord.target, providerContext: nil)
            } else {
                loadedContext = try await loader.load(target: refreshedRecord.target) { session in
                    guard loadCoordinator.canPublish(token), loaded == nil else { return }
                    if pendingSession == nil {
                        selectedFileID = DiffReviewSurfaceSelectionSync.synchronizedSelection(
                            current: storedRecord.selectedFileID,
                            fileIDs: session.summary.files.map(\.id)
                        )
                    }
                    pendingSession = session
                }
            }
            guard loadCoordinator.canPublish(token) else { return false }
            refreshedRecord = mergeLatestMutableFields(into: refreshedRecord, fallback: storedRecord)
            if !resolvedRecord.paused, refreshedRecord.target != storedRecord.target {
                try sessionStore.save(refreshedRecord)
            }
            if refreshedRecord.selectedFileID == nil, let seededSelection = seed?.selectedFileID {
                refreshedRecord.selectedFileID = seededSelection
                try sessionStore.save(refreshedRecord)
            }

            // A file picked while the list showed beats the stored selection.
            let partialSelection = pendingSession != nil ? selectedFileID : nil
            publishInitialLoad(
                ReviewSessionTabLoadPublication.initial(
                    record: refreshedRecord,
                    loaded: loadedContext
                )
            )
            pendingSession = nil
            if let partialSelection, loadedContext.session.summary.files.contains(where: { $0.id == partialSelection }) {
                setSelectedFileID(partialSelection, persist: true)
            }
            loadError = refreshError
            loadDraftCommentController(for: refreshedRecord)
            isLoading = false
            loadCoordinator.finish(token)
            revealRequestedComment(tabState.commentScrollRequest)
            return true
        } catch is CancellationError {
            guard loadCoordinator.canPublish(token) else { return false }
            pendingSession = nil
            isLoading = false
            loadCoordinator.finish(token)
            return false
        } catch {
            guard loadCoordinator.canPublish(token) else { return false }
            pendingSession = nil
            loadError = error.localizedDescription
            isLoading = false
            loadCoordinator.finish(token)
            if let request = tabState.commentScrollRequest { completeAttentionCommentReveal(request, succeeded: false) }
            return true
        }
    }

    private func mergeLatestMutableFields(
        into refreshedRecord: ReviewSessionRecord,
        fallback: ReviewSessionRecord
    ) -> ReviewSessionRecord {
        let latestRecord = (try? sessionStore.load(id: refreshedRecord.id)) ?? fallback
        var merged = refreshedRecord
        merged.selectedFileID = latestRecord.selectedFileID
        merged.focusedCommentID = latestRecord.focusedCommentID
        merged.handoffs = latestRecord.handoffs
        merged.lastSendError = latestRecord.lastSendError
        if Self.trackedResolvedSHA(in: latestRecord) == Self.trackedResolvedSHA(in: refreshedRecord) {
            merged.status = latestRecord.status
            merged.verdict = latestRecord.verdict
            merged.updatedAt = latestRecord.updatedAt
        }
        return merged
    }

    static func canReuseLoadedTrackedDiff(
        loadedTrackedResolvedSHA: String?,
        refreshedRecord: ReviewSessionRecord
    ) -> Bool {
        guard case .trackedCommit = refreshedRecord.target.payload else { return false }
        return loadedTrackedResolvedSHA == trackedResolvedSHA(in: refreshedRecord)
    }

    private static func trackedResolvedSHA(in record: ReviewSessionRecord?) -> String? {
        guard case .trackedCommit(let revision) = record?.target.payload else { return nil }
        return revision.resolvedSHA
    }

    private func resolveTrackedRecordForLoad(
        _ storedRecord: ReviewSessionRecord
    ) async throws -> (record: ReviewSessionRecord, paused: Bool) {
        guard let worktree, case .trackedCommit(let revision) = storedRecord.target.payload else {
            return (storedRecord, false)
        }
        let candidate: TrackedRevisionCandidate
        do {
            candidate = try await TrackedRevisionResolver.live.resolve(
                at: worktree.path,
                target: revision.target
            )
        } catch {
            guard case .stall(let stalled) = TrackedRevisionPolicy.evaluate(current: revision, error: error) else {
                throw error
            }
            let target = storedRecord.target.updatingTrackedRevision(stalled, title: storedRecord.target.title)
            return (
                storedRecord.retargetingCommit(to: target, resolvedSHAChanged: false, now: now()),
                true
            )
        }
        switch TrackedRevisionPolicy.evaluate(current: revision, candidate: candidate) {
        case .unchanged(let updated):
            let target = storedRecord.target.updatingTrackedRevision(updated, title: storedRecord.target.title)
            return (
                storedRecord.retargetingCommit(
                    to: target,
                    resolvedSHAChanged: false,
                    now: now()
                ),
                false
            )
        case .follow(let updated):
            let target = storedRecord.target.updatingTrackedRevision(updated, title: "Review \(updated.target.displayLabel)")
            return (
                storedRecord.retargetingCommit(
                    to: target,
                    resolvedSHAChanged: true,
                    now: now()
                ),
                false
            )
        case .pause(let updated), .stall(let updated):
            let target = storedRecord.target.updatingTrackedRevision(updated, title: storedRecord.target.title)
            return (
                storedRecord.retargetingCommit(
                    to: target,
                    resolvedSHAChanged: false,
                    now: now()
                ),
                true
            )
        }
    }

    private func publishInitialLoad(_ publication: ReviewSessionTabLoadPublication) {
        record = publication.record
        loaded = publication.loaded
        loadedTrackedResolvedSHA = Self.trackedResolvedSHA(in: publication.record)
        selectedFileID = publication.selectedFileID
        focusedDraftCommentID = publication.focusedDraftCommentID
    }

    private func loadDraftCommentController(for record: ReviewSessionRecord) {
        let sessionID = record.target.draftSessionID
        if loadedDraftSessionID != sessionID {
            draftCommentController = ReviewDraftCommentController(
                sessionID: sessionID,
                store: draftCommentStore,
                didChange: Self.draftsDidChange(appState: appState, worktreeID: tabState.worktreeId, persistsState: persistsState)
            )
            loadedDraftSessionID = sessionID
            draftCommentScrollCommand = nil
        }
        do {
            try draftCommentController?.load()
            revealRequestedComment(tabState.commentScrollRequest)
        } catch {
            // Draft comment load failures stay non-blocking; the controller keeps the error.
        }
    }

    private func rekeyDraftControllerForCurrentSession() {
        selectionPersister.flush()
        guard persistsState,
              let refreshed = try? sessionStore.load(id: tabState.sessionID)
        else { return }
        record = refreshed
        loadDraftCommentController(for: refreshed)
    }

    private func draftCommentActions(for loaded: ReviewSessionLoadedContext) -> ReviewDraftCommentActions {
        let handoffOriginRecordID = record?.id
        var actions = ReviewDraftWorkspaceActions.make(
            controller: draftCommentController,
            sender: feedbackSender.recordingReviewedWorkingTree(
                persistsState ? loaded.reviewedWorkingTree : nil,
                worktreeID: tabState.worktreeId
            ),
            sessionID: tabState.sessionID,
            recordHandoff: { handoff in
                recordSessionHandoff(handoff, originRecordID: handoffOriginRecordID)
                // Paired Macs and phones following this worktree show which comments were sent.
                if persistsState { appState?.host.reviews.didChange(worktreeID: tabState.worktreeId) }
            },
            recordSendFailure: { error in
                recordSessionSendFailure(error, originRecordID: handoffOriginRecordID)
            },
            worktreeID: persistsState ? tabState.worktreeId : nil,
            now: now,
            sessionStore: { sessionStore },
            acknowledgeCommentAttention: { comment in
                guard let worktree else { return }
                appState?.acknowledgeReviewCommentAttention(worktreeID: worktree.id, commentID: comment.id)
            }
        )
        let baseAvailability = actions.availability
        actions.availability = { comment in
            var availability = baseAvailability(comment)
            availability.canPublishProvider = canPublishProvider(comment, in: loaded)
            return availability
        }
        actions.canPublishReview = {
            canPublishProviderReview(in: loaded)
        }
        actions.publishProvider = { comment in
            openProviderPublishConfirmation(commentID: comment.id, loaded: loaded)
        }
        actions.publishReview = {
            openProviderPublishConfirmation(commentID: nil, loaded: loaded)
        }
        return actions
    }

    private func makeProviderMutationController(for loaded: ReviewSessionLoadedContext) -> ProviderReviewMutationController? {
        Self.makeProviderMutationController(
            loaded: loaded,
            draftCommentController: draftCommentController,
            providerRegistry: providerRegistry,
            now: now
        )
    }

    private func canPublishProvider(_ comment: ReviewDraftComment, in loaded: ReviewSessionLoadedContext) -> Bool {
        guard loaded.providerContext != nil else { return false }
        return !ProviderReviewPublishPlanner.publishableDrafts([comment]).isEmpty
    }

    private func canPublishProviderReview(in loaded: ReviewSessionLoadedContext) -> Bool {
        guard let providerContext = loaded.providerContext,
              let provider = providerRegistry.provider(for: providerContext.remote.kind)
        else { return false }
        let capabilities = provider.capabilities
        return capabilities.canComment
            || capabilities.canSubmitReview
            || capabilities.canSubmitReview
    }

    private func openProviderPublishConfirmation(commentID: String?, loaded: ReviewSessionLoadedContext) {
        guard let providerContext = loaded.providerContext,
              let provider = providerRegistry.provider(for: providerContext.remote.kind)
        else { return }
        let comments = providerPublishableComments(commentID: commentID)
        let unpublishableMessages = providerUnpublishableMessages(commentID: commentID)
        guard commentID == nil || !comments.isEmpty || !unpublishableMessages.isEmpty else { return }
        guard !comments.isEmpty
            || !unpublishableMessages.isEmpty
            || provider.capabilities.canSubmitReview
            || provider.capabilities.canSubmitReview
        else { return }
        let allowedDecisions = Self.allowedProviderDecisions(
            commentCount: comments.count,
            capabilities: provider.capabilities
        )
        guard !allowedDecisions.isEmpty else { return }
        selectedProviderDecision = Self.defaultProviderDecision(
            allowedDecisions: allowedDecisions,
            verdict: record?.verdict?.verdict
        )
        providerReviewSummaryBody = ""
        providerPublishError = nil
        providerPublishConfirmation = ProviderReviewPublishConfirmationState(
            commentID: commentID,
            providerName: providerContext.remote.kind.displayName,
            reviewIdentity: providerContext.reviewRequest.displayIdentity,
            commentCount: comments.count,
            unpublishableMessages: unpublishableMessages,
            allowedDecisions: allowedDecisions,
            authorBreakdown: Self.authorBreakdown(comments)
        )
    }

    static func allowedProviderDecisions(
        commentCount: Int,
        capabilities: CodeHostProviderCapabilities
    ) -> [ProviderReviewDecision] {
        var decisions: [ProviderReviewDecision] = []
        if commentCount > 0, capabilities.canComment {
            decisions.append(.comment)
        }
        if capabilities.canSubmitReview {
            decisions.append(.approve)
        }
        if capabilities.canSubmitReview {
            decisions.append(.requestChanges)
        }
        return decisions
    }

    /// The agent's verdict when the provider allows that decision, else
    /// Comment when allowed, else the first allowed one.
    static func defaultProviderDecision(
        allowedDecisions: [ProviderReviewDecision],
        verdict: ReviewVerdict?
    ) -> ProviderReviewDecision {
        let preferred: ProviderReviewDecision? = switch verdict {
        case .approve: .approve
        case .requestChanges: .requestChanges
        case .comment: .comment
        case nil: nil
        }
        if let preferred, allowedDecisions.contains(preferred) { return preferred }
        if allowedDecisions.contains(.comment) { return .comment }
        return allowedDecisions.first ?? .comment
    }

    /// "3 from Codex · 1 from you": everything posts under the user's
    /// account, so the confirmation says who wrote it. Nil when the user
    /// wrote it all.
    static func authorBreakdown(_ comments: [ReviewDraftComment]) -> String? {
        var agents: [(name: String, count: Int)] = []
        var mine = 0
        for comment in comments {
            switch comment.effectiveAuthor {
            case .user:
                mine += 1
            case let .agent(label):
                // "Codex · gpt-5.2" → "Codex", so the separator stays unambiguous.
                let name = label.components(separatedBy: " · ").first.flatMap { $0.isEmpty ? nil : $0 } ?? "an agent"
                if let index = agents.firstIndex(where: { $0.name == name }) {
                    agents[index].count += 1
                } else {
                    agents.append((name, 1))
                }
            }
        }
        guard !agents.isEmpty else { return nil }
        let parts = agents.map { "\($0.count) from \($0.name)" } + (mine > 0 ? ["\(mine) from you"] : [])
        return parts.joined(separator: " · ")
    }

    private func providerPublishableComments(commentID: String?) -> [ReviewDraftComment] {
        let comments = draftCommentController?.comments ?? []
        let filtered = commentID.map { id in comments.filter { $0.id == id } } ?? comments
        return ProviderReviewPublishPlanner.publishableDrafts(filtered)
    }

    private func providerUnpublishableMessages(commentID: String?) -> [String] {
        let comments = draftCommentController?.comments ?? []
        let filtered = commentID.map { id in comments.filter { $0.id == id } } ?? comments
        return ProviderReviewPublishPlanner.unpublishableMessages(filtered)
    }

    @ViewBuilder
    private var providerPublishConfirmationOverlay: some View {
        if let providerPublishConfirmation {
            ZStack {
                theme.color("bg-0").opacity(0.45)
                    .ignoresSafeArea()
                ProviderReviewPublishConfirmationView(
                    providerName: providerPublishConfirmation.providerName,
                    reviewIdentity: providerPublishConfirmation.reviewIdentity,
                    commentCount: providerPublishConfirmation.commentCount,
                    authorBreakdown: providerPublishConfirmation.authorBreakdown,
                    unpublishableMessages: providerPublishConfirmation.unpublishableMessages,
                    allowedDecisions: providerPublishConfirmation.allowedDecisions,
                    selectedDecision: $selectedProviderDecision,
                    summaryBody: $providerReviewSummaryBody,
                    isPublishing: isProviderPublishing,
                    errorMessage: providerPublishError,
                    onCancel: {
                        self.providerPublishConfirmation = nil
                        providerPublishError = nil
                    },
                    onConfirm: {
                        Task { @MainActor in
                            await confirmProviderPublish()
                        }
                    }
                )
            }
        }
    }

    private func confirmProviderPublish() async {
        guard !isProviderPublishing else { return }
        guard let confirmation = providerPublishConfirmation,
              let loaded,
              let providerContext = loaded.providerContext,
              let controller = makeProviderMutationController(for: loaded)
        else { return }

        isProviderPublishing = true
        providerPublishError = nil
        defer { isProviderPublishing = false }

        do {
            if let refusal = Self.publishRefusal(
                decision: selectedProviderDecision,
                allowed: confirmation.allowedDecisions,
                summaryBody: providerReviewSummaryBody
            ) {
                providerPublishError = refusal
                return
            }
            let summaryBody = providerReviewSummaryBody.trimmingCharacters(in: .whitespacesAndNewlines)
            let selectedDraftIDs = confirmation.commentID.map { Set([$0]) }
            let result = try await controller.publishReview(
                remote: providerContext.remote,
                reviewRequest: providerContext.reviewRequest,
                decision: selectedProviderDecision,
                summaryBody: summaryBody,
                cwd: record?.target.repositoryPath ?? URL(fileURLWithPath: loaded.feedbackTarget.repositoryPath ?? "/"),
                localDraftIDs: selectedDraftIDs
            )
            replaceProviderReviewRequest(result.refreshedRequest)
            providerPublishConfirmation = nil
            providerPublishWarning = result.warnings.isEmpty ? nil : result.warnings.joined(separator: "\n")
        } catch {
            providerPublishError = error.localizedDescription
            providerPublishWarning = nil
        }
    }

    /// The confirmation's refusal before publishing, nil when it may go.
    static func publishRefusal(
        decision: ProviderReviewDecision,
        allowed: [ProviderReviewDecision],
        summaryBody: String
    ) -> String? {
        guard allowed.contains(decision) else {
            return "\(decision.displayName) is not supported by this provider."
        }
        if decision.requiresSummaryBody, summaryBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(decision.displayName) requires a review summary."
        }
        return nil
    }

    private func inlineFeedbackByFileID(for loaded: ReviewSessionLoadedContext) -> [DiffReviewFileID: [DiffReviewInlineFeedback]] {
        guard let providerContext = loaded.providerContext else { return [:] }
        return Self.inlineFeedbackByFileID(
            threads: providerContext.reviewRequest.threads,
            files: loaded.session.summary.files,
            providerName: providerContext.remote.kind.displayName
        )
    }

    static func inlineFeedbackByFileID(
        threads: [ReviewThread],
        files: [DiffReviewFileSummary],
        providerName: String
    ) -> [DiffReviewFileID: [DiffReviewInlineFeedback]] {
        var grouped: [DiffReviewFileID: [DiffReviewInlineFeedback]] = [:]
        let matcher = ReviewSessionInlineFeedbackFileMatcher(files: files)
        for thread in threads {
            guard let path = thread.path,
                  let file = matcher.file(forPath: path)
            else { continue }
            let status: ReviewEvidenceStatus
            if thread.isResolved {
                status = .resolved
            } else if thread.isActionable {
                status = .actionable
            } else {
                status = .unknown
            }

            let feedback = DiffReviewInlineFeedback(
                id: thread.id,
                providerName: providerName,
                author: thread.author,
                bodyPreview: String(thread.body.prefix(240)),
                status: status,
                providerURL: thread.url,
                anchor: DiffReviewInlineFeedbackAnchor(
                    path: path,
                    line: thread.line ?? thread.originalLine,
                    side: {
                        if let side = thread.diffSide {
                            return side.uppercased() == "LEFT" ? .old : .new
                        }
                        return thread.line != nil ? .new : thread.originalLine != nil ? .old : .unknown
                    }()
                ),
                evidenceItemID: thread.id
            )
            grouped[file.id, default: []].append(feedback)
        }

        return grouped.mapValues { feedback in
            feedback.sorted { lhs, rhs in
                switch (lhs.anchor.line, rhs.anchor.line) {
                case (nil, nil):
                    return lhs.id < rhs.id
                case (nil, _?):
                    return true
                case (_?, nil):
                    return false
                case (let lhsLine?, let rhsLine?):
                    if lhsLine != rhsLine {
                        return lhsLine < rhsLine
                    }
                    return lhs.id < rhs.id
                }
            }
        }
    }

    static func fileID(
        forFeedbackID feedbackID: String,
        in grouped: [DiffReviewFileID: [DiffReviewInlineFeedback]]
    ) -> DiffReviewFileID? {
        grouped.first { _, items in
            items.contains { $0.id == feedbackID }
        }?.key
    }

    private func inlineFeedbackActions(for loaded: ReviewSessionLoadedContext) -> DiffReviewInlineFeedbackActions {
        var actions = DiffReviewInlineFeedbackActions()
        let threadsInFlight = providerThreadsInFlight
        actions.availability = { item, _ in
            guard let providerContext = loaded.providerContext,
                  let provider = providerRegistry.provider(for: providerContext.remote.kind)
            else { return .none }

            let capabilities = provider.capabilities
            let idle = !threadsInFlight.contains(item.id)
            return DiffReviewInlineFeedbackActionAvailability(
                canOpenProvider: item.providerURL != nil,
                canCopyContext: true,
                canSendToAgent: false,
                canReplyProvider: idle && item.status == .actionable && capabilities.canReply,
                canResolveProvider: idle && item.status == .actionable && capabilities.canResolve,
                canUnresolveProvider: idle && item.status == .resolved && capabilities.canResolve
            )
        }
        actions.replyProvider = { item, file, body in
            Task { await mutateProviderThread(item, file: file, loaded: loaded, kind: .reply, body: body) }
        }
        actions.openProvider = { item, _ in
            guard let url = item.providerURL else { return }
            NSWorkspace.shared.open(url)
        }
        actions.copyContext = { item, file in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(
                DiffReviewInlineFeedbackContextFormatter.format(item: item, file: file),
                forType: .string
            )
        }
        actions.resolveProvider = { item, file in
            Task { await mutateProviderThread(item, file: file, loaded: loaded, kind: .resolve, body: nil) }
        }
        actions.unresolveProvider = { item, file in
            Task { await mutateProviderThread(item, file: file, loaded: loaded, kind: .unresolve, body: nil) }
        }
        return actions
    }

    private func mutateProviderThread(
        _ item: DiffReviewInlineFeedback,
        file: DiffReviewFileSummary,
        loaded: ReviewSessionLoadedContext,
        kind: ProviderThreadMutationKind,
        body: String?
    ) async {
        guard let providerContext = loaded.providerContext,
              let controller = makeProviderMutationController(for: loaded),
              providerThreadsInFlight.insert(item.id).inserted
        else { return }
        defer { providerThreadsInFlight.remove(item.id) }

        do {
            let result = try await controller.mutateThread(
                ProviderThreadMutation(
                    remote: providerContext.remote,
                    reviewRequest: providerContext.reviewRequest,
                    thread: reviewThreadSummary(item, file: file),
                    kind: kind,
                    bodyMarkdown: body,
                    cwd: record?.target.repositoryPath ?? URL(fileURLWithPath: loaded.feedbackTarget.repositoryPath ?? "/")
                )
            )
            replaceProviderReviewRequest(result.refreshedRequest)
            providerPublishError = nil
            providerPublishWarning = result.warnings.isEmpty ? nil : result.warnings.joined(separator: "\n")
        } catch {
            providerPublishError = error.localizedDescription
            providerPublishWarning = nil
        }
    }

    private func reviewThreadSummary(
        _ item: DiffReviewInlineFeedback,
        file: DiffReviewFileSummary
    ) -> ReviewThreadSummary {
        ReviewThreadSummary(
            id: item.id,
            author: item.author,
            body: item.bodyPreview,
            url: item.providerURL,
            isResolved: item.status == .resolved,
            isActionable: item.status == .actionable,
            location: ReviewThreadLocation(
                path: item.anchor.path,
                originalPath: file.originalPath,
                line: item.anchor.line,
                side: ReviewThreadSide(item.anchor.side),
                providerPosition: nil
            ),
            providerThreadID: item.id,
            providerCommentID: nil
        )
    }

    private func replaceProviderReviewRequest(_ reviewRequest: ReviewRequest) {
        guard let current = loaded,
              let providerContext = current.providerContext
        else { return }
        loaded = ReviewSessionLoadedContext(
            session: current.session,
            feedbackTarget: current.feedbackTarget,
            providerContext: ReviewSessionProviderContext(
                remote: providerContext.remote,
                reviewRequest: reviewRequest
            ),
            reviewedWorkingTree: current.reviewedWorkingTree
        )
    }

    static func makeProviderMutationController(
        loaded: ReviewSessionLoadedContext,
        draftCommentController: ReviewDraftCommentController?,
        providerRegistry: CodeHostProviderRegistry,
        now: @escaping () -> Date
    ) -> ProviderReviewMutationController? {
        guard let providerContext = loaded.providerContext,
              let draftCommentController,
              let provider = providerRegistry.provider(for: providerContext.remote.kind)
        else { return nil }

        return ProviderReviewMutationController(
            provider: provider,
            draftController: draftCommentController,
            now: now
        )
    }

    /// Only a pane that saves its state tells paired devices; a preview's comments never reach the store they read.
    private static func draftsDidChange(appState: AppState?, worktreeID: String, persistsState: Bool) -> @MainActor () -> Void {
        guard persistsState, let appState else { return ReviewDraftCommentController.notifyOpenPanes }
        return appState.reviewDraftsDidChange(worktreeID: worktreeID)
    }

    private func recordSessionHandoff(_ handoff: ReviewFeedbackHandoff, originRecordID: ReviewSessionID?) {
        record = ReviewSessionHandoffPersistence.record(
            handoff,
            currentRecord: record,
            originRecordID: originRecordID,
            sessionStore: sessionStore,
            persistsState: persistsState,
            now: now
        )
    }

    private func recordSessionSendFailure(_ error: Error, originRecordID: ReviewSessionID?) {
        guard let visibleRecord = record else { return }
        record = ReviewSessionHandoffPersistence.recordSendFailure(
            error,
            currentRecord: visibleRecord,
            originRecordID: originRecordID,
            sessionStore: sessionStore,
            persistsState: persistsState,
            now: now
        )
    }

    private func selectDraftComment(_ comment: ReviewDraftComment) {
        guard loaded?.session.files.contains(where: { $0.id == comment.fileID }) == true else { return }
        focusedFeedbackID = nil
        setFocusedDraftCommentID(comment.id, persist: true)
        setSelectedFileID(comment.fileID, persist: true)
        let command = draftCommentScrollController.command(
            commentID: comment.id,
            fileID: comment.fileID
        )
        attentionCommentCommand = nil
        if let worktree {
            appState?.beginReviewAttentionInteraction(worktreeID: worktree.id, tabID: tabState.id,
                sessionID: comment.sessionID.rawValue, command: command)
        }
        draftCommentScrollCommand = command
    }

    private func revealRequestedComment(_ request: DiffReviewDraftCommentScrollCommand?) {
        guard let request = commentJumpConsumer.consume(
            request, sessionID: tabState.sessionID,
            isLoaded: loaded != nil && loadCoordinator.activeToken == nil && loadedDraftSessionID == record?.target.draftSessionID
        ) else { return }
        guard loaded?.session.files.contains(where: { $0.id == request.fileID }) == true,
              draftCommentController?.comments.contains(where: { $0.id == request.commentID && $0.fileID == request.fileID }) == true else {
            completeAttentionCommentReveal(request, succeeded: false)
            return
        }
        setSelectedFileID(request.fileID, persist: false)
        focusedFeedbackID = nil
        setFocusedDraftCommentID(request.commentID, persist: false)
        let command = draftCommentScrollController.command(commentID: request.commentID, fileID: request.fileID)
        attentionCommentCommand = (command, request)
        draftCommentScrollCommand = command
    }

    private func completeAttentionCommentReveal(_ command: DiffReviewDraftCommentScrollCommand, succeeded: Bool) {
        guard let worktree,
              let sessionID = record?.target.draftSessionID.rawValue ?? appState?.attentionPendingReviewReveal?.sessionID else { return }
        appState?.completeReviewAttentionReveal(worktreeID: worktree.id, tabID: tabState.id,
            sessionID: sessionID, command: command, succeeded: succeeded)
    }

    private func selectInlineFeedback(_ item: DiffReviewInlineFeedback) {
        guard let loaded else { return }
        let grouped = inlineFeedbackByFileID(for: loaded)
        guard let fileID = Self.fileID(forFeedbackID: item.id, in: grouped) else { return }
        setFocusedDraftCommentID(nil, persist: true)
        focusedFeedbackID = item.id
        setSelectedFileID(fileID, persist: true)
        inlineFeedbackScrollCommand = inlineFeedbackScrollController.command(
            feedbackID: item.id,
            fileID: fileID
        )
    }

    private func saveDraftComment(
        fileID: DiffReviewFileID,
        path: String,
        originalPath: String?,
        anchor: ReviewDraftCommentAnchor,
        body: String
    ) {
        do {
            try draftCommentController?.add(anchor: anchor, path: path, fileID: fileID, originalPath: originalPath, bodyMarkdown: body)
        } catch {
            // Draft comment save failures stay non-blocking; the controller keeps the error.
        }
    }

    private func setSelectedFileID(_ fileID: DiffReviewFileID?, persist shouldPersist: Bool) {
        guard selectedFileID != fileID else { return }
        selectedFileID = fileID
        guard shouldPersist else { return }
        persistSelectedFile(fileID)
    }

    private func setFocusedDraftCommentID(_ commentID: String?, persist shouldPersist: Bool) {
        guard focusedDraftCommentID != commentID else { return }
        focusedDraftCommentID = commentID
        guard shouldPersist else { return }
        persistFocusedComment(commentID)
    }

    private func persistSelectedFile(_ fileID: DiffReviewFileID?) {
        guard let current = record else { return }
        guard current.selectedFileID != fileID else { return }
        record = current.selectingFile(fileID, now: now())
        guard persistsState else { return }
        // Scroll-spy selection changes arrive on every file boundary crossed
        // during a fling; a synchronous write here (snapshot decode + two
        // JSON encodes + two atomic replaces) stalls the scroll.
        //
        // The write must not save the in-memory `record` wholesale: another
        // path (e.g. AppState.persistReviewRetargeting) can replace this
        // session's stored record — even under a new id — while our write is
        // still pending, and `record` won't reflect that until this view's
        // own load cycle runs. Saving it as-is would either clobber the
        // fresher target/handoffs or, if the id changed, resurrect the
        // record `replace` just removed. Reload the latest stored record at
        // flush time and merge only the selection onto it instead.
        //
        // The selection itself must come from this call's `fileID`
        // parameter, not from reading `record` at flush time: a handoff or
        // send failure completing during the debounce window reassigns
        // `record` from a fresh disk load (`ReviewSessionHandoffPersistence`
        // prefers disk over the in-memory value), which would revert
        // `record.selectedFileID` to whatever was on disk before this write
        // flushes — silently losing the user's latest selection.
        let sessionID = current.id
        selectionPersister.schedule {
            guard let latest = try? sessionStore.load(id: sessionID) else { return }
            let merged = Self.mergingSelectedFile(into: latest, fileID: fileID, now: now())
            do {
                try sessionStore.save(merged)
            } catch {
                loadError = error.localizedDescription
            }
            updateTabState { state in
                state.selectedFileID = merged.selectedFileID
            }
        }
    }

    static func mergingSelectedFile(
        into latest: ReviewSessionRecord,
        fileID: DiffReviewFileID?,
        now: Date
    ) -> ReviewSessionRecord {
        guard latest.selectedFileID != fileID else { return latest }
        return latest.selectingFile(fileID, now: now)
    }

    private func persistFocusedComment(_ commentID: String?) {
        guard let current = record else { return }
        guard current.focusedCommentID != commentID else { return }
        let updated = current.focusingComment(commentID, now: now())
        persist(updated)
        updateTabState { state in
            state.focusedCommentID = commentID
        }
    }

    private func persist(_ updated: ReviewSessionRecord) {
        record = updated
        guard persistsState else { return }
        do {
            try sessionStore.save(updated)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func updateTabState(_ mutate: (inout ReviewSessionTabState) -> Void) {
        guard persistsState, let appState else { return }
        _ = appState.tabs.updateReviewSession(
            worktreeId: tabState.worktreeId,
            tabId: tabState.id,
            mutate: mutate
        )
    }
}

private enum ReviewSessionTabError: LocalizedError {
    case missingSession(ReviewSessionID)

    var errorDescription: String? {
        switch self {
        case .missingSession(let id):
            return "Review session \(id.rawValue) was not found."
        }
    }
}

enum ReviewSessionHandoffPersistence {
    @MainActor
    static func record(
        _ handoff: ReviewFeedbackHandoff,
        currentRecord: ReviewSessionRecord?,
        originRecordID: ReviewSessionID? = nil,
        sessionStore: ReviewSessionStore,
        persistsState: Bool,
        now: () -> Date
    ) -> ReviewSessionRecord? {
        guard persistsState else {
            return currentRecord?.recording(handoff: handoff)
        }

        do {
            let current = try operationRecord(
                sessionID: handoff.sessionID,
                currentRecord: currentRecord,
                originRecordID: originRecordID,
                sessionStore: sessionStore
            )
            guard let current else { return nil }
            let updated = current.recording(handoff: handoff)
            try sessionStore.save(updated)
            return updated
        } catch {
            guard var visibleRecord = currentRecord else { return nil }
            visibleRecord.lastSendError = "Sent to agent, but failed to save handoff record: \(error.localizedDescription)"
            visibleRecord.updatedAt = now()
            return visibleRecord
        }
    }

    @MainActor
    static func recordSendFailure(
        _ error: Error,
        currentRecord: ReviewSessionRecord,
        originRecordID: ReviewSessionID? = nil,
        sessionStore: ReviewSessionStore,
        persistsState: Bool,
        now: () -> Date
    ) -> ReviewSessionRecord {
        let sessionID = originRecordID ?? currentRecord.id
        let current = (try? operationRecord(
            sessionID: sessionID,
            currentRecord: currentRecord,
            originRecordID: originRecordID,
            sessionStore: sessionStore
        )) ?? currentRecord
        var updated = current
        updated.lastSendError = "Failed to send to agent: \(error.localizedDescription)"
        updated.updatedAt = now()
        guard persistsState else { return updated }
        do {
            try sessionStore.save(updated)
        } catch {
            // Visible send failure state is already set; failure to persist that state is non-blocking.
        }
        return updated
    }

    private static func operationRecord(
        sessionID: ReviewSessionID,
        currentRecord: ReviewSessionRecord?,
        originRecordID: ReviewSessionID?,
        sessionStore: ReviewSessionStore
    ) throws -> ReviewSessionRecord? {
        let direct = try sessionStore.load(id: sessionID)
        let replacement = try sessionStore.loadReplacement(for: sessionID)
        if let currentRecord {
            if currentRecord.id == originRecordID || currentRecord.id == sessionID {
                return direct ?? currentRecord
            }
            if currentRecord.id == replacement?.id {
                return replacement
            }
        }
        return replacement ?? direct ?? currentRecord
    }
}

struct ReviewSessionInlineFeedbackFileMatcher {
    private let filesByPath: [String: DiffReviewFileSummary]
    private let filesByOriginalPath: [String: DiffReviewFileSummary]

    init(files: [DiffReviewFileSummary]) {
        self.filesByPath = Self.uniqueFiles(files) { $0.path }
        self.filesByOriginalPath = Self.uniqueFiles(
            files.compactMap { file in file.originalPath == nil ? nil : file },
            keyedBy: { $0.originalPath }
        )
    }

    func file(forPath path: String) -> DiffReviewFileSummary? {
        filesByPath[path] ?? filesByOriginalPath[path]
    }

    func file(for location: ReviewThreadLocation) -> DiffReviewFileSummary? {
        switch location.side {
        case .new:
            return filesByPath[location.path]
                ?? location.originalPath.flatMap { filesByOriginalPath[$0] }
                ?? filesByOriginalPath[location.path]
        case .old:
            if let originalPath = location.originalPath, originalPath != location.path {
                return filesByOriginalPath[originalPath]
                    ?? filesByPath[location.path]
                    ?? filesByOriginalPath[location.path]
            }
            return filesByPath[location.path]
                ?? filesByOriginalPath[location.path]
        case .unknown:
            return filesByPath[location.path]
                ?? location.originalPath.flatMap { filesByOriginalPath[$0] }
                ?? filesByOriginalPath[location.path]
        }
    }

    private static func uniqueFiles(
        _ files: [DiffReviewFileSummary],
        keyedBy key: (DiffReviewFileSummary) -> String?
    ) -> [String: DiffReviewFileSummary] {
        var counts: [String: Int] = [:]
        var matches: [String: DiffReviewFileSummary] = [:]
        for file in files {
            guard let value = key(file), !value.isEmpty else { continue }
            counts[value, default: 0] += 1
            matches[value] = file
        }
        return matches.filter { counts[$0.key] == 1 }
    }
}

private extension DiffReviewInlineFeedbackSide {
    init(_ side: ReviewThreadSide) {
        switch side {
        case .old:
            self = .old
        case .new:
            self = .new
        case .unknown:
            self = .unknown
        }
    }
}

private extension ReviewThreadSide {
    init(_ side: DiffReviewInlineFeedbackSide) {
        switch side {
        case .old:
            self = .old
        case .new:
            self = .new
        case .unknown:
            self = .unknown
        }
    }
}

private extension ProviderReviewDecision {
    var displayName: String {
        switch self {
        case .comment:
            "Comment"
        case .approve:
            "Approve"
        case .requestChanges:
            "Request changes"
        }
    }
}
