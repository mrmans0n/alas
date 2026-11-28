import SwiftUI

enum AppKitDiffReviewRowID {
    static func header(fileID: DiffReviewFileID) -> String { "file:\(fileID.rawValue):header" }
    static func placeholder(fileID: DiffReviewFileID) -> String { "file:\(fileID.rawValue):placeholder" }
    static func image(fileID: DiffReviewFileID) -> String { "file:\(fileID.rawValue):image" }
    static func contextError(fileID: DiffReviewFileID) -> String { "file:\(fileID.rawValue):context-error" }
    static func notice(fileID: DiffReviewFileID) -> String { "file:\(fileID.rawValue):notice" }
    static func groupHeader(fileID: DiffReviewFileID, groupID: String) -> String { "file:\(fileID.rawValue):group:\(groupID):header" }
    static func segment(fileID: DiffReviewFileID, segmentID: String, blockID: String) -> String { "file:\(fileID.rawValue):segment:\(segmentID):rows:\(blockID)" }
    static func composer(fileID: DiffReviewFileID, segmentID: String) -> String { "file:\(fileID.rawValue):composer:\(segmentID)" }
    static func spacing(fileID: DiffReviewFileID) -> String { "file:\(fileID.rawValue):spacing" }
    static func inlineFeedbackMore(fileID: DiffReviewFileID, scopeID: String) -> String {
        "file:\(fileID.rawValue):feedback-more:\(scopeID)"
    }

    static func inlineFeedback(_ target: DiffReviewInlineFeedbackTargetID) -> String {
        "file:\(target.fileID.rawValue):feedback:\(target.feedbackID)"
    }

    static func draftComment(_ target: DiffReviewDraftCommentTargetID) -> String {
        "file:\(target.fileID.rawValue):draft:\(target.commentID)"
    }

    static func thread(fileID: DiffReviewFileID, threadID: String) -> String { "file:\(fileID.rawValue):thread:\(threadID)" }
    static func annotation(fileID: DiffReviewFileID, annotationID: String) -> String { "file:\(fileID.rawValue):annotation:\(annotationID)" }
    /// The draft review summary appended after the diff stack when the
    /// surface is too narrow for the trailing rail.
    static let reviewSummary = "review:summary"
}

struct AppKitDiffReviewActionPresence: Equatable {
    var canOpenFile = false
    var canUnstageFile = false
    var canCreateDraftComment = false
    var canReply = false
    var canResolve = false
    var canEdit = true
    var canDelete = true
    var canAddToReview = false
    var canUnstageHunk = false
    var hunkUnstageEnabled = false
}

private enum AppKitDiffReviewCardRowPosition: Equatable {
    case only
    case first
    case middle
    case last
}

private struct AppKitDiffReviewCardRowToken: Equatable {
    let content: AppKitDiffRowEqualityToken
    let position: AppKitDiffReviewCardRowPosition
    let theme: Theme
}

private struct AppKitDiffReviewScaledToken: Equatable {
    let content: AppKitDiffRowEqualityToken
    let scale: DesignScale
}

struct AppKitDiffReviewRowToken: Equatable {
    let rowID: String
    let contentSignature: Int
    let layoutMode: DiffLayoutMode
    let wrapLines: Bool
    let showWhitespace: Bool
    let codeFontFamily: String
    let codeFontSize: CGFloat
    let theme: Theme
    let scale: DesignScale
    let lspWorktreeID: String?
    let lspRelativePath: String?
    let lspLanguage: String?
    let lspManagerIdentity: ObjectIdentifier?
    let inlineFeedbackAvailability: DiffReviewInlineFeedbackActionAvailability?
    let draftCommentAvailability: ReviewDraftCommentActionAvailability?
    let draftCommentAgentTargets: [ReviewFeedbackAgentTarget]
    let reviewFeedbackTarget: ReviewFeedbackTarget?
    let hoveredInlineFeedbackID: String?
    let hoveredDraftCommentID: String?
    let focusedFeedbackID: String?
    let focusedDraftCommentID: String?
    let activeThreadID: String?
    let inlineFeedbackReplying: Bool
    let draftCommentEditing: Bool
    let threadReplying: Bool
    let editingThreadCommentID: String?
    let draftComposerFocused: Bool
    let actionPresence: AppKitDiffReviewActionPresence
}

@MainActor
struct AppKitDiffReviewRowInput {
    let file: DiffReviewFileSectionModel
    var inlineFeedback: [DiffReviewInlineFeedback] = []
    var draftComments: [ReviewDraftComment] = []
    var threads: [DiffInlineCommentThread] = []
    var annotations: [DiffInlineAnnotation] = []
    let state: AppKitDiffReviewFileState
    let theme: Theme
    /// Hosted rows do not inherit the SwiftUI environment, so the density's
    /// scale travels with the input and is injected into every row root.
    var scale: DesignScale = .comfortable
    var layoutMode: DiffLayoutMode = .split
    var wrapLines = false
    var showWhitespace = false
    var codeFontFamily = "SF Mono"
    var codeFontSize: CGFloat = 13
    var showsSourceBadge = false
    var automaticallyRendersDiff = true
    var showsBottomSpacing = true
    var focusedFeedbackID: String?
    var inlineFeedbackScrollTargetID: String?
    var focusedDraftCommentID: String?
    var allowsDraftCommentCreation = true
    var allowsNonLineDraftCommentCreation = true
    var actionPresence = AppKitDiffReviewActionPresence()
    var lspContext: DiffPaneLSPContext?
    var reviewFeedbackTarget: ReviewFeedbackTarget?
    var draftCommentActions: ReviewDraftCommentActions?
    init(
        file: DiffReviewFileSectionModel,
        inlineFeedback: [DiffReviewInlineFeedback] = [],
        draftComments: [ReviewDraftComment] = [],
        threads: [DiffInlineCommentThread] = [],
        annotations: [DiffInlineAnnotation] = [],
        state: AppKitDiffReviewFileState,
        theme: Theme,
        scale: DesignScale = .comfortable,
        layoutMode: DiffLayoutMode = .split,
        wrapLines: Bool = false,
        showWhitespace: Bool = false,
        codeFontFamily: String = "SF Mono",
        codeFontSize: CGFloat = 13,
        showsSourceBadge: Bool = false,
        automaticallyRendersDiff: Bool = true,
        showsBottomSpacing: Bool = true,
        focusedFeedbackID: String? = nil,
        inlineFeedbackScrollTargetID: String? = nil,
        focusedDraftCommentID: String? = nil,
        allowsDraftCommentCreation: Bool = true,
        allowsNonLineDraftCommentCreation: Bool = true,
        actionPresence: AppKitDiffReviewActionPresence = .init(),
        lspContext: DiffPaneLSPContext? = nil,
        reviewFeedbackTarget: ReviewFeedbackTarget? = nil,
        draftCommentActions: ReviewDraftCommentActions? = nil,
        onContextExpansionActivated: (() -> Void)? = nil
    ) {
        self.file = file
        self.inlineFeedback = inlineFeedback
        self.draftComments = draftComments
        self.threads = threads
        self.annotations = annotations
        self.state = state
        self.theme = theme
        self.scale = scale
        self.layoutMode = layoutMode
        self.wrapLines = wrapLines
        self.showWhitespace = showWhitespace
        self.codeFontFamily = codeFontFamily
        self.codeFontSize = codeFontSize
        self.showsSourceBadge = showsSourceBadge
        self.automaticallyRendersDiff = automaticallyRendersDiff
        self.showsBottomSpacing = showsBottomSpacing
        self.focusedFeedbackID = focusedFeedbackID
        self.inlineFeedbackScrollTargetID = inlineFeedbackScrollTargetID
        self.focusedDraftCommentID = focusedDraftCommentID
        self.allowsDraftCommentCreation = allowsDraftCommentCreation
        self.allowsNonLineDraftCommentCreation = allowsDraftCommentCreation && allowsNonLineDraftCommentCreation
        self.actionPresence = actionPresence
        self.lspContext = lspContext
        self.reviewFeedbackTarget = reviewFeedbackTarget
        self.draftCommentActions = draftCommentActions
        if let onContextExpansionActivated {
            state.actionRelay.update(onContextExpansionActivated: onContextExpansionActivated)
        }
    }

    func beginPendingDraft(at anchor: DiffReviewLineAnchor) {
        state.pendingDraftAnchor = anchor
        state.pendingNonLineDraftAnchor = nil
        state.pendingDraftBody = ""
        state.insertCodeGeneration = 0
        state.draftComposerFocusRequestGeneration &+= 1
    }

    func beginFileDraft() {
        beginNonLineDraft(.file)
    }

    func beginImageDraft(side: DiffReviewInlineFeedbackSide, point: CGPoint) {
        beginNonLineDraft(.image(side: side, normalizedX: point.x, normalizedY: point.y))
    }

    private func beginNonLineDraft(_ anchor: ReviewDraftCommentAnchor) {
        guard allowsNonLineDraftCommentCreation else { return }
        state.pendingDraftAnchor = nil
        state.pendingNonLineDraftAnchor = anchor
        state.pendingDraftBody = ""
        state.insertCodeGeneration = 0
        state.draftComposerFocusRequestGeneration &+= 1
    }

    func clearPendingDraft() {
        state.pendingDraftAnchor = nil
        state.pendingNonLineDraftAnchor = nil
        state.pendingDraftBody = ""
        state.insertCodeGeneration = 0
        state.isDraftComposerFocused = false
    }

    func savePendingDraft() {
        let body = state.pendingDraftBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        if let anchor = state.pendingNonLineDraftAnchor {
            guard allowsNonLineDraftCommentCreation else {
                clearPendingDraft()
                return
            }
            clearPendingDraft()
            state.actionRelay.saveDraftComment(anchor, body: body)
            return
        }
        guard let anchor = state.pendingDraftAnchor else { return }
        let groups = currentDisplayGroups
        let canonicalAnchor = ReviewDraftCommentRowSegmentation.canonicalPendingAnchor(anchor, in: groups)
        let rowKeys = Set(groups.flatMap(ReviewDraftCommentPlacement.allRowKeys))
        guard rowKeys.contains(ReviewDraftCommentPlacement.RowKey(
            side: canonicalAnchor.side,
            line: canonicalAnchor.draftPlacementLine
        )) else {
            clearPendingDraft()
            return
        }
        clearPendingDraft()
        state.actionRelay.saveDraftComment(
            .line(
                side: canonicalAnchor.side,
                startLine: canonicalAnchor.line,
                endLine: canonicalAnchor.endLine,
                selectedText: canonicalAnchor.selectedText
            ),
            body: body
        )
    }

