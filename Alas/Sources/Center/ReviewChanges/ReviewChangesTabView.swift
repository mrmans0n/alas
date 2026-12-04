import SwiftUI

struct ReviewChangesLoadToken: Equatable {
    let key: String
    let id: UUID

    static func next(key: String) -> ReviewChangesLoadToken {
        ReviewChangesLoadToken(key: key, id: UUID())
    }

    func isActive(activeKey: String?, activeID: UUID) -> Bool {
        activeKey == key && activeID == id
    }
}

struct ReviewChangesLoadKey {
    @MainActor
    static func build(tabID: TabID, worktreePath: URL, rightPaneState: RightPaneState?) -> String {
        [
            tabID,
            worktreePath.path,
            rightPaneState.map(fingerprint) ?? "no-right-pane-state",
        ].joined(separator: "\u{0}")
    }

    @MainActor
    static func fingerprint(rightPaneState: RightPaneState) -> String {
        fingerprint(
            changes: rightPaneState.changes,
            indexFingerprint: rightPaneState.indexFingerprint,
            changesGeneration: rightPaneState.changesGeneration
        )
    }

    static func fingerprint(
        changes: [ChangedFile],
        indexFingerprint: String,
        changesGeneration: Int = 0
    ) -> String {
        let changeTokens = changes
            .sorted { lhs, rhs in
                if lhs.stage != rhs.stage { return lhs.stage.rawValue < rhs.stage.rawValue }
                return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }
            .map { change in
                [
                    change.stage.rawValue,
                    change.path,
                    change.status,
                    "\(change.add)",
                    "\(change.del)",
                    change.renameFrom ?? "",
                    change.conflict?.rawValue ?? "",
                ].joined(separator: "\u{1f}")
            }
            .joined(separator: "\u{1e}")
        return "\(changesGeneration)\u{0}\(indexFingerprint)\u{0}\(changes.count)\u{0}\(changeTokens)"
    }
}

enum ReviewChangesLoadingPresentation {
    static func showsBlockingLoader(isLoading: Bool, hasSession: Bool) -> Bool {
        isLoading && !hasSession
    }

    static func showsRefreshError(loadError: String?, hasSession: Bool) -> Bool {
        hasSession && loadError != nil
    }
}

struct ReviewChangesTabView: View {
    @Environment(\.designScale) private var scale
    static let reviewSessionLauncherLabel = "Open review session"

    let worktree: Worktree
    let tabState: ReviewChangesTabState
    let appState: AppState
    var onStartupRecoveryReady: () -> Void = {}
    var loader: ReviewChangesLoader = ReviewChangesLoader()

