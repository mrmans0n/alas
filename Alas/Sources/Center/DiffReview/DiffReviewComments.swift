import AppKit
import SwiftUI

struct PendingContextExpansion {
    let key: DiffContextExpansionKey
    let mode: DiffContextExpansionMode
    let edge: DiffContextExpansionEdge?
}

/// O(1) signal that resets loaded context state when the file, its context
/// provider, or its structural layout changes.
struct DiffReviewContextStateSignature: Equatable {
    let fileID: String
    let providerID: String
    let structuralHash: Int?
}

enum DiffReviewActiveCommentCandidate: Equatable {
    case draft(String)
    case inlineFeedback(String)
    case thread(String)
}

enum DiffReviewHunkFusionResolver {
    static func states(for groups: [DiffReviewRenderContext.Group]) -> [DiffPaneHunkFusionState] {
        var states = DiffPaneHunkFusionResolver.states(for: groups.map(\.displayGroup))
        guard states.count == groups.count else { return states }

        for index in groups.indices.dropLast()
            where states[index].fusedWithNext && !groups[index + 1].inlineFeedback.isEmpty {
            states[index] = DiffPaneHunkFusionState(
                fusedWithPrevious: states[index].fusedWithPrevious,
                fusedWithNext: false
            )
            states[index + 1] = DiffPaneHunkFusionState(
                fusedWithPrevious: false,
                fusedWithNext: states[index + 1].fusedWithNext
            )
        }

        return states
    }
}

struct DiffReviewActiveCommentIDs {
    var hoveredDraftCommentID: String?
    var focusedDraftCommentID: String?
    var hoveredInlineFeedbackID: String?
    var focusedFeedbackID: String?
    var activeThreadID: String?

    var orderedCandidates: [DiffReviewActiveCommentCandidate] {
        [
            hoveredDraftCommentID.map(DiffReviewActiveCommentCandidate.draft),
            hoveredInlineFeedbackID.map(DiffReviewActiveCommentCandidate.inlineFeedback),
            activeThreadID.map(DiffReviewActiveCommentCandidate.thread),
            focusedDraftCommentID.map(DiffReviewActiveCommentCandidate.draft),
            focusedFeedbackID.map(DiffReviewActiveCommentCandidate.inlineFeedback),
        ].compactMap(\.self)
    }
}

enum ReviewDraftComposerKeyboardAction: Equatable {
    case save
    case cancel

    static func resolve(key: String, modifiers: NSEvent.ModifierFlags) -> Self? {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        if key == "\r", flags.contains(.command) {
            return .save
        }
        if key == "\u{1b}" {
            return .cancel
        }
        return nil
    }
}

enum ReviewDraftQuote {
    static func markdown(path: String, selectedText: String) -> String {
        let code = selectedText.trimmingCharacters(in: .newlines)
        var longestBacktickRun = 0
        var currentBacktickRun = 0
        for character in code {
            if character == "`" {
                currentBacktickRun += 1
                longestBacktickRun = max(longestBacktickRun, currentBacktickRun)
            } else {
                currentBacktickRun = 0
            }
        }
        let fence = String(repeating: "`", count: max(3, longestBacktickRun + 1))
        let language = LanguageRegistry.codeFenceLanguage(forPath: path)
        return "\(fence)\(language)\n\(code)\n\(fence)"
    }

    static func insertion(markdown: String, in text: String, replacing range: NSRange) -> String {
        let text = text as NSString
        let before = text.substring(to: range.location)
        let after = text.substring(from: NSMaxRange(range))
        let prefix = before.isEmpty || before.hasSuffix("\n") ? "" : "\n\n"
        let suffix = after.isEmpty || after.hasPrefix("\n") ? "" : "\n\n"
        return prefix + markdown + suffix
    }
}

/// What the composer header shows and what "Insert code" drops into the
/// message. `lineDescription` mirrors the rail's line labels ("lines 12-15");
/// `codeSnippet` is `nil` for whole-file anchors, where there is nothing to
/// quote.
struct ReviewDraftComposerContext {
    let fileLabel: String
    let lineDescription: String?
    let codeSnippet: String?

    init(path: String, selectedText: String?, lineRange: ClosedRange<Int>?) {
        self.fileLabel = (path as NSString).lastPathComponent
        self.lineDescription = lineRange.map { range in
            range.lowerBound == range.upperBound
                ? "line \(range.lowerBound)"
                : "lines \(range.lowerBound)-\(range.upperBound)"
        }
        if let selectedText, !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            codeSnippet = ReviewDraftQuote.markdown(path: path, selectedText: selectedText)
        } else {
            codeSnippet = nil
        }
    }

    init(path: String, anchor: ReviewDraftCommentAnchor?) {
        switch anchor {
        case .line(_, let startLine, let endLine, let selectedText):
            self.init(
                path: path,
                selectedText: selectedText,
                lineRange: min(startLine, endLine ?? startLine)...max(startLine, endLine ?? startLine)
            )
        default:
            self.init(path: path, selectedText: nil, lineRange: nil)
        }
    }

    var headerText: String {
        lineDescription.map { "Adding a comment on \(fileLabel) \($0)" }
            ?? "Adding a comment on \(fileLabel)"
    }
}

struct ReviewDraftComposerTextEditor: NSViewRepresentable {
    @Binding var text: String
    let theme: Theme
    let isFocused: FocusState<Bool>.Binding
    let focusRequestGeneration: Int
    let codeBlockStyle: MarkdownCodeBlockStyle?
    var composerContext: ReviewDraftComposerContext? = nil
    var insertCodeGeneration: Int = 0
    var onInsertCodeConsumed: () -> Void = {}
    let onSave: () -> Void
    let onCancel: () -> Void