    func loadContextAndExpand(
        _ key: DiffContextExpansionKey,
        mode: DiffContextExpansionMode,
        edge: DiffContextExpansionEdge?
    ) {
        guard let provider = file.contextProvider else { return }
        state.actionRelay.contextExpansionActivated()
        if state.contextSnapshot != nil {
            applyContextExpansion(key, mode: mode, edge: edge)
            return
        }
        state.pendingContextExpansions.append(.init(key: key, mode: mode, edge: edge))
        guard state.contextLoadTask == nil else { return }
        let fileID = file.id
        let signature = contextStateSignature
        let generation = state.beginContextLoad(fileID: fileID, signature: signature)
        state.contextLoadError = nil
        state.contextLoadTask = Task {
            do {
                let snapshot = try await provider.snapshot()
                try Task.checkCancellation()
                guard state.acceptsContextResult(fileID: fileID, generation: generation),
                      state.contextLoadSignature == signature
                else { return }
                state.contextSnapshot = snapshot
                state.contextLoadTask = nil
                state.contextLoadFileID = nil
                state.contextLoadSignature = nil
                let pending = state.pendingContextExpansions
                state.pendingContextExpansions = []
                for expansion in pending {
                    applyContextExpansion(expansion.key, mode: expansion.mode, edge: expansion.edge)
                }
            } catch {
                guard state.acceptsContextResult(fileID: fileID, generation: generation),
                      state.contextLoadSignature == signature
                else { return }
                state.contextLoadError = error.localizedDescription
                state.contextLoadTask = nil
                state.contextLoadFileID = nil
                state.contextLoadSignature = nil
                state.pendingContextExpansions = []
            }
        }
    }

    func activeHighlight(for rows: [DiffDisplayRow]) -> DiffReviewCommentHighlight? {
        let candidates = DiffReviewActiveCommentIDs(
            hoveredDraftCommentID: state.hoveredDraftCommentID,
            focusedDraftCommentID: focusedDraftCommentID,
            hoveredInlineFeedbackID: state.hoveredInlineFeedbackID,
            focusedFeedbackID: focusedFeedbackID,
            activeThreadID: state.activeThreadID
        ).orderedCandidates
        let highlight = candidates.lazy.compactMap(activeHighlight(for:)).first
        guard let highlight,
              rows.contains(where: { highlight.matchesVisibleSourceLine($0.old) || highlight.matchesVisibleSourceLine($0.new) })
        else { return nil }
        return highlight
    }

    private var currentDisplayGroups: [DiffDisplayGroup] {
        currentReviewContext?.groups.map(\.displayGroup) ?? []
    }

    private var currentReviewContext: DiffReviewRenderContext? {
        guard let displayModel = file.displayModel else { return nil }
        return state.renderContextCache.reviewContext(
            fileID: file.id, displayModel: displayModel,
            contextSnapshot: state.contextSnapshot,
            contextProviderAvailable: file.contextProvider != nil,
            contextExpansion: state.contextExpansion,
            inlineFeedback: inlineFeedback, draftComments: draftComments,
            pendingDraftAnchor: state.pendingDraftAnchor,
            canCreateDraftComment: allowsDraftCommentCreation,
            threads: threads, annotations: annotations
        )
    }

    private var contextStateSignature: DiffReviewContextStateSignature {
        .init(
            fileID: file.id.rawValue,
            providerID: file.contextProvider?.id.uuidString ?? "no-context-provider",
            structuralHash: file.displayModel?.structuralHash
        )
    }

    private func applyContextExpansion(
        _ key: DiffContextExpansionKey,
        mode: DiffContextExpansionMode,
        edge: DiffContextExpansionEdge?
    ) {
        guard let displayModel = file.displayModel else { return }
        let available = DiffContextExpandedDisplayBuilder.availableLineCount(
            key: key, groups: displayModel.groups, snapshot: state.contextSnapshot
        )
        if let edge {
            state.contextExpansion.expand(key, available: available, mode: mode, edge: edge)
        } else {
            state.contextExpansion.expand(key, available: available, mode: mode)
        }
    }

    private func activeHighlight(for candidate: DiffReviewActiveCommentCandidate) -> DiffReviewCommentHighlight? {
        switch candidate {
        case .draft(let id):
            guard let comment = draftComments.first(where: { $0.id == id }),
                  comment.state != .dismissed,
                  let lineRange = currentReviewContext?.draftPlacement.movedLines[id] ?? comment.normalizedLineRange
            else { return nil }
            return .init(path: comment.path, side: comment.side, lineRange: lineRange)
        case .inlineFeedback(let id):
            guard let item = inlineFeedback.first(where: { $0.id == id }), let line = item.anchor.line else { return nil }
            return .init(path: item.anchor.path, side: item.anchor.side, line: line)
        case .thread(let id):
            guard let thread = threads.first(where: { $0.id == id }) else { return nil }
            return .init(path: thread.filePath, side: thread.isOldSide ? .old : .new, lineRange: thread.lineRange)
        }
    }
}

struct AppKitDiffReviewRowPlan {
    let corePlan: AppKitDiffRowPlan
    let fallbackByTargetID: [String: String]
    let headerByFileID: [DiffReviewFileID: String]
    let placeholderByFileID: [DiffReviewFileID: String]
    /// The row rendering each line, when the file's diff is expanded and the
    /// line is visible.
    var lineTargets = AppKitDiffReviewLineTargets()
    var searchableFiles: [DiffReviewFindInput.File] = []
}

/// Which row renders a given file line, resolved when a line scroll asks.
///
/// The plan is rebuilt on every scroll-spy file change, and keying every
/// line of every file up front was half of that rebuild. Recording each
/// row's visible lines costs nothing; only the rare lookup scans them.
struct AppKitDiffReviewLineTargets {
    struct Key: Hashable {
        let fileID: DiffReviewFileID
        let side: DiffReviewInlineFeedbackSide
        let line: Int
    }

    private struct Span {
        let fileID: DiffReviewFileID
        let rowID: String
        let rows: [DiffDisplayRow]
    }

    private var spans: [Span] = []
    private var entries: [Key: String] = [:]

    init(entries: [Key: String] = [:]) {
        self.entries = entries
    }

    mutating func append(_ rows: [DiffDisplayRow], fileID: DiffReviewFileID, rowID: String) {
        spans.append(.init(fileID: fileID, rowID: rowID, rows: rows))
    }

    /// The last row recorded for the line wins, matching plan order.
    func rowID(fileID: DiffReviewFileID, side: DiffReviewInlineFeedbackSide, line: Int) -> String? {
        if let rowID = entries[Key(fileID: fileID, side: side, line: line)] { return rowID }
        for span in spans.reversed() where span.fileID == fileID {
            let rendersLine = span.rows.contains { row in
                switch side {
                case .old: row.old?.lineNumber == line
                case .new: row.new?.lineNumber == line
                case .unknown: false
                }
            }
            if rendersLine { return span.rowID }
        }
        return nil
    }
}

@MainActor
enum AppKitDiffReviewRowPlanBuilder {
    /// Draws hunks and comment segments with `DiffSplitCoreTextRowView`.
    /// `ALAS_DIFF_CORETEXT=0` falls back to the text-view rows.
    static var usesCoreTextRows = ProcessInfo.processInfo.environment["ALAS_DIFF_CORETEXT"] != "0"

    static func build(
        inputs: [AppKitDiffReviewRowInput],
        collectsFindFiles: Bool = false,
        trailingRows: [AppKitDiffRowSpec] = []
    ) -> AppKitDiffReviewRowPlan {
        build(
            inputs: inputs,
            maxAutomaticallyRenderedRows: DiffReviewRenderBudget.maxRenderedRows,
            collectsFindFiles: collectsFindFiles,
            trailingRows: trailingRows
        )
    }

