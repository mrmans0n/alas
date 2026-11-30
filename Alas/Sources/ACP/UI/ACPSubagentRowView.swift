import SwiftUI

/// Per-row-INSTANCE identity for the child transcript's `ForEach`.
///
/// Unlike `ACPMessage.stableIdentityKey` (content-addressed — the same
/// `messageId` always maps to the same key, which is exactly what replay
/// reconciliation needs to locate a row to update), this always distinguishes
/// two separate rows even when they share a `messageId`, since a child's
/// replay reconciliation deliberately keeps two turns that reuse an id as
/// two rows (see `applyReplayedUserChunk`). Built from each case's own
/// per-instance id (or `toolCallId`, the one case without a UUID), which
/// `resetTextRow`/in-place merges preserve across replay reconciliation, and
/// which a genuinely new row (append or `insertRecovered`) always mints
/// fresh — so it stays both unique per row and stable across the array
/// shifts a mid-transcript insertion causes.
private extension ACPMessage {
    var rowViewIdentity: AnyHashable {
        switch self {
        case .user(let id, _, _, _, _, _): id
        case .agent(let id, _, _): id
        case .thought(let id, _, _): id
        case .fileEdit(let id, _): id
        case .visualAid(let visual): visual.id
        case .artifact(let reference): reference.id
        case .questionAnswer(let answer): answer.id
        case .outcomeCard(let card): card.id
        case .plan(let id, _), .planDocument(let id, _): id
        case .systemNotice(let id, _), .failureIncident(let id, _): id
        case .toolCall(let toolCall): toolCall.toolCallId
        }
    }
}

/// A native subagent in the parent transcript: one collapsible row showing
/// the child's name, task and live state, expanding to its transcript
/// inline.
///
/// The child transcript is rendered nested rather than tiled as sibling
/// rows (the way an expanded tool-call bundle is). A bundle's members are
/// the parent's own messages, so the scroller needs real per-message rows
/// for them; a child session's messages are not parent rows at all, and
/// giving them transcript indices would corrupt every anchor, fork
/// boundary and window calculation that maps an index to a parent message.
struct ACPSubagentRowView: View {
    @Environment(\.designScale) private var scale
    let descriptor: ACPSubagentRowDescriptor
    /// The live child transcript. Nil while the run has not been restored
    /// (a mirror snapshot, or a row from a session whose child rows were
    /// pruned) — the header still renders from the persisted descriptor.
    @ObservedObject var run: ACPSubagentRun
    let typography: ACPChatTypography
    let trustedImageRoot: URL?
    /// Where symbol previews read files; nil where symbol paths are not relative to it.
    let symbolPreviewRoot: URL?
    var onCancel: (() -> Void)?
    /// Opens a link from the child transcript against the child's directory.
    var onOpenLink: ((URL) -> Bool)?
    /// The worktree the child's directory is shown relative to.
    var worktreeRoot: String?
    /// Resolves delegation links and names the other side; nil hides both.
    var delegation: ACPSubagentDelegationContext?
    /// The scroller's expansion flag for this row, so navigation can open
    /// it. Without `onExpandedChange` the row keeps its own state.
    var isExpanded: Bool = false
    var onExpandedChange: ((Bool) -> Void)?

    @State private var localExpanded = false
    @Environment(\.theme) private var theme

    private var state: ACPSubagentState { run.state }

    private var expanded: Bool { onExpandedChange == nil ? localExpanded : isExpanded }

    private func toggleExpanded() {
        if let onExpandedChange {
            onExpandedChange(!isExpanded)
        } else {
            localExpanded.toggle()
        }
    }

    private var observationCaption: String? {
        ACPSubagentRowPolicy.observationCaption(
            config: delegation.flatMap { context in
                ACPSubagentConfigSummary.make(
                    agentId: context.rootAgentId,
                    configOptions: run.configOptions,
                    isConfirmed: run.isConfigConfirmed)
            },
            cwd: run.cwd,
            worktreeRoot: worktreeRoot,
            directoriesConfirmed: run.areDirectoriesConfirmed)
    }