    init(
        text: Binding<String>,
        theme: Theme,
        isFocused: FocusState<Bool>.Binding,
        focusRequestGeneration: Int = 0,
        codeBlockStyle: MarkdownCodeBlockStyle? = nil,
        composerContext: ReviewDraftComposerContext? = nil,
        insertCodeGeneration: Int = 0,
        onInsertCodeConsumed: @escaping () -> Void = {},
        onSave: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        _text = text
        self.theme = theme
        self.isFocused = isFocused
        self.focusRequestGeneration = focusRequestGeneration
        self.codeBlockStyle = codeBlockStyle
        self.composerContext = composerContext
        self.insertCodeGeneration = insertCodeGeneration
        self.onInsertCodeConsumed = onInsertCodeConsumed
        self.onSave = onSave
        self.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false

        let textView = ReviewDraftComposerNSTextView()
        textView.delegate = context.coordinator
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 10, height: 9)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.string = text
        textView.onKeyboardAction = context.coordinator.perform
        textView.onWindowChanged = { [weak coordinator = context.coordinator] in
            coordinator?.requestFocusIfNeeded()
        }
        textView.onFocusedWindowDetachment = { [weak coordinator = context.coordinator] in
            coordinator?.invalidateFulfilledFocusRequest()
        }
        scrollView.documentView = textView
        context.coordinator.textView = textView
        applyTheme(to: scrollView, textView: textView)
        applyCodeBlockStyle(to: textView)
        context.coordinator.requestFocusIfNeeded()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ReviewDraftComposerNSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        textView.onKeyboardAction = context.coordinator.perform
        textView.onWindowChanged = { [weak coordinator = context.coordinator] in
            coordinator?.requestFocusIfNeeded()
        }
        applyTheme(to: scrollView, textView: textView)
        applyCodeBlockStyle(to: textView)
        context.coordinator.requestInsertCodeIfNeeded()
        context.coordinator.requestFocusIfNeeded()
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelScheduledFocusRequest()
        coordinator.cancelScheduledInsertCode()
        guard let textView = scrollView.documentView as? ReviewDraftComposerNSTextView else { return }
        textView.onKeyboardAction = nil
        textView.onWindowChanged = nil
        textView.onFocusedWindowDetachment = nil
        coordinator.editorUndoManager.removeAllActions()
        textView.delegate = nil
    }

    private func applyTheme(to scrollView: NSScrollView, textView: NSTextView) {
        scrollView.wantsLayer = true
        scrollView.layer?.backgroundColor = NSColor(theme.color("bg-2")).cgColor
        textView.font = .systemFont(ofSize: 12) // design-literal: AppKit text view font
        textView.textColor = NSColor(theme.color("fg"))
        textView.insertionPointColor = NSColor(theme.color("accent"))
    }

    private func applyCodeBlockStyle(to textView: PairedDelimiterTextView) {
        textView.markdownFencesEnabled = codeBlockStyle != nil
        textView.markdownCodeBlockStyle = codeBlockStyle
        // `textView.string = text` above (on both the initial `makeNSView`
        // build and every `updateNSView` sync) discards every attribute, so
        // the restyle has to run on each sync here, not only on
        // `textDidChange` — otherwise a fenced draft restored from a store
        // reload after the composer already mounted would render unstyled.
        guard let codeBlockStyle, let storage = textView.textStorage else { return }
        MarkdownCodeBlockStyler.restyle(storage, in: nil, style: codeBlockStyle)
        textView.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let editorUndoManager = UndoManager()
        var parent: ReviewDraftComposerTextEditor
        weak var textView: NSTextView?
        private var latestFulfilledFocusRequestGeneration = 0
        private var latestInsertCodeGeneration = 0
        private var scheduledInsertCodeTask: Task<Void, Never>?

        func undoManager(for view: NSTextView) -> UndoManager? { editorUndoManager }
        private var scheduledFocusRequestGeneration: Int?
        private var scheduledFocusTask: Task<Void, Never>?

        init(_ parent: ReviewDraftComposerTextEditor) {
            self.parent = parent
        }

        deinit {
            scheduledFocusTask?.cancel()
            scheduledInsertCodeTask?.cancel()
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            if let style = parent.codeBlockStyle, let storage = textView.textStorage {
                MarkdownCodeBlockStyler.restyle(storage, in: nil, style: style)
                textView.needsDisplay = true
            }
        }

        func textDidBeginEditing(_ notification: Notification) {
            parent.isFocused.wrappedValue = true
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.isFocused.wrappedValue = false
        }

        func requestInsertCodeIfNeeded() {
            let generation = parent.insertCodeGeneration
            if generation == 0 {
                latestInsertCodeGeneration = 0
                scheduledInsertCodeTask?.cancel()
                return
            }
            guard generation != latestInsertCodeGeneration else { return }
            latestInsertCodeGeneration = generation
            scheduledInsertCodeTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled,
                      let self,
                      self.parent.insertCodeGeneration == generation,
                      let markdown = self.parent.composerContext?.codeSnippet,
                      let textView = self.textView as? PairedDelimiterTextView
                else { return }
                let range = textView.selectedRange()
                let insertion = ReviewDraftQuote.insertion(markdown: markdown, in: textView.string, replacing: range)
                textView.performNativeTextInsertion {
                    textView.insertText(insertion, replacementRange: range)
                }
                // Reset the source generation so a coordinator recreated by
                // row recycling (e.g. the composer scrolls offscreen and
                // back) treats it as already consumed instead of replaying
                // the insertion.
                self.parent.onInsertCodeConsumed()
            }
        }

        func cancelScheduledInsertCode() {
            scheduledInsertCodeTask?.cancel()
            scheduledInsertCodeTask = nil
        }

        func invalidateFulfilledFocusRequest() {
            // A parked row keeps its coordinator, but detachment drops the
            // first responder. Its focus request must survive reattachment.
            latestFulfilledFocusRequestGeneration = 0
        }

        func requestFocusIfNeeded() {
            let generation = parent.focusRequestGeneration
            let hasExplicitRequest = generation > latestFulfilledFocusRequestGeneration
            let hasLegacyRequest = generation == 0 && parent.isFocused.wrappedValue
            guard hasExplicitRequest || hasLegacyRequest else {
                cancelScheduledFocusRequest()
                return
            }
            guard scheduledFocusRequestGeneration != generation else { return }

            cancelScheduledFocusRequest()
            scheduledFocusRequestGeneration = generation
            scheduledFocusTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                defer {
                    if self.scheduledFocusRequestGeneration == generation {
                        self.scheduledFocusRequestGeneration = nil
                        self.scheduledFocusTask = nil
                    }
                }

                guard self.parent.focusRequestGeneration == generation else { return }
                if generation == 0 {
                    guard self.parent.isFocused.wrappedValue else { return }
                } else {
                    guard generation > self.latestFulfilledFocusRequestGeneration else { return }
                }
                guard let textView = self.textView,
                      let window = textView.window
                else { return }

                if window.firstResponder !== textView {
                    guard window.makeFirstResponder(textView) else { return }
                }
                if generation > 0 {
                    self.latestFulfilledFocusRequestGeneration = generation
                }
            }
        }

        func cancelScheduledFocusRequest() {
            scheduledFocusTask?.cancel()
            scheduledFocusTask = nil
            scheduledFocusRequestGeneration = nil
        }

        func perform(_ action: ReviewDraftComposerKeyboardAction) {
            switch action {
            case .save:
                parent.onSave()
            case .cancel:
                parent.onCancel()
            }
        }
    }
}