    /// `trailingRows` are appended verbatim after the last file section. They
    /// carry no file owner, so the scroll spy keeps reporting the last file
    /// while they are in view.
    static func build(
        inputs: [AppKitDiffReviewRowInput],
        maxAutomaticallyRenderedRows: Int,
        collectsFindFiles: Bool = false,
        trailingRows: [AppKitDiffRowSpec] = []
    ) -> AppKitDiffReviewRowPlan {
        var rows: [AppKitDiffRowSpec] = []
        var fallbackByTargetID: [String: String] = [:]
        var headerByFileID: [DiffReviewFileID: String] = [:]
        var placeholderByFileID: [DiffReviewFileID: String] = [:]
        var lineTargets = AppKitDiffReviewLineTargets()
        var searchableFiles: [DiffReviewFindInput.File] = []
        if collectsFindFiles { searchableFiles.reserveCapacity(inputs.count) }
        let eligibility = DiffReviewRenderEligibility.renderRows(
            ordered: inputs.map(\.file.id),
            renderedRowCounts: inputs.map { $0.file.displayModel.map(DiffReviewRenderBudget.renderedRowCount) },
            maxAutomaticallyRenderedRows: maxAutomaticallyRenderedRows
        )

        for (index, input) in inputs.enumerated() {
            let fileRowStartIndex = rows.count
            input.state.actionRelay.update(
                stagedMutationActions: input.file.stagedMutationActions,
                openFile: input.file.openFile
            )
            if input.file.imageProvider == nil {
                input.state.imageState.clear()
            }
            let fileID = input.file.id
            let headerID = AppKitDiffReviewRowID.header(fileID: fileID)
            headerByFileID[fileID] = headerID
            append(&rows, id: headerID, input: input, signature: headerSignature(input), height: 45) {
                AnyView(AppKitDiffReviewHeaderRowBody(input: input))
            }
            if input.allowsNonLineDraftCommentCreation,
               input.state.pendingNonLineDraftAnchor == .file {
                appendComposer(scopeID: "file", input: input, rows: &rows)
            }
            if let contextLoadError = input.state.contextLoadError {
                append(
                    &rows,
                    id: AppKitDiffReviewRowID.contextError(fileID: fileID),
                    input: input,
                    signature: contextLoadError.hashValue,
                    height: 34
                ) {
                    AnyView(DiffReviewContextErrorRowBody(
                        fileID: fileID,
                        message: contextLoadError,
                        theme: input.theme
                    ))
                }
            }
            if let notice = input.file.notice, input.file.displayModel != nil {
                let lineCount = notice.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                append(
                    &rows,
                    id: AppKitDiffReviewRowID.notice(fileID: fileID),
                    input: input,
                    signature: notice.hashValue,
                    height: 18 + CGFloat(lineCount) * 16
                ) {
                    AnyView(DiffReviewFileNoticeRowBody(message: notice, theme: input.theme))
                }
            }

            let automaticallyRendersByAggregateBudget = eligibility[index].automaticallyRendersDiff
            let individuallyDeferred = input.file.displayModel.map(DiffReviewRenderBudget.isOverBudget) ?? false
            let isAggregateDeferred = input.automaticallyRendersDiff && !automaticallyRendersByAggregateBudget && !individuallyDeferred
            let isDeferred = (!input.automaticallyRendersDiff || !automaticallyRendersByAggregateBudget || individuallyDeferred)
                && !input.state.showFullDiffOverride
            let context = !isDeferred && input.file.imageProvider == nil ? renderContext(for: input) : nil
            if collectsFindFiles, input.file.imageProvider == nil, let model = input.file.displayModel {
                // Deferred files still contribute their base diff, so a match can reveal the file.
                let groups = input.state.contextSnapshot == nil
                    ? model.groups
                    : context?.groups.map(\.displayGroup) ?? model.groups
                searchableFiles.append(.init(id: fileID, groups: groups))
            }
            if isDeferred || (input.file.displayModel == nil && input.file.imageProvider == nil) {
                // A pending file's comments wait for its diff rather than
                // showing as file accessories and then moving into it.
                if input.file.displayModel == nil && input.file.imageProvider == nil && !input.file.isPending {
                    appendFileAccessories(input, context: nil, rows: &rows, fallbacks: &fallbackByTargetID)
                }
                let placeholderID = AppKitDiffReviewRowID.placeholder(fileID: fileID)
                placeholderByFileID[fileID] = placeholderID
                append(
                    &rows,
                    id: placeholderID,
                    input: input,
                    signature: placeholderSignature(input, deferred: isDeferred, aggregateDeferred: isAggregateDeferred),
                    height: 88
                ) {
                    AnyView(AppKitDiffReviewPlaceholderRowBody(
                        input: input,
                        isDeferred: isDeferred,
                        isAggregateDeferred: isAggregateDeferred
                    ))
                }
                mapTargets(input, to: placeholderID, into: &fallbackByTargetID)
            } else if input.file.imageProvider != nil {
                appendFileAccessories(input, context: nil, rows: &rows, fallbacks: &fallbackByTargetID)
                appendImageFeedback(input, rows: &rows)
                let imageID = AppKitDiffReviewRowID.image(fileID: fileID)
                append(&rows, id: imageID, input: input, signature: imageSignature(input), height: 360) {
                    AnyView(AppKitDiffReviewImageRowBody(input: input, loadsImage: true))
                }
                if input.allowsNonLineDraftCommentCreation,
                   case .image = input.state.pendingNonLineDraftAnchor {
                    appendComposer(scopeID: "image", input: input, rows: &rows)
                }
                for comment in ReviewDraftCommentPlacement.position(input.draftComments, in: []).image {
                    appendDraft(comment, contextRows: nil, input: input, rows: &rows, fallbacks: &fallbackByTargetID)
                }
                mapTargetsDirectly(input, into: &fallbackByTargetID)
            } else if let context {
                appendFileAccessories(input, context: context, rows: &rows, fallbacks: &fallbackByTargetID)
                appendTextRows(context, input: input, into: &rows, fallbacks: &fallbackByTargetID, lineTargets: &lineTargets)
            }

            let fileRowEndIndex = rows.count
            applyCardChrome(to: &rows, range: fileRowStartIndex..<fileRowEndIndex, input: input)

            if input.showsBottomSpacing, eligibility[index].showsBottomSpacing {
                append(&rows, id: AppKitDiffReviewRowID.spacing(fileID: fileID), input: input, signature: 0, height: 14) {
                    AnyView(Color.clear.frame(height: 14))
                }
            }
        }
        rows.append(contentsOf: trailingRows)
        return AppKitDiffReviewRowPlan(
            corePlan: .init(rows: rows), fallbackByTargetID: fallbackByTargetID,
            headerByFileID: headerByFileID, placeholderByFileID: placeholderByFileID,
            lineTargets: lineTargets, searchableFiles: searchableFiles
        )
    }

    /// A hunk or comment segment drawn by `DiffSplitCoreTextRowView`; a hunk
    /// gets the same header, actions and card as `DiffPaneHunkRow`.
    /// `header` is the hunk the row heads; segment blocks under a separate
    /// group-header row pass nil. `highlightRows` are the rows the active
    /// comment highlight is resolved against, as the text-view rows do.
    private static func coreTextRow(
        visibleRows: [DiffDisplayRow],
        highlightRows: [DiffDisplayRow],
        header: (group: DiffDisplayGroup, fusion: DiffPaneHunkFusionState)?,
        input: AppKitDiffReviewRowInput
    ) -> AppKitDiffNativeRow {
        let font = CenterTypography.resolveCodeFont(family: input.codeFontFamily, size: input.codeFontSize)
        let headerFont = CenterTypography.resolveCodeFont(family: input.codeFontFamily, size: input.codeFontSize - 1)
        let fileExtension = LanguageRegistry.highlighterExtension(forPath: input.file.summary.path)
        let theme = input.theme
        let showWhitespace = input.showWhitespace
        let layoutMode = input.layoutMode
        let wraps = input.wrapLines
        let state = input.state
        let onContextExpansion = input.loadContextAndExpand
        let lspContext = input.lspContext
        let review = DiffSplitCoreTextRowView.ReviewLines(
            allowsSelection: input.allowsDraftCommentCreation,
            activeHighlight: input.activeHighlight(for: highlightRows),
            onSelect: { anchor in
                input.beginPendingDraft(at: ReviewDraftCommentRowSegmentation.sourceIndexedAnchor(anchor, in: visibleRows))
            }
        )
        return AppKitDiffNativeRow(
            make: { DiffSplitCoreTextRowView(frame: .zero) },
            configure: { view in
                guard let view = view as? DiffSplitCoreTextRowView else { return }
                let chrome = header.map { header in
                    DiffSplitCoreTextRowView.HunkChrome(
                        header: header.group.header, headerFont: headerFont, fusion: header.fusion,
                        actions: hunkHeaderActions(group: header.group, state: state)
                    )
                }
                if layoutMode == .split {
                    let result = DiffPaneDocumentCache.shared.splitResult(
                        rows: visibleRows, fileExtension: fileExtension, font: font,
                        showWhitespace: showWhitespace, theme: theme
                    )
                    view.configure(
                        result: result, font: font, theme: theme, chrome: chrome, wraps: wraps,
                        review: review, onContextExpansion: onContextExpansion, lspContext: lspContext
                    )
                } else {
                    let result = DiffPaneDocumentCache.shared.stackedResult(
                        rows: visibleRows, fileExtension: fileExtension, font: font,
                        showWhitespace: showWhitespace, theme: theme
                    )
                    view.configure(
                        stacked: result, font: font, theme: theme, chrome: chrome, wraps: wraps,
                        review: review, onContextExpansion: onContextExpansion, lspContext: lspContext
                    )
                }
            }
        )
    }

    /// The buttons `DiffPaneHunkRow` shows in its header, in the same order.
    static func hunkHeaderActions(group: DiffDisplayGroup, state: AppKitDiffReviewFileState) -> [DiffSplitCoreTextRowView.HunkChrome.Action] {
        var actions: [DiffSplitCoreTextRowView.HunkChrome.Action] = []
        let presentation = state.hunkPresentationState
        if !DiffCollapsedContextController.collapsedRowIDs(in: group).isEmpty {
            let expanded = DiffCollapsedContextController.isExpanded(group, expandedIDs: presentation.expandedCollapsedRowIDs)
            actions.append(.init(
                symbol: expanded ? "minus.square" : "plus.square",
                tooltip: expanded ? "Collapse context" : "Expand context"
            ) { presentation.toggleCollapsedContext(in: group) })
        }
        let hunkActions = state.actionRelay.hunkActions(for: group.sourceHunk)
        if hunkActions.stage != nil {
            actions.append(.init(symbol: "plus.square", tooltip: "Stage hunk") {
                state.actionRelay.hunkActions(for: group.sourceHunk).stage?()
            })
        }
        if hunkActions.discard != nil {
            actions.append(.init(symbol: "trash", tooltip: "Discard hunk") {
                state.actionRelay.hunkActions(for: group.sourceHunk).discard?()
            })
        }
        if hunkActions.dropFromCommit != nil {
            actions.append(.init(symbol: "minus.circle", tooltip: "Drop from commit") {
                state.actionRelay.hunkActions(for: group.sourceHunk).dropFromCommit?()
            })
        }
        if hunkActions.unstage != nil {
            actions.append(.init(symbol: "minus.circle", tooltip: "Unstage hunk") {
                state.actionRelay.hunkActions(for: group.sourceHunk).unstage?()
            })
        }
        return actions
    }

    private static func applyCardChrome(
        to rows: inout [AppKitDiffRowSpec],
        range: Range<Int>,
        input: AppKitDiffReviewRowInput
    ) {
        guard !range.isEmpty else { return }
        let lastIndex = range.upperBound - 1
        for index in range {
            let position: AppKitDiffReviewCardRowPosition
            if range.count == 1 {
                position = .only
            } else if index == range.lowerBound {
                position = .first
            } else if index == lastIndex {
                position = .last
            } else {
                position = .middle
            }
            let row = rows[index]
            rows[index] = row.native == nil
                ? row.withReviewCardChrome(position: position, theme: input.theme)
                : row.withNativeReviewCardEdges(position: position, theme: input.theme)
        }
    }

    private static func renderContext(for input: AppKitDiffReviewRowInput) -> DiffReviewRenderContext? {
        guard let displayModel = input.file.displayModel else { return nil }
        return input.state.renderContextCache.reviewContext(
            fileID: input.file.id, displayModel: displayModel,
            contextSnapshot: input.state.contextSnapshot,
            contextProviderAvailable: input.file.contextProvider != nil,
            contextExpansion: input.state.contextExpansion,
            inlineFeedback: input.inlineFeedback, draftComments: input.draftComments,
            pendingDraftAnchor: input.state.pendingDraftAnchor,
            canCreateDraftComment: input.allowsDraftCommentCreation,
            threads: input.threads, annotations: input.annotations
        )
    }

