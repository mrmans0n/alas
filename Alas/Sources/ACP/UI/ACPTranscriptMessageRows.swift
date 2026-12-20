import SwiftUI

// MARK: - User bubble (right-aligned)

struct UserMessageRow: View {
    let text: String
    let attachments: [ACPMessage.Attachment]
    /// Read only through `attachments`; here because `Attachment.==` leaves
    /// out `symbol`, so SwiftUI would keep a chip's label and click target
    /// when a sent prompt's snapshots arrive.
    let symbolSnapshots: [ACPSymbolSnapshot?]
    let pastedSpans: [ACPPastedTextSpan]
    let contentMaxWidth: CGFloat
    let typography: ACPChatTypography
    let session: ACPSession
    let chipsAbsolutePaths: Bool
    /// Where symbol previews read files; nil when the row has no worktree.
    let worktreeRoot: URL?
    @Environment(\.theme) private var theme
    @Environment(\.acpUpstreamReferenceStore) private var upstreamReferences
    var body: some View {
        HStack {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 4) {
                let visibleAttachments = attachments.filter { !$0.isLocalReference }
                if !visibleAttachments.isEmpty {
                    let images = visibleAttachments.filter { ($0.mimeType?.hasPrefix("image/")) == true }
                    let others = visibleAttachments.filter { ($0.mimeType?.hasPrefix("image/")) != true }
                    if !images.isEmpty {
                        HStack(spacing: 6) {
                            // Key by index, not uri: content-addressed staging
                            // means the same image attached twice shares a uri,
                            // and duplicate ForEach ids collapse the row.
                            ForEach(Array(images.enumerated()), id: \.offset) { index, a in
                                if let url = URL(string: a.uri) {
                                    ACPImageThumbnail(
                                        fileURL: url,
                                        index: images.count > 1 ? index + 1 : nil
                                    )
                                }
                            }
                        }
                    }
                    if !others.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(others.enumerated()), id: \.offset) { _, a in
                                if let target = ACPSymbolReference.target(fromURI: a.uri) {
                                    ACPSymbolBadge(target: target, snapshot: a.symbol,
                                                   root: worktreeRoot, typography: typography)
                                } else {
                                    FileChip(
                                        path: a.name ?? a.uri,
                                        lines: nil,
                                        iconSystemName: ACPSessionReference.sessionId(fromURI: a.uri) != nil
                                            ? "bubble.left.and.bubble.right"
                                            : ACPAgentReference.target(fromURI: a.uri) != nil ? "person.2" : "at"
                                    )
                                }
                            }
                        }
                    }
                }
                if let upstreamReferences {
                    // Only typed text: references inside a paste, and the
                    // "#N" in its badge, are not summarized.
                    ACPUserReferenceSummary(
                        text: ACPPastedTextContents(text: text, spans: pastedSpans)?.typedText ?? text,
                        store: upstreamReferences
                    )
                }
                ACPUserMessageText(
                    text: text,
                    attachments: attachments,
                    pastedSpans: pastedSpans,
                    typography: typography,
                    commands: .session(session),
                    chipsAbsolutePaths: chipsAbsolutePaths,
                    symbolMentions: ACPTranscriptSymbolMentions(attachments: attachments, root: worktreeRoot)
                )
                .acpUserBubble()
            }
            .frame(maxWidth: contentMaxWidth * 0.75, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Reported changes

/// What the "Reported changes" control can do. Nil on a surface without it.
struct ACPReportedChangesActions {
    let roots: () -> ACPReportedPathRoots
    let openFile: (String) -> Void
    /// Nil where a Git diff tab cannot open: a checkout.
    let openDiff: ((String) -> Void)?
}

/// The control under a SwiftUI user row. A native row draws the same chip in
/// `ACPTranscriptCoreTextRowView` and opens the same popover body.
struct ACPReportedChangesButton: View {
    let presentation: ACPReportedChangesPresentation
    let actions: ACPReportedChangesActions
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Text(verbatim: presentation.title)
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-faint"))
                .lineLimit(1)
                .padding(.horizontal, scale.space[1])
                .padding(.vertical, ACPTranscriptCoreTextRowView.toolTargetVerticalPadding)
                .background(
                    theme.color("bg-2"),
                    in: RoundedRectangle(cornerRadius: scale.radius.small)
                )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ACPReportedChangesPopover(presentation: presentation, actions: actions)
        }
    }
}