private final class ReviewDraftComposerNSTextView: PairedDelimiterTextView {
    var onKeyboardAction: (@MainActor (ReviewDraftComposerKeyboardAction) -> Void)?
    var onWindowChanged: (@MainActor () -> Void)?
    var onFocusedWindowDetachment: (@MainActor () -> Void)?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window, window?.firstResponder === self {
            onFocusedWindowDetachment?()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?()
    }

    override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers ?? event.characters ?? ""
        if let action = ReviewDraftComposerKeyboardAction.resolve(key: key, modifiers: event.modifierFlags) {
            onKeyboardAction?(action)
            return
        }
        super.keyDown(with: event)
    }
}

enum ReviewDraftCommentDisplayPolicy {
    static let cardMinimumHeight: CGFloat = 86
    private static let estimatedBodyCharactersPerLine = 86
    private static let estimatedBodyLineHeight: CGFloat = 15.5
    private static let cardNonBodyHeight: CGFloat = 52
    private static let stackVerticalPadding: CGFloat = 20
    private static let rowSpacing: CGFloat = 6

    static func estimatedHeight(for comments: [ReviewDraftComment]) -> CGFloat {
        guard !comments.isEmpty else { return 0 }

        let visibleHeights = comments.reduce(CGFloat(0)) { total, comment in
            total + estimatedCardHeight(for: comment)
        }
        let spacingHeight = CGFloat(max(0, comments.count - 1)) * rowSpacing
        return stackVerticalPadding + visibleHeights + spacingHeight
    }

    static func estimatedCardHeight(for comment: ReviewDraftComment) -> CGFloat {
        let bodyLineCount = estimatedLineCount(for: comment.bodyMarkdown)
        let bodyHeight = CGFloat(bodyLineCount) * estimatedBodyLineHeight

        return max(cardMinimumHeight, cardNonBodyHeight + bodyHeight)
    }

    private static func estimatedLineCount(for source: String) -> Int {
        let logicalLines = source.split(separator: "\n", omittingEmptySubsequences: false)
        return logicalLines.reduce(0) { total, line in
            total + max(1, Int(ceil(Double(line.count) / Double(estimatedBodyCharactersPerLine))))
        }
    }
}

enum DiffReviewInlineFeedbackDisplayPolicy {
    static let maximumVisibleCards = 3
    static let cardMinimumHeight: CGFloat = 78
    static let moreRowEstimatedHeight: CGFloat = 20
    private static let estimatedBodyCharactersPerLine = 86
    private static let estimatedBodyLineHeight: CGFloat = 15.5
    private static let cardNonBodyHeight: CGFloat = 46
    private static let stackVerticalPadding: CGFloat = 20
    private static let rowSpacing: CGFloat = 6

    struct Display {
        let visibleItems: [DiffReviewInlineFeedback]
        let hiddenCount: Int
    }

    static func display(for items: [DiffReviewInlineFeedback]) -> Display {
        display(for: items, includingRequiredIDs: [])
    }

    static func display(
        for items: [DiffReviewInlineFeedback],
        includingRequiredIDs requiredIDs: Set<String>
    ) -> Display {
        let visibleItems = Array(items.prefix(maximumVisibleCards))
        let visibleIDs = Set(visibleItems.map(\.id))
        let requiredItems = items.filter { requiredIDs.contains($0.id) && !visibleIDs.contains($0.id) }
        let visible = visibleItems + requiredItems
        return Display(
            visibleItems: visible,
            hiddenCount: max(0, items.count - visible.count)
        )
    }

    static func estimatedHeight(for itemCount: Int) -> CGFloat {
        guard itemCount > 0 else { return 0 }

        let visibleCount = min(itemCount, maximumVisibleCards)
        let hiddenCount = max(0, itemCount - visibleCount)
        let rowCount = visibleCount + (hiddenCount > 0 ? 1 : 0)
        let rowHeights = CGFloat(visibleCount) * cardMinimumHeight
            + (hiddenCount > 0 ? moreRowEstimatedHeight : 0)
        let spacingHeight = CGFloat(max(0, rowCount - 1)) * rowSpacing

        return stackVerticalPadding + rowHeights + spacingHeight
    }

    static func estimatedHeight(for items: [DiffReviewInlineFeedback]) -> CGFloat {
        guard !items.isEmpty else { return 0 }

        let display = display(for: items)
        let visibleHeights = display.visibleItems.reduce(CGFloat(0)) { total, item in
            total + estimatedCardHeight(for: item)
        }
        let rowCount = display.visibleItems.count + (display.hiddenCount > 0 ? 1 : 0)
        let moreHeight = display.hiddenCount > 0 ? moreRowEstimatedHeight : 0
        let spacingHeight = CGFloat(max(0, rowCount - 1)) * rowSpacing

        return stackVerticalPadding + visibleHeights + moreHeight + spacingHeight
    }

    static func estimatedCardHeight(for item: DiffReviewInlineFeedback) -> CGFloat {
        let bodyLineCount = estimatedLineCount(for: item.bodyPreview)
        let bodyHeight = CGFloat(bodyLineCount) * estimatedBodyLineHeight

        return max(cardMinimumHeight, cardNonBodyHeight + bodyHeight)
    }