    private static func appendFileAccessories(
        _ input: AppKitDiffReviewRowInput,
        context: DiffReviewRenderContext?,
        rows: inout [AppKitDiffRowSpec],
        fallbacks: inout [String: String]
    ) {
        let feedback = context?.fileLevelInlineFeedback ?? input.inlineFeedback
        let drafts = context?.fileLevelDraftComments
            ?? ReviewDraftCommentPlacement.position(input.draftComments, in: []).fileLevel
        for comment in drafts { appendDraft(comment, contextRows: nil, input: input, rows: &rows, fallbacks: &fallbacks) }
        appendFeedback(feedback, scopeID: "file", contextRows: nil, input: input, rows: &rows, fallbacks: &fallbacks)
    }

    private static func appendComposer(
        scopeID: String,
        input: AppKitDiffReviewRowInput,
        rows: inout [AppKitDiffRowSpec],
        contextRows: [DiffDisplayRow] = []
    ) {
        append(
            &rows,
            id: AppKitDiffReviewRowID.composer(fileID: input.file.id, segmentID: scopeID),
            input: input,
            signature: composerSignature(input.state),
            height: 132,
            retention: input.state.isDraftComposerFocused ? .pinned : .recyclable
        ) {
            AnyView(AppKitDiffReviewComposerRowBody(rows: contextRows, input: input))
        }
    }

    private static func appendTextRows(
        _ context: DiffReviewRenderContext,
        input: AppKitDiffReviewRowInput,
        into rows: inout [AppKitDiffRowSpec],
        fallbacks: inout [String: String],
        lineTargets: inout AppKitDiffReviewLineTargets
    ) {
        let fusions = DiffReviewHunkFusionResolver.states(for: context.groups)
        for (groupIndex, group) in context.groups.enumerated() {
            appendFeedback(
                group.inlineFeedback,
                scopeID: group.id,
                contextRows: group.displayGroup.rows,
                input: input,
                rows: &rows,
                fallbacks: &fallbacks
            )
            let groupID = AppKitDiffReviewRowID.groupHeader(fileID: input.file.id, groupID: group.id)
            if !group.containsLocalAccessories {
                let visibleRows = DiffPaneRowProjection.visibleRows(
                    in: group.displayGroup,
                    expandedCollapsedRowIDs: input.state.expandedCollapsedRowIDs
                )
                lineTargets.append(visibleRows, fileID: input.file.id, rowID: groupID)
                let rowInput = hunkInput(group: group, context: context, input: input, fusion: fusions[groupIndex])
                let hunkPlan = DiffPaneRowPlanBuilder.build(input: rowInput, state: input.state.hunkPresentationState)
                guard let hunk = hunkPlan.rows.first else { continue }
                var spec = AppKitDiffRowSpec(
                    id: groupID,
                    ownerID: input.file.id.rawValue,
                    equalityToken: .init(AppKitDiffReviewScaledToken(content: hunk.equalityToken, scale: input.scale)),
                    contentSignature: hunk.contentSignature,
                    estimatedHeight: hunk.estimatedHeight,
                    retention: hunk.retention
                ) {
                    AnyView(hunk.build().environment(\.designScale, input.scale))
                }
                if usesCoreTextRows {
                    spec.native = coreTextRow(
                        visibleRows: visibleRows, highlightRows: group.displayGroup.rows,
                        header: (group.displayGroup, fusions[groupIndex]), input: input
                    )
                }
                rows.append(spec)
                continue
            }

            append(&rows, id: groupID, input: input, signature: groupHeaderSignature(group.displayGroup, input: input), height: 37) {
                AnyView(AppKitDiffReviewGroupHeaderRowBody(group: group.displayGroup, input: input))
            }
            for segment in group.segments {
                for block in segment.blocks {
                    switch block {
                    case let .rows(rowBlock):
                        let blockID = AppKitDiffReviewRowID.segment(fileID: input.file.id, segmentID: segment.id, blockID: rowBlock.id)
                        append(&rows, id: blockID, input: input, signature: rowBlock.rowsSignature.hashValue, height: segmentHeight(rowBlock.rows.count, input: input), includesActiveHighlight: true) {
                            AnyView(AppKitDiffReviewSegmentRowBody(rows: rowBlock.rows, rowsSignature: rowBlock.rowsSignature, group: group.displayGroup, input: input))
                        }
                        let visibleRows = DiffPaneRowProjection.visibleRows(
                            in: rowBlock.rows,
                            expandedCollapsedRowIDs: input.state.expandedCollapsedRowIDs
                        )
                        if usesCoreTextRows {
                            // The group header is its own row here, so the block has none.
                            rows[rows.count - 1].native = coreTextRow(
                                visibleRows: visibleRows, highlightRows: rowBlock.rows, header: nil, input: input
                            )
                        }
                        lineTargets.append(visibleRows, fileID: input.file.id, rowID: blockID)
                    case let .thread(thread):
                        let threadID = AppKitDiffReviewRowID.thread(fileID: input.file.id, threadID: thread.id)
                        append(
                            &rows, id: threadID, input: input, signature: thread.hashValue,
                            height: 112, retention: input.state.activeThreadID == thread.id ? .pinned : .recyclable,
                            threadEditorState: input.state.threadCommentEditors[thread.id]
                        ) {
                            AnyView(AppKitDiffReviewThreadRowBody(thread: thread, rows: segment.rows, input: input))
                        }
                    case let .annotation(annotation):
                        let annotationID = AppKitDiffReviewRowID.annotation(fileID: input.file.id, annotationID: annotation.id)
                        append(&rows, id: annotationID, input: input, signature: annotation.hashValue, height: 52) {
                            AnyView(AppKitDiffReviewAnnotationRowBody(annotation: annotation, rows: segment.rows, input: input))
                        }
                    }
                }
                for comment in segment.draftComments {
                    appendDraft(
                        comment, contextRows: segment.rows, movedLines: context.draftPlacement.movedLines[comment.id],
                        input: input, rows: &rows, fallbacks: &fallbacks
                    )
                }
                if segment.showsComposer {
                    appendComposer(scopeID: segment.id, input: input, rows: &rows, contextRows: segment.rows)
                }
            }
        }
        mapTargetsDirectly(input, into: &fallbacks)
    }

    private static func hunkInput(
        group: DiffReviewRenderContext.Group,
        context: DiffReviewRenderContext,
        input: AppKitDiffReviewRowInput,
        fusion: DiffPaneHunkFusionState
    ) -> DiffPaneRowPlanInput {
        DiffPaneRowPlanInput(
            model: .init(filePath: input.file.summary.path, groups: [group.displayGroup]),
            fileExtension: LanguageRegistry.highlighterExtension(forPath: input.file.summary.path),
            layoutMode: input.layoutMode, wrapLines: input.wrapLines,
            showWhitespace: input.showWhitespace, codeFontFamily: input.codeFontFamily,
            codeFontSize: input.codeFontSize, theme: input.theme,
            lspContext: input.lspContext,
            activeCommentHighlight: input.activeHighlight(for: group.displayGroup.rows),
            allowsReviewLineSelection: input.allowsDraftCommentCreation,
            onReviewLineSelected: input.beginPendingDraft,
            onContextExpansion: input.loadContextAndExpand,
            threads: input.threads, annotations: input.annotations,
            onReply: { input.state.actionRelay.reply(to: $0, body: $1) },
            onResolve: input.state.actionRelay.resolve,
            onUnresolve: input.state.actionRelay.unresolve,
            onEdit: { input.state.actionRelay.edit($1, in: $0, body: $2) },
            onDelete: { input.state.actionRelay.delete($1, in: $0) },
            canReply: input.actionPresence.canReply, canResolve: input.actionPresence.canResolve,
            onStageReply: { input.state.actionRelay.stageReply(to: $0, body: $1) },
            canAddToReview: input.actionPresence.canAddToReview,
            hunkFusionStates: [fusion],
            scale: input.scale,
            hunkActions: input.state.actionRelay.hunkActions
        )
    }

    private static func appendImageFeedback(
        _ input: AppKitDiffReviewRowInput,
        rows: inout [AppKitDiffRowSpec]
    ) {
        for thread in input.threads {
            append(
                &rows,
                id: AppKitDiffReviewRowID.thread(fileID: input.file.id, threadID: thread.id),
                input: input,
                signature: thread.hashValue,
                height: 112,
                retention: input.state.activeThreadID == thread.id ? .pinned : .recyclable,
                threadEditorState: input.state.threadCommentEditors[thread.id]
            ) {
                AnyView(AppKitDiffReviewImageThreadRowBody(thread: thread, input: input))
            }
        }
        for annotation in input.annotations {
            append(
                &rows,
                id: AppKitDiffReviewRowID.annotation(fileID: input.file.id, annotationID: annotation.id),
                input: input,
                signature: annotation.hashValue,
                height: 52
            ) {
                AnyView(AppKitDiffReviewImageAnnotationRowBody(annotation: annotation, input: input))
            }
        }
    }

    private static func appendFeedback(
        _ items: [DiffReviewInlineFeedback],
        scopeID: String,
        contextRows: [DiffDisplayRow]?,
        input: AppKitDiffReviewRowInput,
        rows: inout [AppKitDiffRowSpec],
        fallbacks: inout [String: String]
    ) {
        let display = DiffReviewInlineFeedbackDisplayPolicy.display(
            for: items,
            includingRequiredIDs: Set([input.focusedFeedbackID, input.inlineFeedbackScrollTargetID].compactMap(\.self))
        )
        for item in display.visibleItems {
            appendFeedback(item, contextRows: contextRows, input: input, rows: &rows, fallbacks: &fallbacks)
        }
        guard display.hiddenCount > 0 else { return }
        append(
            &rows, id: AppKitDiffReviewRowID.inlineFeedbackMore(fileID: input.file.id, scopeID: scopeID),
            input: input, signature: display.hiddenCount, height: DiffReviewInlineFeedbackDisplayPolicy.moreRowEstimatedHeight
        ) {
            AnyView(DiffReviewInlineFeedbackMoreRow(hiddenCount: display.hiddenCount))
        }
    }

    private static func appendFeedback(
        _ item: DiffReviewInlineFeedback,
        contextRows: [DiffDisplayRow]?,
        input: AppKitDiffReviewRowInput,
        rows: inout [AppKitDiffRowSpec],
        fallbacks: inout [String: String]
    ) {
        let target = DiffReviewInlineFeedbackTargetID.targetID(feedbackID: item.id, fileID: input.file.id)
        let id = AppKitDiffReviewRowID.inlineFeedback(target)
        append(
            &rows, id: id, input: input, signature: accessorySignature(item, contextRows: contextRows), height: 96,
            retention: input.state.activeInlineFeedbackEditorID == item.id ? .pinned : .recyclable,
            inlineAvailability: input.state.actionRelay.inlineFeedbackAvailability(for: item, file: input.file.summary),
            inlineFeedbackReplying: input.state.inlineFeedbackReplyEditors[item.id]?.isReplying ?? false,
            contextRowCount: contextRows?.count
        ) {
            AnyView(AppKitDiffReviewInlineFeedbackRowBody(item: item, input: input, rows: contextRows))
        }
        fallbacks[id] = id
    }