    @Environment(\.theme) private var theme
    @State private var session: ReviewChangesLoadedSession?
    @State private var isLoading = false
    @State private var lspLeases = LSPServerLeaseSet()
    @State private var loadError: String?
    @State private var selectedFileID: ReviewChangesFileID?
    @State private var railCollapsed = false
    @State private var reviewSummaryCollapsed = false
    @State private var draftCommentController: ReviewDraftCommentController?
    @State private var loadedDraftSessionID: ReviewDraftSessionID?
    @State private var focusedDraftCommentID: String?
    @State private var draftCommentScrollCommand: DiffReviewDraftCommentScrollCommand?
    @State private var draftCommentScrollController = DiffReviewDraftCommentScrollController()
    @State private var activeLoadKey: String?
    @State private var activeLoadID = UUID()
    @State private var reviewSessionLaunchError: String?
    @State private var wrapLines = false
    @State private var showWhitespace = false
    /// The working tree as of the loaded diff; feedback sent on it becomes
    /// the worktree's "since last review" baseline.
    @State private var reviewedWorkingTree: String?
    /// The worktree's local-changes review session, once one exists: the
    /// agent review runs on it and files its findings into its drafts,
    /// which are this tab's.
    @State private var reviewSessionID: ReviewSessionID?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().overlay(theme.color("line"))
            if let line = agentReviewLine {
                ShipReviewLineView(line: line) { performAgentReviewAction($0) }
                    .padding(.horizontal, scale.space[4])
                    .padding(.vertical, scale.space[2])
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.color("bg-2"))
                    .accessibilityIdentifier("review-tab-review-status")
                Divider().overlay(theme.color("line"))
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.color("bg-1"))
        .task(id: loadKey) {
            if await loadSession() {
                onStartupRecoveryReady()
            }
        }
        .task(id: reviewDraftSessionID.rawValue) {
            loadDraftCommentController()
            reviewSessionID = try? ReviewSessionStore().findActive(targetID: localChangesTarget.id)?.id
        }
        .designCaptureReviewScroll(comments: draftCommentController?.comments ?? [], select: selectDraftComment)
        .onReceive(NotificationCenter.default.publisher(for: .alasReviewDraftCommentsDidChangeExternally)) { _ in
            try? draftCommentController?.load()
        }
    }

    static func reviewDraftSessionID(worktree: Worktree) -> ReviewDraftSessionID {
        ReviewDraftSessionID.localChanges(
            worktreeID: worktree.id,
            worktreePath: worktree.path,
            scope: .all
        )
    }

    static func reviewSessionTarget(
        worktreeID: String,
        repositoryPath: URL,
        scope: ReviewDraftLocalChangesScope
    ) -> ReviewSessionTarget {
        ReviewSessionTarget.localChanges(
            worktreeID: worktreeID,
            repositoryPath: repositoryPath,
            scope: scope
        )
    }

    private var reviewDraftSessionID: ReviewDraftSessionID {
        Self.reviewDraftSessionID(worktree: worktree)
    }

    private var loadKey: String {
        ReviewChangesLoadKey.build(
            tabID: tabState.id,
            worktreePath: worktree.path,
            rightPaneState: appState.rightPaneStore.activeState(worktreeId: worktree.id)
        )
    }

    @ViewBuilder
    private var content: some View {
        if ReviewChangesLoadingPresentation.showsBlockingLoader(isLoading: isLoading, hasSession: session != nil) {
            stateView(title: "Loading changes...", detail: nil, color: theme.color("fg-dim"))
        } else if let session, session.files.isEmpty {
            loadedSessionContent {
                stateView(title: "No changes to review", detail: "This worktree has no staged or unstaged file diffs.", color: theme.color("fg-dim"))
            }
        } else if let session {
            loadedSessionContent {
                reviewSurface(session)
            }
        } else if let loadError {
            stateView(title: "Could not load review changes", detail: loadError, color: theme.color("del"))
        } else {
            stateView(title: "No changes loaded", detail: nil, color: theme.color("fg-dim"))
        }
    }

    private var toolbar: some View {
        HStack(spacing: scale.space[3]) {
            Text("Review Changes")
                .font(scale.titleFont)
                .foregroundColor(theme.color("fg"))
            if let summary = session?.summary, summary.fileCount > 0 {
                Text("\(summary.fileCount) files")
                    .font(scale.meta.font(weight: .medium))
                    .foregroundColor(theme.color("fg-dim"))
                Text("+\(summary.totalAdditions)")
                    .font(scale.meta.font(weight: .medium, design: .monospaced))
                    .foregroundColor(theme.color("add"))
                Text("-\(summary.totalDeletions)")
                    .font(scale.meta.font(weight: .medium, design: .monospaced))
                    .foregroundColor(theme.color("del"))
            }
            Spacer()
            if let reviewSessionLaunchError {
                Text(reviewSessionLaunchError)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("del"))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            LSPServerChipStrip(chips: lspLeases.chips, appState: appState)
            ReviewTabReviewButton(
                context: agentReviewContext,
                start: startAgentReview,
                stop: { appState.stopTabReview(agentReviewSessionID) },
                setReviewer: {
                    appState.core.tabReviewer.setReviewer($0, for: agentReviewSessionID, worktreeID: worktree.id)
                }
            )
            toolbarButton(
                systemName: "scope",
                tooltip: "Choose review scope",
                isActive: appState.isReviewPaletteOpen
            ) {
                appState.openReviewPaletteOverlay(prefill: worktree)
            }
            toolbarButton(
                systemName: "doc.text.magnifyingglass",
                tooltip: Self.reviewSessionLauncherLabel,
                isActive: false
            ) {
                openReviewSession()
            }
            layoutSwitcher
            toolbarButton(
                systemName: diffPreferences.wrapLines.wrappedValue ? "text.justify.left" : "text.alignleft",
                tooltip: "Wrap lines",
                isActive: diffPreferences.wrapLines.wrappedValue
            ) {
                diffPreferences.wrapLines.wrappedValue.toggle()
            }
            toolbarButton(
                systemName: "paragraphsign",
                tooltip: "Show whitespace",
                isActive: diffPreferences.showWhitespace.wrappedValue
            ) {
                diffPreferences.showWhitespace.wrappedValue.toggle()
            }
        }
        .padding(.horizontal, scale.space[4])
        .padding(.vertical, scale.space[2])
        .background(theme.color("bg-2"))
        .lspServerLeases(
            lspLeases,
            inputs: LSPServerLeaseSet.inputs(
                worktreeRoot: worktree.path,
                relativePaths: session?.files.map(\.summary.path) ?? [],
                registry: appState.lsp.activeRegistry
            ),
            manager: appState.lsp
        )
    }

    private var layoutSwitcher: some View {
        HStack(spacing: 0) {
            layoutButton(.split, systemName: "rectangle.split.2x1")
            layoutButton(.stacked, systemName: "rectangle.split.1x2")
        }
        .padding(scale.space[1])
        .background(theme.color("bg-3"))
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .stroke(theme.color("line"), lineWidth: 0.75)
        )
    }

    private func layoutButton(_ mode: DiffLayoutMode, systemName: String) -> some View {
        let active = diffPreferences.layoutMode.wrappedValue == mode
        return Button {
            diffPreferences.layoutMode.wrappedValue = mode
        } label: {
            Image(systemName: systemName)
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(active ? theme.color("fg") : theme.color("fg-muted"))
                .frame(width: 28, height: 24)
                .background(active ? theme.color("bg-1") : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        }
        .buttonStyle(.plain)
        .help(mode.title)
    }

    private func toolbarButton(
        systemName: String,
        tooltip: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(scale.meta.font(weight: .medium))
                .foregroundColor(isActive ? theme.color("accent") : theme.color("fg-muted"))
                .frame(width: 26, height: 24)
                .background(isActive ? theme.color("accent-soft") : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }

    private func loadedSessionContent<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            if ReviewChangesLoadingPresentation.showsRefreshError(loadError: loadError, hasSession: true),
               let loadError
            {
                refreshErrorBanner(message: loadError)
            }
            content()
        }
    }

    private func refreshErrorBanner(message: String) -> some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(theme.color("del"))
            Text("Could not refresh changes")
                .font(scale.meta.font(weight: .semibold))
                .foregroundColor(theme.color("fg"))
            Text(message)
                .font(scale.metaFont)
                .foregroundColor(theme.color("fg-muted"))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, scale.space[3])
        .frame(height: 30)
        .background(theme.color("del").opacity(0.12))
        .overlay(Rectangle().fill(theme.color("line")).frame(height: 0.5), alignment: .bottom)
        .accessibilityIdentifier("review-changes-refresh-error")
        .accessibilityLabel("Could not refresh changes. \(message)")
    }

    private func reviewSurface(_ session: ReviewChangesLoadedSession) -> some View {
        DiffReviewSurface(
            session: session,
            selectedFileID: $selectedFileID,
            railCollapsed: $railCollapsed,
            reviewSummaryCollapsed: $reviewSummaryCollapsed,
            layoutMode: diffPreferences.layoutMode,
            wrapLines: diffPreferences.wrapLines,
            showWhitespace: diffPreferences.showWhitespace,
            codeFontFamily: appState.config.code.fontFamily,
            codeFontSize: CGFloat(appState.config.code.fontSize),
            showsSourceBadges: true,
            showsDraftSummaryRail: true,
            lspContextForFile: { file in
                makeLSPContext(relativePath: file.summary.path)
            },
            reviewFeedbackTarget: reviewFeedbackTarget,
            draftCommentsByFileID: ReviewDraftCommentGrouping.commentsByFileID(draftCommentController?.comments ?? []),
            focusedDraftCommentID: focusedDraftCommentID,
            draftCommentScrollCommand: draftCommentScrollCommand,
            draftCommentActions: draftCommentActions(),
            onSelectDraftComment: selectDraftComment,
            onSaveDraftComment: saveDraftComment,
            threads: DesignCaptureReview.shared.threads,
            annotations: DesignCaptureReview.shared.annotations,
            canReply: !DesignCaptureReview.shared.threads.isEmpty,
            canResolve: !DesignCaptureReview.shared.threads.isEmpty
        )
    }

    private var reviewFeedbackTarget: ReviewFeedbackTarget {
        ReviewFeedbackTarget(
            title: "Review Changes",
            repositoryPath: worktree.path.path,
            providerDescription: nil,
            sourceDescription: "Review Changes",
            reopenAction: .reviewChanges(worktreeID: worktree.id)
        )
    }

    private func makeLSPContext(relativePath: String) -> DiffPaneLSPContext? {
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

    private func stateView(title: String, detail: String?, color: Color) -> some View {
        VStack(spacing: scale.space[2]) {
            if isLoading {
                Spinner()
                    .frame(width: 18, height: 18)
            }
            Text(title)
                .font(scale.titleFont)
                .foregroundColor(color)
            if let detail {
                Text(detail)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        }
        .padding(scale.space[5])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @MainActor
    @discardableResult
    private func loadSession() async -> Bool {
        let requestedLoadToken = ReviewChangesLoadToken.next(key: loadKey)
        activeLoadKey = requestedLoadToken.key
        activeLoadID = requestedLoadToken.id
        isLoading = true
        loadError = nil
        defer {
            if requestedLoadToken.isActive(activeKey: activeLoadKey, activeID: activeLoadID) {
                isLoading = false
                activeLoadKey = nil
            }
        }

        do {
            // Snapshot before loading: an edit landing in between then shows
            // in this review and again in the next, rather than in neither.
            let tree = worktree.path.isRemoteAlasPath
                ? nil
                : (try? await GitService().localChangesReviewSnapshot(worktreePath: worktree.path)) ?? nil
            let loaded = try await loader.load(worktreePath: worktree.path)
            guard
                requestedLoadToken.isActive(activeKey: activeLoadKey, activeID: activeLoadID),
                !Task.isCancelled
            else { return false }
            session = loaded
            reviewedWorkingTree = tree
            selectedFileID = selectedFileID.flatMap { selected in
                loaded.summary.files.contains { $0.id == selected } ? selected : loaded.summary.files.first?.id
            } ?? loaded.summary.files.first?.id
            loadDraftCommentController()
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard
                requestedLoadToken.isActive(activeKey: activeLoadKey, activeID: activeLoadID),
                !Task.isCancelled
            else { return false }
            loadError = error.localizedDescription
            return true
        }
    }

    private var diffPreferences: DiffPreferenceBindings {
        DiffPreferenceBindings(
            appState: appState,
            wrapLines: $wrapLines,
            showWhitespace: $showWhitespace
        )
    }

    private var reviewFeedbackAgentSender: ReviewFeedbackAgentSender {
        ReviewFeedbackAgentSender.production(appState: appState, worktreeID: worktree.id)
            .recordingReviewedWorkingTree(reviewedWorkingTree, worktreeID: worktree.id)
    }

    @MainActor
    private func openReviewSession() {
        withReviewSession { appState.tabs.openOrFocusReviewSession(worktreeId: worktree.id, record: $0) }
    }

    /// Finds or creates the worktree's local-changes review session and
    /// hands it to `use`.
    @MainActor
    private func withReviewSession(_ use: (ReviewSessionRecord) -> Void) {
        let store = ReviewSessionStore()
        ReviewSessionLauncher.openOrFocus(
            target: localChangesTarget,
            findActive: { try store.findActive(targetID: $0) },
            save: { try store.save($0) },
            open: {
                reviewSessionLaunchError = nil
                reviewSessionID = $0.id
                use($0)
            },
            onFailure: { reviewSessionLaunchError = $0.localizedDescription }
        )
    }

    // MARK: - Agent review

    private var localChangesTarget: ReviewSessionTarget {
        Self.reviewSessionTarget(worktreeID: worktree.id, repositoryPath: worktree.path, scope: .all)
    }

    /// A new session takes its target's id, so the reviewer picked before
    /// the first review stays with the session that review creates.
    private var agentReviewSessionID: ReviewSessionID {
        reviewSessionID ?? localChangesTarget.id
    }

    private var agentReviewContext: ReviewTabReviewContext {
        ReviewTabReviewContext(sessionID: agentReviewSessionID, worktree: worktree, state: appState)
    }

    private var agentReviewLine: ShipReviewLine? {
        let context = agentReviewContext
        return ReviewTabReviewPresentation.line(
            context.record, reviewerName: context.labeler.name(context.record?.reviewer),
            fileCount: session?.files.count
        )
    }

    /// The reviewer reads the session's target and files its findings into
    /// the session's drafts, so the session has to exist first.
    @MainActor
    private func startAgentReview() {
        withReviewSession { appState.startTabReview($0.id, worktree: worktree) }
    }

    private func performAgentReviewAction(_ action: ShipReviewLineAction) {
        switch action {
        case .openSession: appState.openTabReviewerSession(agentReviewSessionID)
        case .stop: appState.stopTabReview(agentReviewSessionID)
        case .retry, .reviewNow: appState.retryTabReview(agentReviewSessionID)
        case .openReview, .shipAnyway, .sendToSession, .allow: break
        }
    }

    private func loadDraftCommentController() {
        let sessionID = reviewDraftSessionID
        if loadedDraftSessionID != sessionID {
            draftCommentController = ReviewDraftCommentController(
                sessionID: sessionID, didChange: appState.reviewDraftsDidChange(worktreeID: worktree.id)
            )
            loadedDraftSessionID = sessionID
            focusedDraftCommentID = nil
            draftCommentScrollCommand = nil
        }
        do {
            try draftCommentController?.load()
        } catch {
            // The controller keeps the non-blocking error state for the review rail.
        }
    }

    private func draftCommentActions() -> ReviewDraftCommentActions {
        ReviewDraftWorkspaceActions.make(
            controller: draftCommentController,
            sender: reviewFeedbackAgentSender,
            worktreeID: worktree.id
        )
    }

    private func selectDraftComment(_ comment: ReviewDraftComment) {
        focusedDraftCommentID = comment.id
        selectedFileID = comment.fileID
        draftCommentScrollCommand = draftCommentScrollController.command(
            commentID: comment.id,
            fileID: comment.fileID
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
            // The controller keeps the non-blocking error state for the review rail.
        }
    }
}