    private static func estimatedLineCount(for source: String) -> Int {
        let logicalLines = source.split(separator: "\n", omittingEmptySubsequences: false)
        return logicalLines.reduce(0) { total, line in
            total + max(1, Int(ceil(Double(line.count) / Double(estimatedBodyCharactersPerLine))))
        }
    }
}

enum DiffReviewInlineFeedbackMarkdown {
    private static let typography = ACPChatTypography(fontFamily: "", fontSize: 11)

    @MainActor
    static func view(_ source: String, noninteractiveTapAction: (() -> Void)? = nil) -> some View {
        ACPMarkdownText(
            raw: source,
            typography: typography,
            showsCodeBlockCopyButton: false,
            noninteractiveTapAction: noninteractiveTapAction,
            // Diffs keep their density, and hosted rows don't see the setting.
            // No code hanging indent either: that belongs to the transcript.
            spacing: .init(block: 8, line: 0, codeHangingIndent: 0)
        )
    }

    @MainActor
    static func inlineMarkdown(_ source: String) -> AttributedString {
        var result = AttributedString()
        for block in ACPMarkdownParser.flatteningDetails(ACPMarkdownText.parse(source)) {
            let (text, literal) = {
            switch block {
            case .heading(_, let text), .paragraph(let text), .quote(let text):
                return (text, false)
            case .alert(let kind, let text):
                return (text.isEmpty ? kind.title : "\(kind.title): \(text)", false)
            case .taskList(let items):
                return (items.map { "[\($0.isChecked ? "x" : " ")] \($0.text)" }.joined(separator: " "), false)
            case .code(_, let body), .streamingCode(_, let body), .mermaid(let body), .visual(_, let body):
                return (body, true)
            case .chart(let chart):
                return (chart.title ?? "Chart", true)
            case .details(let summary, _, _):
                return (summary, false)
            case .image(let alt, let source):
                return (alt.isEmpty ? source : alt, true)
            case .table(let header, let rows):
                return (([header] + rows).map { $0.joined(separator: " ") }.joined(separator: " "), false)
            }
            }()
            if !result.characters.isEmpty { result.append(AttributedString("\n")) }
            result.append(literal ? AttributedString(text) : ACPMarkdownInlineRenderer.cleanAttributedString(text))
        }
        return result
    }

    @MainActor
    static func plainText(_ source: String) -> String {
        ACPMarkdownParser.flatteningDetails(ACPMarkdownText.parse(source)).compactMap { block -> String? in
            switch block {
            case .heading(_, let text), .paragraph(let text), .quote(let text):
                return ACPMarkdownInlineRenderer.plainText(text)
            case .alert(let kind, let text):
                return kind.title + " " + ACPMarkdownInlineRenderer.plainText(text)
            case .taskList(let items):
                return items.map { ACPMarkdownInlineRenderer.plainText($0.text) }.joined(separator: " ")
            case .code(_, let body), .streamingCode(_, let body):
                return body
            case .mermaid(let source):
                return source
            case .visual(let title, _):
                return title ?? "Visual"
            case .chart(let chart):
                return chart.title ?? "Chart"
            case .details(let summary, _, _):
                return ACPMarkdownInlineRenderer.plainText(summary)
            case .image(let alt, let source):
                return alt.isEmpty ? source : alt
            case .table(let header, let rows):
                return ([header] + rows).map { row in
                    row.map { ACPMarkdownInlineRenderer.plainText($0) }.joined(separator: " ")
                }.joined(separator: " ")
            }
        }.joined(separator: " ")
    }
}

struct ReviewDraftCommentEditorState: Equatable {
    var isEditing = false
    var editingBody = ""
}

/// One text button of a draft or feedback card's action row.
struct ReviewActionItem: Identifiable {
    let id: String
    let title: String
    let action: () -> Void
}

/// Trailing-aligned action row that reflows instead of truncating labels.
///
/// Cards shown inline in a diff can be narrower than their buttons, so the row
/// tries one line first, then the text buttons with the `trailing` control
/// (Send) on its own line, then the text buttons split over two lines.
struct ReviewActionRow<ActionButton: View, Trailing: View>: View {
    @Environment(\.designScale) private var scale
    let items: [ReviewActionItem]
    let hasTrailing: Bool
    @ViewBuilder let button: (ReviewActionItem) -> ActionButton
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        let split = (items.count + 1) / 2
        ViewThatFits(in: .horizontal) {
            HStack(spacing: scale.space[1]) {
                Spacer(minLength: 0)
                buttons(items)
                if hasTrailing { trailing() }
            }
            VStack(alignment: .trailing, spacing: scale.space[1]) {
                row { buttons(items) }
                if hasTrailing { row { trailing() } }
            }
            VStack(alignment: .trailing, spacing: scale.space[1]) {
                row { buttons(Array(items[..<split])) }
                row { buttons(Array(items[split...])) }
                if hasTrailing { row { trailing() } }
            }
        }
    }

    private func buttons(_ items: [ReviewActionItem]) -> some View {
        ForEach(items) { item in button(item) }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: scale.space[1]) {
            Spacer(minLength: 0)
            content()
        }
    }
}