    private static func appendDraft(
        _ comment: ReviewDraftComment,
        contextRows: [DiffDisplayRow]?,
        movedLines: ClosedRange<Int>? = nil,
        input: AppKitDiffReviewRowInput,
        rows: inout [AppKitDiffRowSpec],
        fallbacks: inout [String: String]
    ) {
        let target = DiffReviewDraftCommentTargetID.targetID(commentID: comment.id, fileID: input.file.id)
        let id = AppKitDiffReviewRowID.draftComment(target)
        append(
            &rows, id: id, input: input, signature: accessorySignature([comment.hashValue, movedLines.hashValue], contextRows: contextRows),
            height: 112,
            retention: input.state.activeDraftCommentEditorID == comment.id ? .pinned : .recyclable,
            draftAvailability: input.state.actionRelay.draftCommentAvailability(for: comment),
            draftAgentTargets: (input.draftCommentActions ?? input.state.actionRelay.draftCommentActionsForRow)
                .agentTargets(),
            reviewFeedbackTarget: input.reviewFeedbackTarget,
            draftCommentEditing: input.state.draftCommentEditors[comment.id]?.isEditing ?? false,
            contextRowCount: contextRows?.count
        ) {
            AnyView(AppKitDiffReviewDraftCommentRowBody(comment: comment, input: input, rows: contextRows, movedLines: movedLines))
        }
        fallbacks[id] = id
    }

    private static func accessorySignature(_ value: some Hashable, contextRows: [DiffDisplayRow]?) -> Int {
        var hasher = Hasher()
        hasher.combine(value)
        if let contextRows {
            hasher.combine(DiffDisplayRowsSignature(contextRows))
        }
        return hasher.finalize()
    }

    private static func composerSignature(_ state: AppKitDiffReviewFileState) -> Int {
        var hasher = Hasher()
        hasher.combine(state.draftComposerFocusRequestGeneration)
        hasher.combine(state.insertCodeGeneration)
        return hasher.finalize()
    }

    private static func mapTargets(_ input: AppKitDiffReviewRowInput, to rowID: String, into fallbacks: inout [String: String]) {
        for item in input.inlineFeedback {
            let id = AppKitDiffReviewRowID.inlineFeedback(.targetID(feedbackID: item.id, fileID: input.file.id))
            fallbacks[id] = fallbacks[id] ?? rowID
        }
        for comment in input.draftComments {
            let id = AppKitDiffReviewRowID.draftComment(.targetID(commentID: comment.id, fileID: input.file.id))
            fallbacks[id] = fallbacks[id] ?? rowID
        }
    }

    private static func mapTargetsDirectly(_ input: AppKitDiffReviewRowInput, into fallbacks: inout [String: String]) {
        for item in input.inlineFeedback {
            let id = AppKitDiffReviewRowID.inlineFeedback(.targetID(feedbackID: item.id, fileID: input.file.id))
            fallbacks[id] = id
        }
        for comment in input.draftComments {
            let id = AppKitDiffReviewRowID.draftComment(.targetID(commentID: comment.id, fileID: input.file.id))
            fallbacks[id] = id
        }
    }

    /// Records which row currently renders each old/new line so a raw
    /// line/side scroll command (no comment id required) can resolve to it.
    /// Called once per hunk with the coarse group row, then again per
    /// segment block when the group also renders granular blocks — the
    /// later, finer-grained call overwrites the coarser mapping.
    private static func append(
        _ rows: inout [AppKitDiffRowSpec], id: String, input: AppKitDiffReviewRowInput,
        signature: Int, height: CGFloat, retention: AppKitDiffRowRetention = .recyclable,
        inlineAvailability: DiffReviewInlineFeedbackActionAvailability? = nil,
        draftAvailability: ReviewDraftCommentActionAvailability? = nil,
        draftAgentTargets: [ReviewFeedbackAgentTarget] = [],
        reviewFeedbackTarget: ReviewFeedbackTarget? = nil,
        inlineFeedbackReplying: Bool = false,
        draftCommentEditing: Bool = false,
        threadEditorState: DiffInlineCommentCardEditorState? = nil,
        includesActiveHighlight: Bool = false,
        contextRowCount: Int? = nil,
        build: @escaping () -> AnyView
    ) {
        let token = AppKitDiffReviewRowToken(
            rowID: id, contentSignature: signature, layoutMode: input.layoutMode,
            wrapLines: input.wrapLines, showWhitespace: input.showWhitespace,
            codeFontFamily: input.codeFontFamily, codeFontSize: input.codeFontSize,
            theme: input.theme,
            scale: input.scale,
            lspWorktreeID: input.lspContext?.worktreeId,
            lspRelativePath: input.lspContext?.relativePath,
            lspLanguage: input.lspContext?.language,
            lspManagerIdentity: input.lspContext.map { ObjectIdentifier($0.lsp) },
            inlineFeedbackAvailability: inlineAvailability, draftCommentAvailability: draftAvailability,
            draftCommentAgentTargets: draftAgentTargets,
            reviewFeedbackTarget: reviewFeedbackTarget,
            hoveredInlineFeedbackID: includesActiveHighlight ? input.state.hoveredInlineFeedbackID : nil,
            hoveredDraftCommentID: includesActiveHighlight ? input.state.hoveredDraftCommentID : nil,
            focusedFeedbackID: input.focusedFeedbackID,
            focusedDraftCommentID: input.focusedDraftCommentID,
            activeThreadID: input.state.activeThreadID,
            inlineFeedbackReplying: inlineFeedbackReplying,
            draftCommentEditing: draftCommentEditing,
            threadReplying: threadEditorState?.isComposerOpen ?? false,
            editingThreadCommentID: threadEditorState?.editingCommentID,
            draftComposerFocused: input.state.isDraftComposerFocused,
            actionPresence: input.actionPresence
        )
        rows.append(.init(
            id: id,
            ownerID: input.file.id.rawValue,
            equalityToken: .init(token),
            contentSignature: signature,
            estimatedHeight: height,
            retention: retention,
            contextRowCount: contextRowCount,
            build: { AnyView(build().environment(\.designScale, input.scale)) }
        ))
    }

    private static func headerSignature(_ input: AppKitDiffReviewRowInput) -> Int {
        var hasher = Hasher()
        hasher.combine(input.file.id)
        hasher.combine(input.file.summary.path)
        hasher.combine(input.file.summary.originalPath)
        hasher.combine(input.file.summary.status)
        hasher.combine(input.file.summary.additions)
        hasher.combine(input.file.summary.deletions)
        hasher.combine(input.showsSourceBadge)
        hasher.combine(input.file.summary.groupTitle)
        hasher.combine(input.allowsDraftCommentCreation)
        hasher.combine(input.allowsNonLineDraftCommentCreation)
        return hasher.finalize()
    }

    private static func imageSignature(_ input: AppKitDiffReviewRowInput) -> Int {
        var hasher = Hasher()
        hasher.combine(input.file.imageProvider?.id)
        hasher.combine(input.draftComments)
        hasher.combine(input.state.pendingNonLineDraftAnchor)
        hasher.combine(input.state.hoveredDraftCommentID)
        hasher.combine(input.focusedDraftCommentID)
        return hasher.finalize()
    }

    private static func placeholderSignature(
        _ input: AppKitDiffReviewRowInput,
        deferred: Bool,
        aggregateDeferred: Bool
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(input.file.placeholderMessage)
        hasher.combine(input.file.isPending)
        hasher.combine(input.file.summary.additions)
        hasher.combine(input.file.summary.deletions)
        hasher.combine(input.inlineFeedback.count + input.draftComments.count + input.threads.count)
        hasher.combine(deferred)
        hasher.combine(aggregateDeferred)
        return hasher.finalize()
    }

    private static func groupHeaderSignature(_ group: DiffDisplayGroup, input: AppKitDiffReviewRowInput) -> Int {
        let collapsedRowIDs = DiffCollapsedContextController.collapsedRowIDs(in: group)
        var hasher = Hasher()
        hasher.combine(group.header)
        hasher.combine(collapsedRowIDs)
        if !collapsedRowIDs.isEmpty {
            hasher.combine(DiffCollapsedContextController.isExpanded(group, expandedIDs: input.state.expandedCollapsedRowIDs))
        }
        return hasher.finalize()
    }

    private static func segmentHeight(_ rowCount: Int, input: AppKitDiffReviewRowInput) -> CGFloat {
        max(22, CGFloat(rowCount) * max(18, input.codeFontSize + 6))
    }
}

struct AppKitDiffReviewHeaderRowBody: View {
    @Environment(\.designScale) private var scale
    let input: AppKitDiffReviewRowInput