/// Every string and target comes from the presentation and the resolver.
struct ACPReportedChangesPopover: View {
    let presentation: ACPReportedChangesPresentation
    let actions: ACPReportedChangesActions
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var rows: [ACPReportedPathRow] = []

    private var stateText: String? {
        switch presentation.state {
        case .reported: nil
        case .reportedEmpty, .missing: presentation.title
        case .unavailable(let reasonText): reasonText
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Reported changes")
                .font(scale.titleFont)
                .foregroundStyle(theme.color("fg"))
            ForEach([presentation.caveat, presentation.truncationNotice, stateText].compactMap { $0 }, id: \.self) { text in
                Text(verbatim: text)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-dim"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !rows.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(rows) { row in
                            pathRow(row)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(scale.space[3])
        .frame(width: 420, alignment: .leading)
        // By identity, so a report landing while the popover is open shows its paths.
        .task(id: presentation) {
            rows = ACPReportedPathResolver.rows(for: presentation.paths, roots: actions.roots())
        }
    }

    @ViewBuilder
    private func pathRow(_ row: ACPReportedPathRow) -> some View {
        switch row.target {
        case .file(let relativePath):
            HStack(spacing: 8) {
                Button { actions.openFile(relativePath) } label: {
                    pathText(row.display).foregroundStyle(theme.color("accent"))
                }
                .buttonStyle(.plain)
                .help(row.display)
                Spacer(minLength: 0)
                if let openDiff = actions.openDiff {
                    Button("Open Git diff") { openDiff(relativePath) }
                        .buttonStyle(.plain)
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("fg-faint"))
                        .fixedSize()
                        .help("Opens the file's current Git state, not this turn's change.")
                }
            }
        case .outside:
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    pathText(row.display)
                        .foregroundStyle(theme.color("fg-dim"))
                        .textSelection(.enabled)
                    Text("Outside this worktree")
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-faint"))
                }
                Spacer(minLength: 0)
                // The sanitized form: a raw control character must not reach a shell by paste.
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.display, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc").foregroundStyle(theme.color("fg-faint"))
                }
                .buttonStyle(.plain)
                .help("Copy path")
                .accessibilityLabel("Copy path")
            }
        }
    }

    private func pathText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(scale.meta.font(design: .monospaced))
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

struct ACPUserReferenceSummary: View {
    let text: String
    @ObservedObject var store: ACPUpstreamReferenceStore
    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            if let host = store.hostKind {
                let references = ACPUpstreamReferenceChip.summaryReferences(in: text, host: host, theme: theme)
                if !references.isEmpty {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(references, id: \.self) { reference in
                            ACPUserReferenceSummaryItem(reference: reference, store: store)
                        }
                    }
                }
            }
        }
    }
}

private struct ACPUserReferenceSummaryItem: View {
    let reference: CodeHostReference
    @ObservedObject var store: ACPUpstreamReferenceStore
    @State private var isHovering = false
    @State private var showsCard = false
    @Environment(\.openURL) private var openURL
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        let model = ACPUpstreamReferenceCardModel.make(
            reference: reference, entry: store.entry(for: reference), now: Date()
        )
        Button {
            if let url = store.url(for: reference) { openURL(url) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: model.kind == .issue ? "smallcircle.filled.circle" : "arrow.triangle.pull")
                    .foregroundStyle(Color(nsColor: ACPUpstreamReferenceChipStyle.tint(for: model.kind)))
                Text(reference.spelling)
                    .font(scale.meta.font(weight: .semibold, design: .monospaced))
                if let title = model.title {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let badge = model.badge {
                    Text(badge.label)
                        .foregroundStyle(Color(nsColor: badge.color))
                }
            }
            .font(scale.metaFont)
            .foregroundStyle(theme.color("fg-muted"))
            .padding(.horizontal, scale.space[2])
            .padding(.vertical, scale.space[1])
            .background(theme.color("bg-2").opacity(0.8), in: RoundedRectangle(cornerRadius: scale.radius.medium))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.url(for: reference) == nil)
        .onAppear { store.ensureLoaded(reference) }
        .acpTrackingHover { isHovering = $0 }
        .onDisappear {
            isHovering = false
            showsCard = false
        }
        .task(id: isHovering) {
            guard isHovering else {
                showsCard = false
                return
            }
            try? await Task.sleep(for: .seconds(ACPImageChipHoverController.hoverDelay))
            if !Task.isCancelled { showsCard = true }
        }
        .popover(isPresented: $showsCard, arrowEdge: .bottom) {
            ACPUpstreamReferenceHoverCard(reference: reference, store: store)
        }
    }
}