struct ReviewDraftCommentCard: View {
    let comment: ReviewDraftComment
    let file: DiffReviewFileSummary
    let isFocused: Bool
    var markerNumber: Int? = nil
    /// Where a quoted comment shows when its code has moved since it was written.
    var movedLines: ClosedRange<Int>? = nil
    let actions: ReviewDraftCommentActions
    let reviewFeedbackTarget: ReviewFeedbackTarget
    let onSelect: (ReviewDraftComment) -> Void
    var onHoverChange: (Bool) -> Void = { _ in }
    var onEditorActiveChange: (Bool) -> Void = { _ in }
    var editorState: Binding<ReviewDraftCommentEditorState>?

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var localEditorState = ReviewDraftCommentEditorState()
    @FocusState private var editorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: scale.space[1]) {
            cardContent
                .background(selectionPressMarker)

            actionRow
        }
        .padding(scale.space[2])
        .frame(minHeight: ReviewDraftCommentDisplayPolicy.cardMinimumHeight, alignment: .top)
        .background(isFocused ? theme.color("accent-soft") : theme.color("bg-2"))
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .stroke(isFocused ? theme.color("accent") : statusColor.opacity(0.65), lineWidth: isFocused ? 1 : 0.75)
        )
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-draft-comment-\(comment.id)",
                label: accessibilityLabel
            )
        )
        .background(focusedMarker)
        .onHover { hovering in
            onHoverChange(Self.reportsHover(isHovered: hovering, isFocused: isFocused))
        }
        .onChange(of: editorStateBinding.wrappedValue.isEditing) { _, isEditing in
            onEditorActiveChange(isEditing)
        }
    }

    static func reportsHover(isHovered: Bool, isFocused: Bool) -> Bool {
        isHovered
    }

    private var cardContent: some View {
        HStack(alignment: .top, spacing: scale.space[2]) {
            RoundedRectangle(cornerRadius: 2) // design-literal: 3pt status stripe
                .fill(statusColor)
                .frame(width: 3)
                .contentShape(Rectangle())
                .onTapGesture(perform: selectWhenNotEditing)

            VStack(alignment: .leading, spacing: scale.space[1]) {
                HStack(spacing: scale.space[1]) {
                    Text(draftLabel)
                        .font(scale.caption.font(weight: .semibold))
                        .foregroundColor(statusColor)

                    if let markerNumber {
                        Text("#\(markerNumber)")
                            .font(scale.caption.font(weight: .semibold))
                            .foregroundColor(theme.color("accent"))
                    }

                    Text(lineDescription)
                        .font(scale.caption.font(weight: .regular))
                        .foregroundColor(theme.color("fg-faint"))

                    if comment.state == .resolved {
                        Text(resolvedLabel)
                            .font(scale.caption.font(weight: .regular))
                            .foregroundColor(theme.color("fg-faint"))
                    }
                }
                .lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture(perform: selectWhenNotEditing)

                ForEach(providerStateLabels.indices, id: \.self) { index in
                    let label = providerStateLabels[index]
                    Text(label.text)
                        .font(scale.caption.font(weight: .regular))
                        .foregroundColor(label.color)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if editorStateBinding.wrappedValue.isEditing {
                    ReviewDraftComposerTextEditor(
                        text: editorStateBinding.editingBody,
                        theme: theme,
                        isFocused: $editorFocused,
                        codeBlockStyle: .standard(
                            theme: theme,
                            baseFont: .systemFont(ofSize: 12), // design-literal: AppKit text view font
                            baseColor: NSColor(theme.color("fg")),
                            monoSize: 12 // design-literal: AppKit text view font
                        ),
                        onSave: saveEditingComment,
                        onCancel: cancelEditingComment
                    )
                    .frame(minHeight: 72)
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    .overlay(
                        RoundedRectangle(cornerRadius: scale.radius.medium)
                            .stroke(theme.color("line"), lineWidth: 0.75)
                    )
                    .accessibilityIdentifier("diff-review-draft-comment-editor-\(comment.id)")
                } else {
                    VStack(alignment: .leading, spacing: scale.space[1]) {
                        DiffReviewInlineFeedbackMarkdown.view(
                            comment.bodyMarkdown,
                            noninteractiveTapAction: selectWhenNotEditing
                        )

                        ForEach(comment.allReplies) { reply in
                            VStack(alignment: .leading, spacing: scale.space[0]) {
                                Text(reply.author.displayName)
                                    .font(scale.caption.font(weight: .semibold))
                                    .foregroundColor(theme.color("accent"))
                                DiffReviewInlineFeedbackMarkdown.view(
                                    reply.bodyMarkdown,
                                    noninteractiveTapAction: selectWhenNotEditing
                                )
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.leading, scale.space[2])
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1) // design-literal: 2pt reply stripe
                                    .fill(theme.color("accent"))
                                    .frame(width: 2)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var selectionPressMarker: some View {
        if !editorStateBinding.wrappedValue.isEditing {
            ReviewDraftCommentActionPressMarker(
                identifier: "diff-review-draft-comment-select-\(comment.id)",
                label: "Select draft comment",
                action: { onSelect(comment) }
            )
        }
    }

    private func selectWhenNotEditing() {
        guard !editorStateBinding.wrappedValue.isEditing else { return }
        onSelect(comment)
    }

    @ViewBuilder
    private var focusedMarker: some View {
        if isFocused {
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-draft-comment-focused-\(comment.id)",
                label: accessibilityLabel
            )
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        let availability = actions.availability(comment)
        if availability.canEdit
            || availability.canDelete
            || availability.canResolve
            || availability.canDismiss
            || availability.canCopyPrompt
            || availability.canShowSendToAgent
            || availability.canPublishProvider
        {
            ReviewActionRow(
                items: textActionItems(availability),
                hasTrailing: availability.canShowSendToAgent,
                button: { item in
                    actionButton(id: item.id, title: item.title, action: item.action)
                },
                trailing: {
                    sendToAgentControl(isEnabled: availability.canSendToAgent)
                }
            )
        }
    }

    /// The text buttons of the action row, in display order. The Send control
    /// is not one of them: it is the row's trailing control.
    private func textActionItems(_ availability: ReviewDraftCommentActionAvailability) -> [ReviewActionItem] {
        var items: [ReviewActionItem] = []
        if editorStateBinding.wrappedValue.isEditing {
            items.append(.init(id: "save", title: "Save") { saveEditingComment() })
            items.append(.init(id: "cancel", title: "Cancel") { cancelEditingComment() })
        } else if availability.canEdit {
            items.append(.init(id: "edit", title: "Edit") {
                editorStateBinding.wrappedValue.editingBody = comment.bodyMarkdown
                editorStateBinding.wrappedValue.isEditing = true
                editorFocused = true
            })
        }
        if availability.canDelete {
            items.append(.init(id: "delete", title: "Delete") { actions.delete(comment) })
        }
        if availability.canResolve {
            items.append(.init(id: "resolve", title: "Resolve") { actions.resolve(comment) })
        }
        if availability.canDismiss {
            items.append(.init(id: "dismiss", title: "Dismiss") { actions.dismiss(comment) })
        }
        if availability.canCopyPrompt {
            items.append(.init(id: "copy", title: "Copy") { actions.copyPrompt(feedbackBundle) })
        }
        if availability.canPublishProvider {
            items.append(.init(id: "publish", title: "Publish") { actions.publishProvider(comment) })
        }
        return items
    }

    @ViewBuilder
    private func sendToAgentControl(isEnabled: Bool) -> some View {
        let targets = actions.agentTargets()
        if targets.count > 1 {
            Menu {
                let existingTargets = targets.filter { !$0.isNewChat }
                let newChatTargets = targets.filter { $0.isNewChat }
                ForEach(existingTargets) { target in
                    Button {
                        actions.sendToAgent(feedbackBundle, target)
                    } label: {
                        sendToAgentTargetLabel(target)
                    }
                }
                if !existingTargets.isEmpty, !newChatTargets.isEmpty {
                    Divider()
                }
                ForEach(newChatTargets) { target in
                    Button {
                        actions.sendToAgent(feedbackBundle, target)
                    } label: {
                        sendToAgentTargetLabel(target)
                    }
                }
            } label: {
                sendActionLabel(enabled: isEnabled, showsMenuIndicator: true)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(!isEnabled)
            .help("Send")
            .accessibilityIdentifier("diff-review-draft-comment-action-send-\(comment.id)")
            .accessibilityLabel("Send")
        } else {
            sendActionButton(enabled: isEnabled, help: ReviewSendToAgentHelp.text("Send", targets: targets)) {
                guard let target = targets.first else { return }
                actions.sendToAgent(feedbackBundle, target)
            }
        }
    }

    private func sendToAgentTargetLabel(_ target: ReviewFeedbackAgentTarget) -> some View {
        Label {
            Text(target.title)
        } icon: {
            if let agent = actions.agent(target) {
                Image(nsImage: AgentLogoView.menuImage(for: agent, size: 14))
            } else {
                Image(systemName: "sparkle")
            }
        }
    }

    private func sendActionButton(enabled: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            sendActionLabel(enabled: enabled, showsMenuIndicator: false)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
        .accessibilityIdentifier(accessibilityIdentifier(forActionID: "send"))
        .accessibilityLabel("Send")
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "\(markerIdentifier(forActionID: "send"))-label",
                label: "Send"
            )
        )
        .background(
            ReviewDraftCommentActionPressMarker(
                identifier: markerIdentifier(forActionID: "send"),
                label: "Send",
                isEnabled: enabled,
                action: action
            )
        )
    }

    private func sendActionLabel(enabled: Bool, showsMenuIndicator: Bool) -> some View {
        HStack(spacing: scale.space[1]) {
            Image(systemName: "paperplane.fill")
                .font(scale.glyph.font)
            Text("Send")
                .font(scale.caption.font(weight: .semibold))
                .fixedSize()
            if showsMenuIndicator {
                Image(systemName: "chevron.down")
                    .font(scale.glyph.font(weight: .bold))
                    .padding(.leading, 1) // design-literal: optical gap before the menu chevron
            }
        }
        .foregroundColor(enabled ? theme.color("bg-0") : theme.color("fg-faint"))
        .padding(.horizontal, scale.space[2])
        .frame(height: 22)
        .background(enabled ? theme.color("accent") : theme.color("bg-3"))
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
    }

    private func actionButton(
        id: String,
        title: String,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(scale.caption.font(weight: .semibold))
                .fixedSize()
                .foregroundColor(enabled ? theme.color("fg-muted") : theme.color("fg-faint"))
                .padding(.horizontal, scale.space[2])
                .frame(height: 22)
                .background(theme.color("bg-3"))
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(title)
        .accessibilityIdentifier(accessibilityIdentifier(forActionID: id))
        .accessibilityLabel(title)
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "\(markerIdentifier(forActionID: id))-label",
                label: title
            )
        )
        .background(
            ReviewDraftCommentActionPressMarker(
                identifier: markerIdentifier(forActionID: id),
                label: title,
                isEnabled: enabled,
                action: action
            )
        )
    }

    private func accessibilityIdentifier(forActionID id: String) -> String {
        return "diff-review-draft-comment-button-\(id)-\(comment.id)"
    }

    private func markerIdentifier(forActionID id: String) -> String {
        if id == "publish" {
            return "diff-review-draft-comment-publish-\(comment.id)"
        }
        return "diff-review-draft-comment-action-\(id)-\(comment.id)"
    }

    private func saveEditingComment() {
        actions.edit(comment, editorStateBinding.wrappedValue.editingBody)
        cancelEditingComment()
    }

    private func cancelEditingComment() {
        editorStateBinding.wrappedValue.isEditing = false
        editorStateBinding.wrappedValue.editingBody = ""
        editorFocused = false
    }

    private var editorStateBinding: Binding<ReviewDraftCommentEditorState> {
        editorState ?? $localEditorState
    }

    private var feedbackBundle: ReviewFeedbackBundle {
        ReviewFeedbackBundle(
            target: reviewFeedbackTarget,
            comments: [comment]
        )
    }

    private var lineDescription: String {
        switch comment.anchor {
        case .file:
            return "whole file"
        case .image(let side, let x, let y):
            return String(format: "%@ image at %.1f%%, %.1f%%", side.rawValue, x * 100, y * 100)
        case .line(_, let startLine, let endLine, _):
            let range = movedLines ?? min(startLine, endLine ?? startLine)...max(startLine, endLine ?? startLine)
            if range.lowerBound == range.upperBound {
                return "line \(range.lowerBound)"
            }
            return "lines \(range.lowerBound)-\(range.upperBound)"
        }
    }

    private var draftLabel: String {
        let author = comment.effectiveAuthor
        return author.isAgent ? "\(author.displayName) draft" : "Local draft"
    }

    private var resolvedLabel: String {
        if let resolvedBy = comment.resolvedBy, resolvedBy.isAgent {
            return "resolved by \(resolvedBy.displayName)"
        }
        return "resolved"
    }

    private var accessibilityLabel: String {
        [
            "Local draft",
            lineDescription,
            comment.state == .resolved ? "resolved" : nil,
            providerStateLabels.map(\.text).joined(separator: ", "),
            DiffReviewInlineFeedbackMarkdown.plainText(comment.bodyMarkdown),
        ]
        .compactMap { part in
            guard let part, !part.isEmpty else { return nil }
            return part
        }
        .joined(separator: ", ")
    }

    private var providerStateLabels: [(text: String, color: Color)] {
        var labels: [(text: String, color: Color)] = []
        if let publish = comment.providerPublish {
            labels.append(("published to \(publish.provider.displayName)", theme.color("fg-faint")))
        }
        if let error = comment.providerError {
            labels.append(("\(error.provider.displayName) error: \(error.message)", theme.color("warn")))
        }
        return labels
    }

    private var statusColor: Color {
        switch comment.state {
        case .active:
            theme.color("warn")
        case .resolved:
            theme.color("add")
        case .dismissed:
            theme.color("fg-muted")
        }
    }
}

extension DiffReviewLineAnchor {
    var draftPlacementLine: Int {
        endLine ?? line
    }
}

struct ReviewDraftCommentActionPressMarker: NSViewRepresentable {
    let identifier: String
    let label: String
    var isEnabled = true
    let action: () -> Void

    func makeNSView(context: Context) -> ReviewDraftCommentActionPressView {
        let view = ReviewDraftCommentActionPressView(frame: .zero)
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityLabel(label)
        view.setAccessibilityRole(.button)
        view.setAccessibilityEnabled(isEnabled)
        view.isEnabled = isEnabled
        view.action = action
        return view
    }

    func updateNSView(_ view: ReviewDraftCommentActionPressView, context: Context) {
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityLabel(label)
        view.setAccessibilityRole(.button)
        view.setAccessibilityEnabled(isEnabled)
        view.isEnabled = isEnabled
        view.action = action
    }
}

final class ReviewDraftCommentActionPressView: NSView {
    var isEnabled = true
    var action: () -> Void = {}

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        action()
        return true
    }
}

struct DiffReviewInlineFeedbackCard: View {
    let item: DiffReviewInlineFeedback
    let file: DiffReviewFileSummary
    let isFocused: Bool
    let actions: DiffReviewInlineFeedbackActions
    let onSelect: (DiffReviewInlineFeedback) -> Void
    var onHoverChange: (Bool) -> Void = { _ in }
    var onEditorActiveChange: (Bool) -> Void = { _ in }
    var replyEditorState: Binding<DiffReviewInlineFeedbackReplyEditorState>?

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var localReplyEditor = DiffReviewInlineFeedbackReplyEditorState()

    var body: some View {
        VStack(alignment: .leading, spacing: scale.space[1]) {
            cardContent
                .background(
                    ReviewDraftCommentActionPressMarker(
                        identifier: "diff-review-inline-feedback-select-\(item.id)",
                        label: "Select inline feedback",
                        action: select
                    )
                )

            actionRow
        }
        .padding(scale.space[2])
        .frame(minHeight: DiffReviewInlineFeedbackDisplayPolicy.cardMinimumHeight, alignment: .top)
        .background(isFocused ? theme.color("accent-soft") : theme.color("bg-2"))
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .stroke(isFocused ? theme.color("accent") : theme.color("line"), lineWidth: isFocused ? 1 : 0.5)
        )
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-inline-feedback-\(item.id)",
                label: accessibilityLabel
            )
        )
        .background(focusedMarker)
        .onHover { hovering in
            onHoverChange(Self.reportsHover(isHovered: hovering, isFocused: isFocused))
        }
        .onChange(of: replyEditorBinding.wrappedValue.isReplying) { _, isReplying in
            onEditorActiveChange(isReplying)
        }
    }

    private var cardContent: some View {
        HStack(alignment: .top, spacing: scale.space[2]) {
            RoundedRectangle(cornerRadius: 2) // design-literal: 3pt status stripe
                .fill(statusColor)
                .frame(width: 3)
                .contentShape(Rectangle())
                .onTapGesture(perform: select)

            VStack(alignment: .leading, spacing: scale.space[1]) {
                HStack(spacing: scale.space[1]) {
                    Text(item.providerName)
                        .font(scale.caption.font(weight: .semibold))
                        .foregroundColor(statusColor)

                    if let author = item.author, !author.isEmpty {
                        Text(author)
                            .font(scale.caption.font(weight: .regular))
                            .foregroundColor(theme.color("fg-muted"))
                    }

                    if let line = item.anchor.line {
                        Text("line \(line)")
                            .font(scale.caption.font(weight: .regular))
                            .foregroundColor(theme.color("fg-faint"))
                    }
                }
                .lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture(perform: select)

                DiffReviewInlineFeedbackMarkdown.view(item.bodyPreview, noninteractiveTapAction: select)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)
        }
    }

    private func select() {
        DiffReviewInlineFeedbackCardInteraction.select(item, onSelect: onSelect)
    }

    static func reportsHover(isHovered: Bool, isFocused: Bool) -> Bool {
        isHovered
    }

    @ViewBuilder
    private var focusedMarker: some View {
        if isFocused {
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-inline-feedback-focused-\(item.id)",
                label: accessibilityLabel
            )
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        let availability = actions.availability(item, file)
        if replyEditorBinding.wrappedValue.isReplying {
            VStack(alignment: .leading, spacing: scale.space[1]) {
                PairedTextEditor(
                    text: replyEditorBinding.body,
                    font: .systemFont(ofSize: 11.5), // design-literal: AppKit text view font
                    textColor: NSColor(theme.color("fg")),
                    placeholder: "Reply",
                    codeBlockStyle: .standard(
                        theme: theme,
                        baseFont: .systemFont(ofSize: 11.5), // design-literal: AppKit text view font
                        baseColor: NSColor(theme.color("fg")),
                        monoSize: 11.5 // design-literal: AppKit text view font
                    )
                )
                    .frame(minHeight: 32, maxHeight: 96)
                    .padding(scale.space[2])
                    .background(theme.color("bg-1"))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    .overlay(alignment: .topLeading) {
                        if replyEditorBinding.wrappedValue.body.isEmpty {
                            Text("Reply")
                                .font(scale.meta.font)
                                .foregroundColor(theme.color("fg-muted"))
                                .padding(.horizontal, 11) // design-literal: lines the placeholder up with the AppKit text view inset
                                .padding(.vertical, 9) // design-literal: lines the placeholder up with the AppKit text view inset
                                .allowsHitTesting(false)
                        }
                    }
                    .accessibilityLabel("Reply")
                    .accessibilityIdentifier("diff-review-inline-feedback-reply-\(item.id)")

                HStack(spacing: scale.space[1]) {
                    Spacer(minLength: 0)
                    inlineActionButton(id: "reply-save", title: "Save") {
                        _ = replyEditorBinding.wrappedValue.save(item) { feedback, body in
                            actions.replyProvider(feedback, file, body)
                        }
                    }
                    inlineActionButton(id: "reply-cancel", title: "Cancel") {
                        replyEditorBinding.wrappedValue.cancel()
                    }
                }
            }
        } else if availability.canOpenProvider
            || availability.canCopyContext
            || availability.canSendToAgent
            || availability.canReplyProvider
            || availability.canResolveProvider
            || availability.canUnresolveProvider {
            ReviewActionRow(
                items: inlineActionItems(availability),
                hasTrailing: false,
                button: { item in
                    inlineActionButton(id: item.id, title: item.title, action: item.action)
                },
                trailing: { EmptyView() }
            )
        }
    }

    private func inlineActionItems(_ availability: DiffReviewInlineFeedbackActionAvailability) -> [ReviewActionItem] {
        var items: [ReviewActionItem] = []
        if availability.canOpenProvider {
            items.append(.init(id: "open", title: "Open") {
                DiffReviewInlineFeedbackCardInteraction.open(item) { feedback in
                    actions.openProvider(feedback, file)
                }
            })
        }
        if availability.canCopyContext {
            items.append(.init(id: "copy", title: "Copy") {
                DiffReviewInlineFeedbackCardInteraction.copy(item) { feedback in
                    actions.copyContext(feedback, file)
                }
            })
        }
        if availability.canSendToAgent {
            items.append(.init(id: "send", title: "Send") {
                DiffReviewInlineFeedbackCardInteraction.send(item) { feedback in
                    actions.sendToAgent(feedback, file)
                }
            })
        }
        if availability.canReplyProvider {
            items.append(.init(id: "reply", title: "Reply") {
                replyEditorBinding.wrappedValue.start()
            })
        }
        if availability.canResolveProvider {
            items.append(.init(id: "resolve", title: "Resolve") {
                actions.resolveProvider(item, file)
            })
        }
        if availability.canUnresolveProvider {
            items.append(.init(id: "unresolve", title: "Unresolve") {
                actions.unresolveProvider(item, file)
            })
        }
        return items
    }

    private func inlineActionButton(id: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(scale.caption.font(weight: .semibold))
                .fixedSize()
                .foregroundColor(theme.color("fg-muted"))
                .padding(.horizontal, scale.space[2])
                .frame(height: 22)
                .background(theme.color("bg-3"))
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityIdentifier("diff-review-inline-feedback-\(id)-\(item.id)")
        .accessibilityLabel(title)
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-inline-feedback-action-\(id)-\(item.id)",
                label: title
            )
        )
        .background(
            ReviewDraftCommentActionPressMarker(
                identifier: "diff-review-inline-feedback-action-\(id)-\(item.id)",
                label: title,
                action: action
            )
        )
    }

    private var replyEditorBinding: Binding<DiffReviewInlineFeedbackReplyEditorState> {
        replyEditorState ?? $localReplyEditor
    }

    private var accessibilityLabel: String {
        [
            item.providerName,
            item.author,
            item.anchor.line.map { "line \($0)" },
            DiffReviewInlineFeedbackMarkdown.plainText(item.bodyPreview),
        ]
        .compactMap { part in
            guard let part, !part.isEmpty else { return nil }
            return part
        }
        .joined(separator: ", ")
    }

    private var statusColor: Color {
        switch item.status {
        case .actionable, .pending:
            theme.color("accent")
        case .failed:
            theme.color("del")
        case .passed, .resolved:
            theme.color("add")
        case .cancelled, .unknown:
            theme.color("fg-muted")
        }
    }
}