    var body: some View {
        HStack(spacing: scale.space[3]) {
            Text(input.file.summary.status.glyph)
                .font(scale.meta.font(weight: .semibold, design: .monospaced))
                .foregroundColor(statusColor)
                .frame(width: 16)
            Button {
                input.state.copyFeedback.copy(input.file.summary.path)
            } label: {
                VStack(alignment: .leading, spacing: scale.space[0]) {
                    Text(input.file.summary.path)
                        .font(CenterTypography.codeFont(family: input.codeFontFamily, size: input.codeFontSize))
                        .foregroundColor(input.theme.color("fg"))
                        .lineLimit(1).truncationMode(.middle)
                    if let originalPath = input.file.summary.originalPath {
                        Text("from \(originalPath)")
                            .font(scale.caption.font(weight: .regular))
                            .foregroundColor(input.theme.color("fg-faint"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help("Copy path")
            .accessibilityLabel("Copy \(input.file.summary.path)")
            if input.showsSourceBadge, let title = input.file.summary.groupTitle {
                Text(title.uppercased())
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundColor(sourceColor)
                    .padding(.horizontal, scale.space[1]).padding(.vertical, scale.space[0])
                    .background(sourceColor.opacity(0.16))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
                    .background(DiffReviewAccessibilityMarker(
                        identifier: "diff-review-source-badge-\(input.file.id.rawValue)",
                        label: title.uppercased()
                    ))
            }
            Spacer(minLength: scale.space[3])
            if input.allowsNonLineDraftCommentCreation {
                Button("Comment", action: input.beginFileDraft)
                    .buttonStyle(.plain)
                    .font(scale.meta.font(weight: .semibold))
                    .foregroundColor(input.theme.color("fg-muted"))
                    .padding(.horizontal, scale.space[2]).frame(height: 24)
                    .background(input.theme.color("bg-3"))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    .accessibilityIdentifier("diff-review-comment-file-\(input.file.id.rawValue)")
                    .help("Comment on this file")
            }
            if shouldShowChangeSummary(
                additions: input.file.summary.additions,
                deletions: input.file.summary.deletions
            ) {
                HStack(spacing: scale.space[2]) {
                    Text("+\(input.file.summary.additions)").foregroundColor(input.theme.color("add"))
                    Text("-\(input.file.summary.deletions)").foregroundColor(input.theme.color("del"))
                }
                .font(scale.meta.font(weight: .medium, design: .monospaced))
            }
            if let pair = displayedImagePair {
                ImageDiffControls(
                    pair: pair,
                    state: input.state.imageState.presentation,
                    allowsModeSwitching: !input.allowsNonLineDraftCommentCreation
                )
                    .background(DiffReviewAccessibilityMarker(
                        identifier: "diff-review-image-header-\(input.file.id.rawValue)",
                        label: "Image diff controls"
                    ))
            }
            if input.file.openFile != nil,
               let title = DiffReviewFileSectionActions.openFileButtonTitle(for: input.file) {
                Button(action: input.state.actionRelay.openCurrentFile) {
                    Text(title).font(scale.meta.font(weight: .semibold))
                        .foregroundColor(input.theme.color("fg-muted"))
                        .padding(.horizontal, scale.space[2]).frame(height: 24)
                        .background(input.theme.color("bg-3"))
                        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                }
                .buttonStyle(.plain).help(title)
                .accessibilityIdentifier("diff-review-open-file-\(input.file.id.rawValue)")
                .accessibilityLabel(title)
            }
            if input.file.stagedMutationActions?.unstageFile != nil {
                Button("Unstage", action: input.state.actionRelay.unstageFile)
                    .buttonStyle(.plain).font(scale.meta.font(weight: .semibold))
                    .foregroundColor(input.theme.color("fg-muted"))
                    .padding(.horizontal, scale.space[2]).frame(height: 24)
                    .background(input.theme.color("bg-3"))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    .accessibilityIdentifier("diff-review-unstage-file-\(input.file.id.rawValue)")
                    .background(ReviewDraftCommentActionPressMarker(
                        identifier: "diff-review-unstage-file-\(input.file.id.rawValue)",
                        label: "Unstage \(input.file.summary.path)"
                    ) {
                        input.state.actionRelay.unstageFile()
                    })
            }
        }
        .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3])
        .background(input.theme.color("bg-2"))
        .background(DiffReviewAccessibilityMarker(
            identifier: "diff-review-file-section-\(input.file.id.rawValue)",
            label: input.file.summary.path
        ))
        .overlay(Rectangle().fill(input.theme.color("line")).frame(height: 0.5), alignment: .bottom)
    }

    private var displayedImagePair: ImageDiffPair? {
        input.state.imageState.pair
            ?? input.file.imageProvider.flatMap { DiffReviewImagePairCache.shared.pair(for: $0.id) }
    }

    private var sourceColor: Color {
        switch input.file.summary.groupID ?? input.file.summary.namespace {
        case "unstaged": input.theme.color("warn")
        case "staged": input.theme.color("info")
        default: input.theme.color("accent")
        }
    }

    private var statusColor: Color {
        switch input.file.summary.status {
        case .added: input.theme.color("add")
        case .deleted: input.theme.color("del")
        case .renamed, .copied: input.theme.color("accent")
        case .conflicted: input.theme.color("warn")
        case .modified, .unknown: input.theme.color("fg-dim")
        }
    }
}

private extension AppKitDiffRowSpec {
    /// A native row draws the file card's edges itself; this tells it which.
    @MainActor
    fileprivate func withNativeReviewCardEdges(
        position: AppKitDiffReviewCardRowPosition,
        theme: Theme
    ) -> AppKitDiffRowSpec {
        guard let native else { return self }
        var spec = AppKitDiffRowSpec(
            id: id,
            ownerID: ownerID,
            equalityToken: .init(AppKitDiffReviewCardRowToken(content: equalityToken, position: position, theme: theme)),
            contentSignature: contentSignature,
            estimatedHeight: estimatedHeight,
            retention: retention,
            contextRowCount: contextRowCount,
            build: build
        )
        let edges = DiffSplitCoreTextRowView.CardEdges(
            top: position == .first || position == .only,
            bottom: position == .last || position == .only
        )
        spec.native = AppKitDiffNativeRow(make: native.make) { view in
            native.configure(view)
            (view as? DiffSplitCoreTextRowView)?.cardEdges = edges
        }
        return spec
    }

    @MainActor
    fileprivate func withReviewCardChrome(
        position: AppKitDiffReviewCardRowPosition,
        theme: Theme
    ) -> AppKitDiffRowSpec {
        AppKitDiffRowSpec(
            id: id,
            ownerID: ownerID,
            equalityToken: .init(AppKitDiffReviewCardRowToken(
                content: equalityToken,
                position: position,
                theme: theme
            )),
            contentSignature: contentSignature,
            estimatedHeight: estimatedHeight,
            retention: retention,
            contextRowCount: contextRowCount
        ) {
            AnyView(AppKitDiffReviewCardRowChrome(position: position, theme: theme) {
                build()
            })
        }
    }
}

private struct AppKitDiffReviewCardRowChrome<Content: View>: View {
    let position: AppKitDiffReviewCardRowPosition
    let theme: Theme
    let content: Content

    init(
        position: AppKitDiffReviewCardRowPosition,
        theme: Theme,
        @ViewBuilder content: () -> Content
    ) {
        self.position = position
        self.theme = theme
        self.content = content()
    }

    var body: some View {
        content
            .background(theme.color("bg-1"))
            .clipShape(AppKitDiffReviewCardClipShape(position: position))
            .overlay(
                AppKitDiffReviewCardBorderShape(position: position)
                    .stroke(theme.color("line"), lineWidth: 0.75)
            )
    }
}

private struct AppKitDiffReviewCardClipShape: Shape {
    let position: AppKitDiffReviewCardRowPosition

    func path(in rect: CGRect) -> Path {
        let radius = min(CGFloat(8), rect.width / 2, rect.height / 2)
        switch position {
        case .only:
            return RoundedRectangle(cornerRadius: radius).path(in: rect)
        case .first:
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + radius, y: rect.minY),
                control: CGPoint(x: rect.minX, y: rect.minY)
            )
            path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                control: CGPoint(x: rect.maxX, y: rect.minY)
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
            return path
        case .middle:
            return Rectangle().path(in: rect)
        case .last:
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
                control: CGPoint(x: rect.maxX, y: rect.maxY)
            )
            path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX, y: rect.maxY - radius),
                control: CGPoint(x: rect.minX, y: rect.maxY)
            )
            path.closeSubpath()
            return path
        }
    }
}

private struct AppKitDiffReviewCardBorderShape: Shape {
    let position: AppKitDiffReviewCardRowPosition

    func path(in rect: CGRect) -> Path {
        let radius = min(CGFloat(8), rect.width / 2, rect.height / 2)
        switch position {
        case .only:
            return RoundedRectangle(cornerRadius: radius).path(in: rect)
        case .first:
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + radius, y: rect.minY),
                control: CGPoint(x: rect.minX, y: rect.minY)
            )
            path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                control: CGPoint(x: rect.maxX, y: rect.minY)
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            return path
        case .middle:
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            return path
        case .last:
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - radius))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + radius, y: rect.maxY),
                control: CGPoint(x: rect.minX, y: rect.maxY)
            )
            path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.maxY))
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.maxY - radius),
                control: CGPoint(x: rect.maxX, y: rect.maxY)
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            return path
        }
    }
}

struct AppKitDiffReviewPlaceholderRowBody: View {
    @Environment(\.designScale) private var scale
    let input: AppKitDiffReviewRowInput
    let isDeferred: Bool
    let isAggregateDeferred: Bool

    var title: String {
        if isDeferred {
            isAggregateDeferred || !input.automaticallyRendersDiff
                ? "Large review diff deferred for performance"
                : "Large diff hidden for performance"
        } else {
            input.file.placeholderMessage ?? "This file cannot be rendered in the review view."
        }
    }