/// The accent bubble that wraps a user's prompt. Shared with the mirrored
/// peer transcript so a forwarded prompt reads exactly like a local one.
struct ACPUserBubbleChrome: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            cornerRadii: .init(
                topLeading: scale.radius.medium, bottomLeading: scale.radius.medium,
                bottomTrailing: scale.radius.small, topTrailing: scale.radius.medium
            )
        )
    }

    func body(content: Content) -> some View {
        ACPHuggingWidthLayout {
            chrome(content)
        }
    }

    private func chrome(_ content: Content) -> some View {
        content
            .padding(.vertical, scale.space[2])
            .padding(.horizontal, scale.space[3])
            .background(
                LinearGradient(
                    colors: [
                        theme.color("accent").opacity(0.32),
                        theme.color("accent").opacity(0.20)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .clipShape(shape)
            .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
    }
}

/// Sizes its child to the child's ideal width, capped by the proposal.
/// Markdown paragraphs and the inline text view fill whatever width they
/// are offered, so without this a short prompt's bubble stretched to its
/// cap instead of hugging the text, as the native row's bubble does.
struct ACPHuggingWidthLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(childProposal(proposal, child: child))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }

    private func childProposal(_ proposal: ProposedViewSize, child: LayoutSubview) -> ProposedViewSize {
        guard let width = proposal.width else { return proposal }
        let ideal = child.sizeThatFits(ProposedViewSize(width: nil, height: proposal.height)).width
        return ProposedViewSize(width: min(width, ceil(ideal)), height: proposal.height)
    }
}

extension View {
    func acpUserBubble() -> some View {
        modifier(ACPUserBubbleChrome())
    }
}

// MARK: - Delegated prompt (incoming bubble)

/// A prompt Alas delivered on another session's behalf: a child's report to
/// its parent, or a parent's (or mission's) prompt to a child. Nobody typed
/// it here, so it renders as an incoming bubble (the user bubble mirrored to
/// the left, in neutral slate) with the sender captioned above it. Long
/// prompts fold to a few lines until expanded.
struct DelegatedPromptRow: View {
    let text: String
    let label: String
    let isFromChild: Bool
    let contentMaxWidth: CGFloat
    let typography: ACPChatTypography
    /// Local like `ACPThoughtView.expanded`: a rebuilt row folds again.
    @State private var isExpanded = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    nonisolated static let foldLineThreshold = 12
    nonisolated static let foldCharacterThreshold = 900
    private static let foldedVisibleLines: CGFloat = 8

    /// The raw line count when `text` is long enough to fold, else nil.
    /// Decided from the text alone: measuring the rendered height would
    /// write state from a geometry callback, which live-locks the transcript.
    nonisolated static func foldedLineCount(for text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lineCount = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        guard lineCount > foldLineThreshold || trimmed.count > foldCharacterThreshold else { return nil }
        return lineCount
    }