    /// Caption and navigation for a child row that carried a delegation
    /// message. Read from the observed run, so a link joined later shows up.
    private func delegationBadge(for message: ACPMessage) -> ACPSubagentDelegationBadge? {
        guard let delegation else { return nil }
        let messageId: String?
        switch message {
        case .user(_, let id, _, _, _, _), .agent(_, let id, _):
            messageId = id
        default:
            return nil
        }
        guard let messageId, let link = run.delegationLinks.first(where: { $0.messageId == messageId }) else {
            return nil
        }
        let viewing = descriptor.subagentSessionId
        let childNames = delegation.childNames()
        let caption = ACPSubagentRowPolicy.delegationCaption(
            link: link, viewingSessionId: viewing, childNames: childNames)
        let action = delegation.onReveal.flatMap { reveal in
            ACPSubagentRowPolicy.delegationAction(
                link: link, viewingSessionId: viewing,
                parentToolCallIds: delegation.renderedParentToolCallIds(link),
                childNames: childNames
            ).map { action in (action.label, { reveal(action.target) }) }
        }
        return ACPSubagentDelegationBadge(caption: caption, action: action)
    }

    var body: some View {
        ACPToolCallGroupLane {
            VStack(alignment: .leading, spacing: scale.space[2]) {
                header
                if let lastError = run.lastError, state == .failed {
                    // Often the only explanation a failed child leaves
                    // behind, especially one that produced no output of
                    // its own — dropping it would make the failure
                    // permanently unexplained.
                    Text(lastError)
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-faint"))
                        .lineLimit(3)
                        .padding(.leading, scale.space[4])
                }
                if expanded {
                    childTranscript
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: scale.space[0]) {
            headerLine
            if let observationCaption {
                Text(observationCaption)
                    .font(scale.caption.font(weight: .regular))
                    .foregroundStyle(theme.color("fg-faint"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, scale.space[4])
            }
        }
    }

    private var headerLine: some View {
        HStack(spacing: scale.space[2]) {
            Button {
                toggleExpanded()
            } label: {
                HStack(spacing: scale.space[2]) {
                    Image(systemName: "person.2")
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-faint"))
                    Text(run.displayName)
                        .font(scale.meta.font(weight: .semibold))
                        .foregroundStyle(theme.color("fg-muted"))
                    Text(ACPSubagentRowPolicy.stateLabel(for: state))
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-faint"))
                    if let summary = ACPSubagentRowPolicy.summary(
                        task: run.task,
                        messageCount: run.messages.count
                    ) {
                        Text(summary)
                            .font(scale.metaFont)
                            .foregroundStyle(theme.color("fg-faint"))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if ACPSubagentRowPolicy.showsSpinner(state: state) {
                        Spinner(lineWidth: 1.5, duration: 0.7).frame(width: 11, height: 11)
                    }
                    Image(systemName: "chevron.down")
                        .font(scale.glyphFont)
                        .foregroundStyle(theme.color("fg-faint"))
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ACPSubagentRowPolicy.disclosureLabel(
                expanded: expanded,
                messageCount: run.messages.count))
            Spacer(minLength: 6)
            if let onCancel, ACPSubagentRowPolicy.showsCancel(
                state: state,
                capabilities: run.capabilities
            ) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .font(scale.captionFont)
                    .foregroundStyle(theme.color("fg-faint"))
                    .accessibilityLabel("Cancel subagent")
            }
        }
    }

    private var childTranscript: some View {
        childTranscriptContent
            .environment(\.openURL, OpenURLAction { url in
                onOpenLink?(url) == true ? .handled : .systemAction
            })
    }

    @ViewBuilder
    private var childTranscriptContent: some View {
        if run.messages.isEmpty {
            Text(state.isTerminal ? "No output." : "Waiting for output…")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-faint"))
        } else {
            VStack(alignment: .leading, spacing: scale.space[2]) {
                // Keyed by each row's own per-instance identity, not its
                // array offset — replay recovery can insert a missing row
                // in the middle of an already-expanded transcript, shifting
                // every later message's offset by one. Keying by offset
                // would let SwiftUI reuse each shifted row's view identity
                // (and therefore its local state, like an
                // `ACPToolCallCard`'s `expanded` flag) for what is now a
                // DIFFERENT message. NOT `stableIdentityKey`: two child
                // turns can legitimately reuse the same `messageId` (see
                // `applyReplayedUserChunk`), which would give both rows the
                // same key and reintroduce the identity collision this
                // fix exists to prevent.
                // A child has no `streamingState`; its run state is the
                // equivalent gate, and the trailing narration is live for
                // as long as the child is still working.
                let liveIndex = run.isRunning
                    ? ACPNarrationLiveness.liveIndex(
                        messages: run.messages,
                        isStreaming: true,
                        lastContentTouchIndex: run.lastContentTouchIndex)
                    : nil
                let currentTurnUserIndex = run.messages.lastIndex {
                    if case .user = $0 { return true }
                    return false
                } ?? -1
                ForEach(Array(run.messages.enumerated()), id: \.element.rowViewIdentity) { index, message in
                    ACPSubagentMessageRow(
                        stableId: "\(descriptor.subagentSessionId)#\(message.stableId)",
                        message: message,
                        typography: typography,
                        trustedImageRoot: trustedImageRoot,
                        symbolPreviewRoot: symbolPreviewRoot,
                        isLiveNarration: index == liveIndex,
                        isTurnActive: run.isRunning && index > currentTurnUserIndex,
                        delegation: delegationBadge(for: message))
                }
            }
            .padding(.leading, scale.space[0])
        }
    }
}

/// One row of a child transcript. Reuses the parent's row views so a
/// child's tool calls, thoughts and prose are rendered by exactly the same
/// code, minus the affordances that only make sense on a parent message
/// (fork, quote, checkpoint restore, timestamps gutter).
private struct ACPSubagentMessageRow: View {
    @Environment(\.designScale) private var scale
    let stableId: String
    let message: ACPMessage
    let typography: ACPChatTypography
    let trustedImageRoot: URL?
    let symbolPreviewRoot: URL?
    let isLiveNarration: Bool
    let isTurnActive: Bool
    var delegation: ACPSubagentDelegationBadge?

    var body: some View {
        if let delegation {
            VStack(alignment: .leading, spacing: scale.space[1]) {
                ACPSubagentDelegationBadgeView(badge: delegation)
                content
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch message {
        case .agent(_, _, let buffer):
            ACPSubagentTextRow(buffer: buffer, typography: typography, isLive: isLiveNarration)
        case .thought(_, _, let buffer):
            ACPThoughtView(buffer: buffer, isLive: isLiveNarration)
        case .user(_, _, let text, let attachments, _, _):
            ACPSubagentPromptRow(text: text, attachments: attachments, typography: typography, root: symbolPreviewRoot)
        case .toolCall(let toolCall):
            ACPToolCallCard(toolCall: toolCall, trustedImageRoot: trustedImageRoot)
        case .fileEdit(_, let edit):
            ACPFileEditCard(edit: edit, onOpenDiff: nil)
        case .plan(_, let items):
            ACPPlanChecklist(items: items, isTurnActive: isTurnActive)
        case .planDocument(_, let document):
            // Never a checklist. The child's file is not opened from here.
            if let display = document.display {
                ACPPlanDocumentCard(display: display, typography: typography)
            }
        case .systemNotice(_, let text):
            ACPSystemNoticeView(text: text)
        case .failureIncident(_, let incident):
            // A child's turn is not this surface's to retry.
            ACPFailureIncidentCard(incident: incident, actions: .readOnly)
        case .questionAnswer(let answer):
            ACPQuestionAnswerCard(answer: answer)
        case .outcomeCard(let outcome):
            ACPSystemNoticeView(text: outcome.text)
        case .visualAid(let visual):
            Label(visual.title, systemImage: "rectangle.on.rectangle")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .artifact(let reference):
            Label(reference.title, systemImage: "doc.richtext")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

/// What a subagent row needs from the parent session to caption and
/// navigate delegation links. Closures, so they read the session when the
/// row renders rather than when the parent row was built.
struct ACPSubagentDelegationContext {
    /// Children run in the root's adapter, so its id decodes their config.
    let rootAgentId: String
    /// Every known child's display name, keyed by child session id. A link
    /// participant not in it is the root.
    let childNames: () -> [String: String]
    /// The link's candidate sending tool calls present in the parent transcript.
    let renderedParentToolCallIds: (ACPDelegationLink) -> Set<String>
    /// Scrolls the parent transcript to a target; nil hides the button.
    let onReveal: ((ACPDelegationNavigationTarget) -> Void)?
}

struct ACPSubagentDelegationBadge {
    /// Nil shows the action alone.
    var caption: String?
    /// Nil when nothing outside this row answers to the message.
    let action: (label: String, perform: () -> Void)?
}

struct ACPSubagentDelegationBadgeView: View {
    @Environment(\.designScale) private var scale
    let badge: ACPSubagentDelegationBadge
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "arrow.left.arrow.right")
                .font(scale.glyphFont)
            if let caption = badge.caption {
                Text(caption)
                    .font(scale.captionFont)
            }
            if let action = badge.action {
                Button(action.label, action: action.perform)
                    .buttonStyle(.plain)
                    .font(scale.caption.font(weight: .regular))
                    .underline()
            }
        }
        .foregroundStyle(theme.color("fg-faint"))
    }
}

/// The prompt handed to a child. Compact by design — no bubble, no
/// gutter — but it must still show what the child was given: an
/// attachment-only prompt is a real shape (a screenshot with no words),
/// and it would otherwise render as an empty row.
private struct ACPSubagentPromptRow: View {
    @Environment(\.designScale) private var scale
    let text: String
    let attachments: [ACPMessage.Attachment]
    let typography: ACPChatTypography
    let root: URL?
    @Environment(\.theme) private var theme

    private var visibleAttachments: [ACPMessage.Attachment] {
        attachments.filter { !$0.isLocalReference }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scale.space[1]) {
            let images = visibleAttachments.filter { ($0.mimeType?.hasPrefix("image/")) == true }
            let others = visibleAttachments.filter { ($0.mimeType?.hasPrefix("image/")) != true }
            if !images.isEmpty {
                HStack(spacing: scale.space[2]) {
                    // Keyed by index, not uri: the same image attached
                    // twice shares a uri and duplicate ids collapse the row.
                    ForEach(Array(images.enumerated()), id: \.offset) { index, attachment in
                        if let url = URL(string: attachment.uri) {
                            ACPImageThumbnail(
                                fileURL: url,
                                index: images.count > 1 ? index + 1 : nil)
                        }
                    }
                }
            }
            if !others.isEmpty {
                HStack(spacing: scale.space[1]) {
                    ForEach(Array(others.enumerated()), id: \.offset) { _, attachment in
                        if let target = ACPSymbolReference.target(fromURI: attachment.uri) {
                            ACPSymbolBadge(target: target, snapshot: attachment.symbol, root: root, typography: typography)
                        } else {
                            FileChip(
                                path: attachment.name ?? attachment.uri,
                                lines: nil,
                                iconSystemName: "at")
                        }
                    }
                }
            }
            if !text.isEmpty {
                Text(text)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-faint"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A child's prose. Rendered without the parent's markdown block cache:
/// the cache is keyed per parent message and a child row has no entry of
/// its own, so it renders straight from the buffer.
/// Not `private`: measured directly by `ACPNarrationShimmerTests`, same
/// reasoning as `ACPToolCallGroupHeaderRow`/`ACPToolCallGroupLane`.
struct ACPSubagentTextRow: View {
    @Environment(\.designScale) private var scale
    @ObservedObject var buffer: StreamingText
    let typography: ACPChatTypography
    /// Whether this is the row the child is currently writing into —
    /// meaningful only for `.commentary` (see below), passed through
    /// regardless since the buffer's own phase is what decides.
    var isLive: Bool = false
    @Environment(\.theme) private var theme

    var body: some View {
        if buffer.phase == .commentary {
            // Mirrors the parent transcript's `ACPCommentaryRow` — same
            // "Working…" affordance and shimmer, minus the gutter (fork,
            // quote, checkpoint) that only makes sense on a parent message.
            HStack(alignment: .top, spacing: scale.space[3]) {
                Rectangle()
                    .fill(theme.color("bg-4"))
                    .frame(width: 1.5)
                    .acpNarrationShimmer(isActive: isLive, axis: .vertical)
                    .padding(.vertical, scale.space[0])
                VStack(alignment: .leading, spacing: scale.space[2]) {
                    HStack(spacing: scale.space[2]) {
                        Image(systemName: "hammer")
                            .font(scale.metaFont)
                            .foregroundStyle(theme.color("fg-faint"))
                        Text("Working…")
                            .font(scale.metaFont)
                            .foregroundStyle(theme.color("fg-faint"))
                    }
                    .acpNarrationShimmer(isActive: isLive)
                    ACPMarkdownText(raw: buffer.value, typography: typography)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            ACPMarkdownText(raw: buffer.value, typography: typography)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