    var body: some View {
        if input.file.isPending {
            DiffReviewSkeletonLines(lineWidths: [0.55, 0.4, 0.65])
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[4]).background(input.theme.color("bg-1"))
        } else {
            message
        }
    }

    private var message: some View {
        VStack(alignment: .leading, spacing: scale.space[2]) {
            Text(title)
                .font(scale.meta.font(weight: isDeferred ? .semibold : .regular))
                .foregroundColor(isDeferred ? input.theme.color("fg") : input.theme.color("fg-dim"))
            if isDeferred {
                Text("\((input.file.summary.additions + input.file.summary.deletions).formatted()) changed lines. Rendering may be slow.")
                    .font(scale.meta.font).foregroundColor(input.theme.color("fg-dim"))
                let hiddenItems = input.inlineFeedback.count + input.draftComments.count + input.threads.count
                if hiddenItems > 0 {
                    Text("^[\(hiddenItems) comment](inflect: true) hidden — show the full diff to view.")
                        .font(scale.meta.font).foregroundColor(input.theme.color("fg-dim"))
                        .accessibilityIdentifier("diff-review-render-budget-hidden-comments-\(input.file.id.rawValue)")
                }
                Button {
                    input.state.showFullDiffOverride = true
                } label: {
                    Text("Show full diff").font(scale.meta.font(weight: .semibold))
                        .foregroundColor(input.theme.color("fg-muted"))
                        .padding(.horizontal, scale.space[3]).frame(height: 24)
                        .background(input.theme.color("bg-3"))
                        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("diff-review-show-full-diff-\(input.file.id.rawValue)")
                .background(ReviewDraftCommentActionPressMarker(
                    identifier: "diff-review-show-full-diff-\(input.file.id.rawValue)",
                    label: "Show full diff"
                ) {
                    input.state.showFullDiffOverride = true
                })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[4]).background(input.theme.color("bg-1"))
        .background(DiffReviewAccessibilityMarker(
            identifier: isDeferred
                ? "diff-review-render-budget-\(input.file.id.rawValue)"
                : "diff-review-placeholder-\(input.file.id.rawValue)",
            label: title
        ))
    }
}

struct AppKitDiffReviewImageRowBody: View {
    @Environment(\.designScale) private var scale
    let input: AppKitDiffReviewRowInput
    var loadsImage = false

    var body: some View {
        Group {
            if input.state.imageState.isLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, scale.space[3])
                    .background(DiffReviewAccessibilityMarker(
                        identifier: "diff-review-image-loading-\(input.file.id.rawValue)",
                        label: "Loading image diff"
                    ))
            }
            if let pair = input.state.imageState.pair ?? input.file.imageProvider.flatMap({ DiffReviewImagePairCache.shared.pair(for: $0.id) }) {
                ImageDiffComparisonContent(
                    pair: pair,
                    state: input.state.imageState.presentation,
                    boundedHeight: 360,
                    annotation: annotationPresentation(for: pair)
                )
                if let message = failureMessage(in: pair) {
                    HStack(spacing: scale.space[3]) {
                        Text(message).font(scale.meta.font).foregroundColor(input.theme.color("warn"))
                        Spacer()
                        Button("Retry") { Task { await input.state.imageState.retry() } }
                            .buttonStyle(.plain).font(scale.meta.font(weight: .semibold))
                            .foregroundColor(input.theme.color("fg-muted"))
                            .padding(.horizontal, scale.space[2]).frame(height: 24)
                            .background(input.theme.color("bg-3"))
                            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                            .accessibilityIdentifier("diff-review-image-retry-\(input.file.id.rawValue)")
                            .background(ReviewDraftCommentActionPressMarker(
                                identifier: "diff-review-image-retry-\(input.file.id.rawValue)",
                                label: "Retry image diff"
                            ) {
                                Task { await input.state.imageState.retry() }
                            })
                    }
                    .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3])
                    .background(DiffReviewAccessibilityMarker(
                        identifier: "diff-review-image-failure-\(input.file.id.rawValue)", label: message
                    ))
                }
            }
        }
        .background(input.theme.color("bg-1"))
        .task(id: input.file.imageProvider?.id) {
            guard loadsImage else { return }
            guard let provider = input.file.imageProvider else {
                input.state.imageState.clear()
                return
            }
            await input.state.imageState.load(provider: provider)
        }
    }

    private func annotationPresentation(for pair: ImageDiffPair) -> ImageDiffAnnotationPresentation? {
        Self.annotationPresentation(input: input, pair: pair)
    }

    @MainActor
    static func annotationPresentation(
        input: AppKitDiffReviewRowInput,
        pair: ImageDiffPair
    ) -> ImageDiffAnnotationPresentation? {
        guard input.allowsNonLineDraftCommentCreation else { return nil }
        let comments = ReviewDraftCommentPlacement.position(input.draftComments, in: []).image
        let markersBySide = Dictionary(grouping: comments.enumerated().compactMap { index, comment -> (DiffReviewInlineFeedbackSide, ImageDiffAnnotationMarker)? in
            guard case .image(let side, let x, let y) = comment.anchor else { return nil }
            return (side, .init(id: comment.id, number: index + 1, normalizedX: x, normalizedY: y))
        }, by: \.0).mapValues { $0.map(\.1) }
        var pendingPointBySide: [DiffReviewInlineFeedbackSide: CGPoint] = [:]
        if case .image(let side, let x, let y) = input.state.pendingNonLineDraftAnchor {
            pendingPointBySide[side] = CGPoint(x: x, y: y)
        }
        return ImageDiffAnnotationPresentation(
            markersBySide: markersBySide,
            pendingPointBySide: pendingPointBySide,
            focusedMarkerID: input.state.hoveredDraftCommentID ?? input.focusedDraftCommentID,
            onPointSelected: { side, point in input.beginImageDraft(side: side, point: point) },
            onMarkerSelected: { id in
                guard let comment = comments.first(where: { $0.id == id }) else { return }
                input.state.actionRelay.selectDraftComment(comment)
            }
        )
    }

    private func failureMessage(in pair: ImageDiffPair) -> String? {
        switch (pair.before, pair.after) {
        case (.failed(let failure), _), (_, .failed(let failure)): failure.message
        default: nil
        }
    }
}

struct DiffReviewContextErrorRowBody: View {
    @Environment(\.designScale) private var scale
    let fileID: DiffReviewFileID
    let message: String
    let theme: Theme

    var body: some View {
        Text("Could not load surrounding context: \(message)")
            .font(scale.meta.font)
            .foregroundColor(theme.color("warn"))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, scale.space[4])
            .padding(.vertical, scale.space[2])
            .background(theme.color("bg-2"))
            .overlay(Rectangle().fill(theme.color("line")).frame(height: 0.5), alignment: .bottom)
            .background(DiffReviewAccessibilityMarker(
                identifier: "diff-review-context-error-\(fileID.rawValue)",
                label: "Could not load surrounding context: \(message)"
            ))
    }
}

struct DiffReviewFileNoticeRowBody: View {
    @Environment(\.designScale) private var scale
    let message: String
    let theme: Theme

    var body: some View {
        Text(message)
            .font(scale.meta.font)
            .foregroundColor(theme.color("fg-dim"))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, scale.space[4])
            .padding(.vertical, scale.space[2])
            .background(theme.color("bg-2"))
            .overlay(Rectangle().fill(theme.color("line")).frame(height: 0.5), alignment: .bottom)
    }
}

struct AppKitDiffReviewImageThreadRowBody: View {
    @Environment(\.designScale) private var scale
    let thread: DiffInlineCommentThread
    let input: AppKitDiffReviewRowInput

    var body: some View {
        DiffInlineCommentCard(
            thread: thread,
            onReply: { input.state.actionRelay.reply(to: thread, body: $0) },
            onStageReply: { input.state.actionRelay.stageReply(to: thread, body: $0) },
            onResolve: { input.state.actionRelay.resolve(thread) },
            onUnresolve: { input.state.actionRelay.unresolve(thread) },
            onEdit: { input.state.actionRelay.edit($0, in: thread, body: $1) },
            onDelete: { input.state.actionRelay.delete($0, in: thread) },
            canReply: input.actionPresence.canReply && thread.viewerCanReply,
            canResolve: input.actionPresence.canResolve && (thread.viewerCanResolve || thread.viewerCanUnresolve),
            canEdit: input.actionPresence.canEdit,
            canDelete: input.actionPresence.canDelete,
            canAddToReview: input.actionPresence.canAddToReview,
            editorState: input.state.bindingForThreadCommentEditor(thread.id),
            onActiveChange: { active in
                input.state.activeThreadID = active
                    ? thread.id
                    : (input.state.activeThreadID == thread.id ? nil : input.state.activeThreadID)
            }
        )
        .background(DiffReviewAccessibilityMarker(
            identifier: "diff-review-image-thread-\(thread.id)",
            label: "Image review thread"
        ))
        .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3])
        .background(input.theme.color("bg-1"))
    }
}

struct AppKitDiffReviewImageAnnotationRowBody: View {
    @Environment(\.designScale) private var scale
    let annotation: DiffInlineAnnotation
    let input: AppKitDiffReviewRowInput

    var body: some View {
        DiffInlineAnnotationCard(annotation: annotation)
            .background(DiffReviewAccessibilityMarker(
                identifier: "diff-review-image-annotation-\(annotation.id)",
                label: annotation.message
            ))
            .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3])
            .background(input.theme.color("bg-1"))
    }
}

struct AppKitDiffReviewInlineFeedbackRowBody: View {
    @Environment(\.designScale) private var scale
    let item: DiffReviewInlineFeedback
    let input: AppKitDiffReviewRowInput
    var rows: [DiffDisplayRow]? = nil

    @ViewBuilder
    var body: some View {
        if let rows {
            DiffFeedbackLaneView(
                lane: DiffFeedbackLaneResolver.lane(for: item),
                layoutMode: input.layoutMode,
                rows: rows
            ) {
                card.padding(.horizontal, scale.space[4])
            }
            .padding(.vertical, scale.space[3]).background(input.theme.color("bg-1"))
            .overlay(Rectangle().fill(input.theme.color("line")).frame(height: 0.5), alignment: .bottom)
        } else {
            card.padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3]).background(input.theme.color("bg-1"))
                .overlay(Rectangle().fill(input.theme.color("line")).frame(height: 0.5), alignment: .bottom)
        }
    }

    private var card: some View {
        DiffReviewInlineFeedbackCard(
            item: item, file: input.file.summary, isFocused: item.id == input.focusedFeedbackID,
            actions: input.state.actionRelay.inlineFeedbackActionsForRow,
            onSelect: input.state.actionRelay.selectInlineFeedback,
            onHoverChange: { hovering in
                input.state.hoveredInlineFeedbackID = hovering
                    ? item.id
                    : (input.state.hoveredInlineFeedbackID == item.id ? nil : input.state.hoveredInlineFeedbackID)
            },
            onEditorActiveChange: { active in
                input.state.activeInlineFeedbackEditorID = active
                    ? item.id
                    : (input.state.activeInlineFeedbackEditorID == item.id ? nil : input.state.activeInlineFeedbackEditorID)
            },
            replyEditorState: input.state.bindingForInlineFeedbackReplyEditor(item.id)
        )
        .id(DiffReviewInlineFeedbackTargetID.targetID(feedbackID: item.id, fileID: input.file.id))
    }
}

struct AppKitDiffReviewDraftCommentRowBody: View {
    @Environment(\.designScale) private var scale
    let comment: ReviewDraftComment
    let input: AppKitDiffReviewRowInput
    var rows: [DiffDisplayRow]? = nil
    var movedLines: ClosedRange<Int>? = nil

    @ViewBuilder
    var body: some View {
        if let rows {
            DiffFeedbackLaneView(
                lane: DiffFeedbackLaneResolver.lane(for: comment),
                layoutMode: input.layoutMode,
                rows: rows
            ) {
                card.padding(.horizontal, scale.space[4])
            }
            .padding(.vertical, scale.space[3]).background(input.theme.color("bg-1"))
            .overlay(Rectangle().fill(input.theme.color("line")).frame(height: 0.5), alignment: .bottom)
        } else {
            card.padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3]).background(input.theme.color("bg-1"))
                .overlay(Rectangle().fill(input.theme.color("line")).frame(height: 0.5), alignment: .bottom)
        }
    }

    private var card: some View {
        ReviewDraftCommentCard(
            comment: comment, file: input.file.summary,
            isFocused: comment.id == input.focusedDraftCommentID,
            markerNumber: markerNumber,
            movedLines: movedLines,
            actions: input.draftCommentActions ?? input.state.actionRelay.draftCommentActionsForRow,
            reviewFeedbackTarget: input.reviewFeedbackTarget ?? .init(
                title: input.file.summary.path, repositoryPath: nil,
                providerDescription: nil, sourceDescription: "Local draft comment"
            ),
            onSelect: input.state.actionRelay.selectDraftComment,
            onHoverChange: { hovering in
                input.state.hoveredDraftCommentID = hovering
                    ? comment.id
                    : (input.state.hoveredDraftCommentID == comment.id ? nil : input.state.hoveredDraftCommentID)
            },
            onEditorActiveChange: { active in
                input.state.activeDraftCommentEditorID = active
                    ? comment.id
                    : (input.state.activeDraftCommentEditorID == comment.id ? nil : input.state.activeDraftCommentEditorID)
            },
            editorState: input.state.bindingForDraftCommentEditor(comment.id)
        )
        .id(DiffReviewDraftCommentTargetID.targetID(commentID: comment.id, fileID: input.file.id))
    }

    private var markerNumber: Int? {
        guard case .image = comment.anchor else { return nil }
        return ReviewDraftCommentPlacement.position(input.draftComments, in: []).image
            .firstIndex(where: { $0.id == comment.id }).map { $0 + 1 }
    }
}