    var body: some View {
        let foldedLineCount = Self.foldedLineCount(for: text)
        let isFolded = foldedLineCount != nil && !isExpanded
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: isFromChild ? "arrow.turn.down.left" : "arrow.turn.down.right")
                        .font(scale.metaFont)
                    Text(label)
                        .font(scale.meta.font(weight: .medium))
                }
                .foregroundStyle(theme.color("fg-faint"))
                .padding(.leading, scale.space[1])
                VStack(alignment: .leading, spacing: 6) {
                    ACPMarkdownText(raw: text, typography: typography.flatteningHeadings())
                        .frame(maxHeight: isFolded ? foldedHeight : nil, alignment: .top)
                        .clipped()
                        .contentShape(Rectangle())
                        .mask(foldMask(isFolded: isFolded))
                        // Clipping only hides pixels: the hidden lines' links
                        // and Copy buttons would stay clickable and focusable.
                        // Folded, nothing in here takes input; the toggle below
                        // is the way in. The text itself stays readable to
                        // VoiceOver, like a line-limited `Text`.
                        .allowsHitTesting(!isFolded)
                        .disabled(isFolded)
                    if let foldedLineCount {
                        foldToggle(lineCount: foldedLineCount)
                    }
                }
                .padding(.vertical, scale.space[2])
                .padding(.horizontal, scale.space[3])
                .background(
                    LinearGradient(
                        colors: [theme.color("bg-3"), theme.color("bg-2")],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                .clipShape(bubbleShape)
                .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
            }
            .frame(maxWidth: contentMaxWidth * 0.84, alignment: .leading)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The user bubble's shape mirrored: the tail corner is bottom-leading.
    private var bubbleShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            cornerRadii: .init(
                topLeading: scale.radius.medium, bottomLeading: scale.radius.small,
                bottomTrailing: scale.radius.medium, topTrailing: scale.radius.medium
            )
        )
    }

    private var foldedHeight: CGFloat {
        // Each line is followed by the transcript's line spacing, so the fold
        // ends between two lines instead of through one.
        let font = typography.appKitFont(size: typography.paragraphSize)
        let lineHeight = font.ascender - font.descender + font.leading
        return ceil((lineHeight + scale.transcriptLineSpacing) * Self.foldedVisibleLines)
    }

    /// Fades the last lines of a folded prompt; fully opaque otherwise.
    private func foldMask(isFolded: Bool) -> LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .black, location: isFolded ? 0.6 : 1),
                .init(color: isFolded ? .clear : .black, location: 1)
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    private func foldToggle(lineCount: Int) -> some View {
        Button { isExpanded.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(scale.glyphFont)
                Text(isExpanded ? "Collapse" : "Show full prompt · \(lineCount) line\(lineCount == 1 ? "" : "s")")
            }
            .font(scale.metaFont)
            .foregroundStyle(theme.color("fg-dim"))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Agent prose (markdown-rendered, full-width)

struct AgentMessageRow: View {
    let messageId: String
    let transcript: ACPTranscript
    @ObservedObject var buffer: StreamingText
    let typography: ACPChatTypography
    var body: some View {
        ACPMarkdownText(
            raw: buffer.value,
            cache: ACPTranscriptRenderCaches.of(transcript).cache(forMessage: messageId),
            knownAppendedSuffix: buffer.lastAppendedSuffix,
            updateRevision: buffer.revision,
            updateSourceID: ObjectIdentifier(buffer),
            typography: typography
        )
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Codex `commentary`-phase prose: the narration the model writes before and
/// between tool calls, as opposed to its final answer. It is ordinary
/// user-facing markdown, so it renders exactly like `AgentMessageRow` — the
/// left bar and "Working…" label only mark it as narration, mirroring the
/// affordance `ACPThoughtView` uses for reasoning.
struct ACPCommentaryRow: View {
    let messageId: String
    let transcript: ACPTranscript
    @ObservedObject var buffer: StreamingText
    let typography: ACPChatTypography
    /// Whether the agent is still writing this narration — see
    /// `ACPThoughtView.isLive`.
    var isLive: Bool = false
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Rectangle()
                .fill(theme.color("bg-4"))
                .frame(width: 1.5)
                .acpNarrationShimmer(isActive: isLive, axis: .vertical)
                .padding(.vertical, scale.space[0])
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Image(systemName: "hammer")
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("fg-faint"))
                    Text("Working…")
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("fg-dim"))
                }
                .acpNarrationShimmer(isActive: isLive)
                AgentMessageRow(
                    messageId: messageId,
                    transcript: transcript,
                    buffer: buffer,
                    typography: typography
                )
                .acpInsetsProse(by: ACPTranscriptCoreTextRowView.laneBarWidth + ACPTranscriptCoreTextRowView.laneSpacing)
            }
        }
    }
}