enum DiffReviewInlineFeedbackCardInteraction {
    static func select(
        _ item: DiffReviewInlineFeedback,
        onSelect: (DiffReviewInlineFeedback) -> Void
    ) {
        onSelect(item)
    }

    static func open(
        _ item: DiffReviewInlineFeedback,
        action: (DiffReviewInlineFeedback) -> Void
    ) {
        action(item)
    }

    static func copy(
        _ item: DiffReviewInlineFeedback,
        action: (DiffReviewInlineFeedback) -> Void
    ) {
        action(item)
    }

    static func send(
        _ item: DiffReviewInlineFeedback,
        action: (DiffReviewInlineFeedback) -> Void
    ) {
        action(item)
    }

    static func reply(
        _ item: DiffReviewInlineFeedback,
        body: String,
        action: (DiffReviewInlineFeedback, String) -> Void
    ) {
        action(item, body)
    }
}

struct DiffReviewInlineFeedbackReplyEditorState: Equatable {
    var isReplying = false
    var body = ""

    mutating func start() {
        body = ""
        isReplying = true
    }

    mutating func cancel() {
        body = ""
        isReplying = false
    }

    @discardableResult
    mutating func save(
        _ item: DiffReviewInlineFeedback,
        action: (DiffReviewInlineFeedback, String) -> Void
    ) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        DiffReviewInlineFeedbackCardInteraction.reply(item, body: trimmed, action: action)
        body = ""
        isReplying = false
        return true
    }
}

struct DiffReviewInlineFeedbackMoreRow: View {
    let hiddenCount: Int

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        Text("+\(hiddenCount) more feedback")
            .font(scale.caption.font(weight: .medium))
            .foregroundColor(theme.color("fg-muted"))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, scale.space[2])
            .frame(height: 20)
            .background(theme.color("bg-2"))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
            .background(
                DiffReviewAccessibilityMarker(
                    identifier: "diff-review-inline-feedback-more",
                    label: "+\(hiddenCount) more feedback"
                )
            )
    }
}

enum DiffReviewFileSectionActions {
    static func openFileButtonTitle(for file: DiffReviewFileSectionModel) -> String? {
        file.openFile == nil ? nil : "Open File"
    }
}