struct AppKitDiffReviewGroupHeaderRowBody: View {
    @Environment(\.designScale) private var scale
    let group: DiffDisplayGroup
    let input: AppKitDiffReviewRowInput

    var body: some View {
        HStack(spacing: scale.space[2]) {
            Text(group.header)
                .font(CenterTypography.codeFont(family: input.codeFontFamily, size: input.codeFontSize - 1))
                .foregroundColor(input.theme.color("fg-muted")).lineLimit(1)
            Spacer(minLength: scale.space[3])
            if !DiffCollapsedContextController.collapsedRowIDs(in: group).isEmpty {
                let expanded = DiffCollapsedContextController.isExpanded(
                    group, expandedIDs: input.state.expandedCollapsedRowIDs
                )
                Button {
                    input.state.expandedCollapsedRowIDs = DiffCollapsedContextController.toggled(
                        group, expandedIDs: input.state.expandedCollapsedRowIDs
                    )
                } label: {
                    Image(systemName: expanded ? "minus.square" : "plus.square")
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(input.theme.color("fg-muted"))
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain).help(expanded ? "Collapse context" : "Expand context")
                .accessibilityIdentifier("diff-review-context-toggle-\(input.file.id.rawValue)-\(group.id)")
                .overlay(ReviewDraftCommentActionPressMarker(
                    identifier: "diff-review-context-toggle-\(input.file.id.rawValue)-\(group.id)",
                    label: expanded ? "Collapse context" : "Expand context"
                ) {
                    input.state.expandedCollapsedRowIDs = DiffCollapsedContextController.toggled(
                        group, expandedIDs: input.state.expandedCollapsedRowIDs
                    )
                })
            }
        }
        .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[2]).background(input.theme.color("bg-2"))
        .overlay(Rectangle().fill(input.theme.color("line")).frame(height: 0.5), alignment: .bottom)
    }
}

struct AppKitDiffReviewSegmentRowBody: View {
    let rows: [DiffDisplayRow]
    let rowsSignature: DiffDisplayRowsSignature
    let group: DiffDisplayGroup
    let input: AppKitDiffReviewRowInput

    var body: some View {
        DiffPaneTextDocumentView(
            group: .init(id: group.id, header: group.header, sourceHunk: group.sourceHunk, rows: rows, rowsSignature: rowsSignature),
            expandedCollapsedRowIDs: input.state.expandedCollapsedRowIDs,
            layoutMode: input.layoutMode, wrapLines: input.wrapLines, showWhitespace: input.showWhitespace,
            fileExtension: LanguageRegistry.highlighterExtension(forPath: input.file.summary.path),
            codeFontFamily: input.codeFontFamily, codeFontSize: input.codeFontSize, theme: input.theme,
            lspContext: input.lspContext,
            activeCommentHighlight: input.activeHighlight(for: rows),
            allowsReviewLineSelection: input.allowsDraftCommentCreation,
            onReviewLineSelected: input.beginPendingDraft,
            onContextExpansion: input.loadContextAndExpand
        )
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct AppKitDiffReviewThreadRowBody: View {
    let thread: DiffInlineCommentThread
    let rows: [DiffDisplayRow]
    let input: AppKitDiffReviewRowInput

    var body: some View {
        DiffFeedbackLaneView(lane: DiffFeedbackLaneResolver.lane(for: thread), layoutMode: input.layoutMode, rows: rows) {
            DiffInlineCommentCard(
                thread: thread, onReply: { input.state.actionRelay.reply(to: thread, body: $0) },
                onStageReply: { input.state.actionRelay.stageReply(to: thread, body: $0) },
                onResolve: { input.state.actionRelay.resolve(thread) }, onUnresolve: { input.state.actionRelay.unresolve(thread) },
                onEdit: { input.state.actionRelay.edit($0, in: thread, body: $1) },
                onDelete: { input.state.actionRelay.delete($0, in: thread) },
                canReply: input.actionPresence.canReply && thread.viewerCanReply,
                canResolve: input.actionPresence.canResolve && (thread.viewerCanResolve || thread.viewerCanUnresolve),
                canEdit: input.actionPresence.canEdit,
                canDelete: input.actionPresence.canDelete,
                canAddToReview: input.actionPresence.canAddToReview,
                editorState: input.state.bindingForThreadCommentEditor(thread.id),
                onActiveChange: { active in
                    input.state.activeThreadID = active
                        ? thread.id
                        : (input.state.activeThreadID == thread.id ? nil : input.state.activeThreadID)
                }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct AppKitDiffReviewAnnotationRowBody: View {
    let annotation: DiffInlineAnnotation
    let rows: [DiffDisplayRow]
    let input: AppKitDiffReviewRowInput

    var body: some View {
        DiffFeedbackLaneView(lane: DiffFeedbackLaneResolver.lane(for: annotation), layoutMode: input.layoutMode, rows: rows) {
            DiffInlineAnnotationCard(annotation: annotation).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct AppKitDiffReviewComposerRowBody: View {
    @Environment(\.designScale) private var scale
    let rows: [DiffDisplayRow]
    let input: AppKitDiffReviewRowInput
    @FocusState private var isFocused: Bool

    /// Not private so tests can exercise the file/image-anchor branch
    /// directly rather than relying on brittle accessibility-tree rendering.
    var composerContext: ReviewDraftComposerContext? {
        if let anchor = input.state.pendingDraftAnchor {
            return ReviewDraftComposerContext(path: anchor.path, anchor: .line(
                side: anchor.side,
                startLine: anchor.line,
                endLine: anchor.endLine,
                selectedText: anchor.selectedText
            ))
        }
        if input.state.pendingNonLineDraftAnchor != nil {
            return ReviewDraftComposerContext(path: input.file.summary.path, anchor: input.state.pendingNonLineDraftAnchor)
        }
        return nil
    }

    var body: some View {
        DiffFeedbackLaneView(lane: input.state.pendingDraftAnchor.map(DiffFeedbackLaneResolver.lane) ?? .full, layoutMode: input.layoutMode, rows: rows) {
            VStack(alignment: .leading, spacing: scale.space[3]) {
                if let composerContext {
                    Text(composerContext.headerText)
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(input.theme.color("fg-dim"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("diff-review-draft-composer-header")
                }
                ReviewDraftComposerTextEditor(
                    text: Binding(
                        get: { input.state.pendingDraftBody },
                        set: { input.state.pendingDraftBody = $0 }
                    ),
                    theme: input.theme,
                    isFocused: $isFocused,
                    focusRequestGeneration: input.state.draftComposerFocusRequestGeneration,
                    codeBlockStyle: .standard(
                        theme: input.theme,
                        baseFont: .systemFont(ofSize: 12), // design-literal: AppKit text view font
                        baseColor: NSColor(input.theme.color("fg")),
                        monoSize: 12 // design-literal: AppKit text view font
                    ),
                    composerContext: composerContext,
                    insertCodeGeneration: input.state.insertCodeGeneration,
                    onInsertCodeConsumed: { input.state.insertCodeGeneration = 0 },
                    onSave: input.savePendingDraft,
                    onCancel: input.clearPendingDraft
                )
                    .frame(minHeight: 76, maxHeight: 104)
                    .background {
                        if input.state.isDraftComposerFocused {
                            DiffReviewAccessibilityMarker(
                                identifier: "diff-review-draft-composer-focused",
                                label: "Draft comment composer focused"
                            )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    .overlay(RoundedRectangle(cornerRadius: scale.radius.medium)
                        .stroke(input.theme.color("accent").opacity(0.65), lineWidth: 0.75))
                    .accessibilityIdentifier("diff-review-draft-composer")
                HStack {
                    if composerContext?.codeSnippet != nil {
                        Button("Insert code") { input.state.insertCodeGeneration &+= 1 }
                            .buttonStyle(.plain).font(scale.caption.font(weight: .semibold))
                            .foregroundColor(input.theme.color("fg-muted"))
                            .padding(.horizontal, scale.space[2]).frame(height: 24)
                            .background(input.theme.color("bg-3"))
                            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                            .accessibilityIdentifier("diff-review-draft-composer-insert-code")
                    }
                    Spacer()
                    Button("Cancel", action: input.clearPendingDraft)
                        .buttonStyle(.plain).font(scale.caption.font(weight: .semibold))
                        .foregroundColor(input.theme.color("fg-muted"))
                        .padding(.horizontal, scale.space[2]).frame(height: 24)
                        .background(input.theme.color("bg-3"))
                        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                        .accessibilityIdentifier("diff-review-draft-composer-cancel")
                    Button("Save", action: input.savePendingDraft)
                        .buttonStyle(.plain).font(scale.caption.font(weight: .semibold))
                        .foregroundColor(input.theme.color("bg-1"))
                        .padding(.horizontal, scale.space[2]).frame(height: 24)
                        .background(input.theme.color("accent"))
                        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                        .accessibilityIdentifier("diff-review-draft-composer-save")
                }
            }
            .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3]).background(input.theme.color("bg-1"))
            .overlay(Rectangle().fill(input.theme.color("line")).frame(height: 0.5), alignment: .bottom)
            .background(DiffReviewAccessibilityMarker(
                identifier: "diff-review-draft-composer-marker", label: "Draft comment composer"
            ))
            .onChange(of: isFocused) { _, focused in input.state.isDraftComposerFocused = focused }
            .onChange(of: input.state.isDraftComposerFocused) { _, focused in isFocused = focused }
            .onAppear { isFocused = input.state.isDraftComposerFocused }
        }
    }
}
