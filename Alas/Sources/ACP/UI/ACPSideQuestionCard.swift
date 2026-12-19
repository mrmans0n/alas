import AppKit
import SwiftUI

/// Sends a question from the card. Returns whether it was accepted;
/// `completion` reports whether an accepted question was delivered.
typealias ACPSideQuestionAsk = (
    _ text: String,
    _ completion: @escaping @MainActor (Bool) -> Void
) -> Bool

/// Answers the side agent's input requests: forms, Cursor plan approvals,
/// and URL elicitations, as the main transcript does.
struct ACPSideQuestionInputActions {
    let onUserInput: (UUID, ACPUserInputAction) -> Void
    let onPlan: (JSONRPCID, ACPCursorPlanResponse) -> Void
    let onOpenURL: (UUID) async -> Bool
    let onDismissURLWait: (String) -> Void
}

/// Floating card above the composer that shows a `/btw` side question and
/// its answer. The answer comes from a hidden, read-only fork and never
/// enters the parent's transcript.
struct ACPSideQuestionCard: View {
    let entry: ACPSideQuestion
    /// Nil until the side session exists.
    let side: ACPSession?
    /// Whether the agent's read-only mode holds; see `ACPSideQuestionSupportPolicy`.
    let enforcesReadOnly: Bool
    /// Looked up when a permission request shows, so a reconnect's new
    /// runner answers it rather than the stopped one.
    let policy: () -> ACPPermissionPolicy?
    let typography: ACPChatTypography
    /// The parent's worktree path, so approval diffs show relative paths.
    var worktreeRoot: String? = nil
    let onAsk: ACPSideQuestionAsk
    let onDismiss: () -> Void
    let onInsert: (String) -> Void
    let onKeep: () -> Void
    /// Retries or drops a follow-up whose send failed in the side queue.
    let onRetryQueued: (UUID) -> Void
    let onRemoveQueued: (UUID) -> Void
    let onCancelTurn: () -> Void
    let inputActions: ACPSideQuestionInputActions

    var body: some View {
        if let side {
            SessionCard(
                entry: entry,
                side: side,
                transcript: side.transcript,
                policy: policy,
                typography: typography,
                onAsk: onAsk,
                onDismiss: onDismiss,
                onInsert: onInsert,
                onKeep: onKeep,
                onRetryQueued: onRetryQueued,
                onRemoveQueued: onRemoveQueued,
                onCancelTurn: onCancelTurn,
                inputActions: inputActions,
                enforcesReadOnly: enforcesReadOnly,
                worktreeRoot: worktreeRoot
            )
        } else {
            ACPSideQuestionCardChrome(
                question: entry.question,
                phase: ACPSideQuestionPhase.resolve(
                    question: entry.question,
                    creationError: entry.error,
                    hasSession: false,
                    sessionError: nil,
                    isTurnActive: false,
                    hasPrompt: false,
                    hasOutput: false
                ),
                modelName: nil,
                enforcesReadOnly: enforcesReadOnly,
                needsAttention: false,
                hasPendingInput: false,
                answer: nil,
                hasContent: false,
                // Retry after a failure; not while the question is starting.
                canAsk: entry.question.isEmpty || entry.error != nil,
                blocked: ACPSideQuestionBlockedSummary([]),
                onAsk: onAsk,
                onDismiss: onDismiss,
                onInsert: onInsert,
                onKeep: nil
            ) { EmptyView() } prompt: { EmptyView() }
        }
    }

    private struct SessionCard: View {
        @Environment(\.designScale) private var scale
        let entry: ACPSideQuestion
        @ObservedObject var side: ACPSession
        @ObservedObject var transcript: ACPTranscript
        let policy: () -> ACPPermissionPolicy?
        let typography: ACPChatTypography
        let onAsk: ACPSideQuestionAsk
        let onDismiss: () -> Void
        let onInsert: (String) -> Void
        let onKeep: () -> Void
        let onRetryQueued: (UUID) -> Void
        let onRemoveQueued: (UUID) -> Void
        let onCancelTurn: () -> Void
        let inputActions: ACPSideQuestionInputActions
        let enforcesReadOnly: Bool
        let worktreeRoot: String?

        @Environment(\.theme) private var theme
        @State private var expandedActivityIDs: Set<String> = []

        private var activityRows: [ACPTranscriptRenderRow] {
            let rows = latestTurn.indices.compactMap { index -> ACPTranscriptVisibleRow? in
                let message = transcript.messages[index]
                switch message {
                case .user, .agent, .toolCall:
                    return ACPTranscriptVisibleRow(index: index, stableId: message.stableId)
                default:
                    return nil
                }
            }
            return ACPToolCallGrouping.fold(
                rows: rows,
                messages: transcript.messages,
                options: .init(enabled: true, isTurnActive: transcript.streamingState != .idle),
                // This card shows no visuals, so every visual_show chip stays and folds as before.
                hiddenToolCallIds: [],
                isExpanded: { expandedActivityIDs.contains($0.id) }
            )
        }

        /// Messages after the ones inherited from the parent.
        private var ownMessages: ArraySlice<ACPMessage> {
            transcript.messages.dropFirst(side.forkRecord?.inheritedMessageCount ?? 0)
        }

        private var latestTurn: ArraySlice<ACPMessage> {
            let own = ownMessages
            guard let lastPrompt = own.lastIndex(where: { if case .user = $0 { true } else { false } }) else {
                return own
            }
            return own[lastPrompt...]
        }

        private var earlierQuestions: [String] {
            let own = ownMessages
            let latestStart = latestTurn.startIndex
            return own[own.startIndex..<latestStart].compactMap {
                if case .user(_, _, let text, _, _, _) = $0 { text } else { nil }
            }
        }

        /// Calls the gate blocked since the latest question.
        private var latestBlocked: [ACPBlockedToolCall] {
            side.readOnlyBlockedTools.filter { $0.messageIndex > latestTurn.startIndex }
        }

        /// The agent waits on input the card has no view for; offer to end the turn.
        private var showsAwaitingInputNotice: Bool {
            transcript.streamingState == .awaitingInput && transcript.pendingPermission == nil
                && transcript.pendingPlan == nil && transcript.pendingUserInputs.isEmpty
                && transcript.urlElicitationWaits.isEmpty
        }

        private func hasPendingInput(hooksReviewShowing: Bool) -> Bool {
            transcript.pendingPermission != nil || transcript.pendingPlan != nil
                || !transcript.pendingUserInputs.isEmpty || !transcript.urlElicitationWaits.isEmpty
                || showsAwaitingInputNotice
                || hooksReviewShowing
        }

        private var awaitingInputNotice: some View {
            VStack(alignment: .leading, spacing: scale.space[1]) {
                Text("The side agent is waiting for input the card can't show.")
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-muted"))
                Button("Cancel turn", action: onCancelTurn).controlSize(.small)
            }
        }

        private var failureReason: String? {
            if case .failed(let reason) = side.agentState { reason } else { nil }
        }

        private var latestAnswer: String {
            latestTurn.compactMap { if case .agent(_, _, let buffer) = $0 { buffer.value } else { nil } }
                .joined(separator: "\n\n")
        }

        private var latestHasOutput: Bool {
            !latestBlocked.isEmpty || latestTurn.dropFirst().contains {
                if case .user = $0 { false } else { true }
            }
        }

        var body: some View {
            // The review counts only while its card shows; its first check runs hidden.
            if let review = side.codexHooksReview {
                CodexHooksReviewPresence(coordinator: review) { card(hooksReviewShowing: $0) }
            } else {
                card(hooksReviewShowing: false)
            }
        }

        private func card(hooksReviewShowing: Bool) -> some View {
            let phase = ACPSideQuestionPhase.resolve(
                question: entry.question,
                creationError: entry.error,
                hasSession: true,
                sessionError: side.lastError ?? failureReason,
                isTurnActive: transcript.streamingState != .idle,
                hasPrompt: latestTurn.first.map { if case .user = $0 { true } else { false } } ?? false,
                hasOutput: latestHasOutput
            )
            return ACPSideQuestionCardChrome(
                question: entry.question,
                phase: phase,
                modelName: side.currentModelDisplayName,
                enforcesReadOnly: enforcesReadOnly,
                needsAttention: transcript.pendingPermission != nil || transcript.pendingPlan != nil
                    || transcript.hasBlockingUserInput || hooksReviewShowing,
                hasPendingInput: hasPendingInput(hooksReviewShowing: hooksReviewShowing),
                answer: latestAnswer.isEmpty ? nil : latestAnswer,
                hasContent: !ownMessages.isEmpty || !side.readOnlyBlockedTools.isEmpty || !side.queue.isEmpty || hooksReviewShowing,
                // A follow-up before the first question is sent would run first.
                canAsk: entry.isSubmitted,
                blocked: ACPSideQuestionBlockedSummary(latestBlocked),
                onAsk: onAsk,
                onDismiss: onDismiss,
                onInsert: onInsert,
                // Offered once the question was sent; see `promoteSideQuestion`.
                onKeep: entry.isSubmitted ? onKeep : nil
            ) {
                VStack(alignment: .leading, spacing: scale.space[2]) {
                    // The first question is the header; later ones collapse
                    // to a line each, and only the latest turn is expanded.
                    ForEach(Array(earlierQuestions.dropFirst().enumerated()), id: \.offset) { _, question in
                        followUpLine(question)
                    }
                    ForEach(activityRows) { activityRow in
                        switch activityRow {
                        case .message(let visible):
                            row(transcript.messages[visible.index], isFirstOfTurn: visible.index == latestTurn.startIndex)
                        case .toolCallGroup(let group), .toolCallGroupHeader(let group):
                            activityHeader(group)
                        case .toolCallGroupMember(let visible, _):
                            ACPToolCallGroupMemberRow {
                                row(transcript.messages[visible.index], isFirstOfTurn: false)
                            }
                        }
                    }
                    if phase == .answered, !latestHasOutput {
                        Text("The side agent finished without an answer.")
                            .font(scale.metaFont)
                            .foregroundStyle(theme.color("fg-faint"))
                    }
                    // Follow-ups wait here until the current turn ends; a
                    // failed one blocks the ones behind it.
                    // One being sent is about to show up in the transcript.
                    ForEach(side.queue.filter { $0.status == .pending || $0.lastError != nil }) { item in
                        queuedFollowUp(item)
                    }
                }
            } prompt: {
                VStack(alignment: .leading, spacing: scale.space[2]) {
                    if let coordinator = side.codexHooksReview {
                        ACPCodexHooksReviewView(coordinator: coordinator)
                    }
                    if let pendingPlan = transcript.pendingPlan {
                        ACPPlanApprovalPrompt(plan: pendingPlan.params) { response in
                            inputActions.onPlan(pendingPlan.id, response)
                        }
                        // A queued plan must not inherit the last one's rejection reason.
                        .id(pendingPlan.id)
                    }
                    if let request = transcript.presentedUserInput {
                        ACPUserInputPrompt(
                            request: request,
                            onRespond: inputActions.onUserInput,
                            onOpenURL: inputActions.onOpenURL
                        )
                        .id(request.id)
                    }
                    ForEach(transcript.urlElicitationWaits) { wait in
                        ACPURLElicitationWaitView(
                            wait: wait,
                            onOpenAgain: { NSWorkspace.shared.open($0) },
                            onDismiss: inputActions.onDismissURLWait
                        )
                    }
                    // Anything else the agent waits on has no place in the
                    // card; let the user end the turn instead of waiting.
                    if showsAwaitingInputNotice {
                        awaitingInputNotice
                    }
                    if transcript.pendingPermission != nil, let policy = policy() {
                        ACPPermissionPrompt(
                            session: side,
                            policy: policy,
                            scopeKey: Self.scopeKey(for: transcript.pendingPermission),
                            worktreeRoot: worktreeRoot,
                            typography: typography
                        )
                    }
                }
            }
        }

        private func activityHeader(_ group: ACPTranscriptToolCallGroup) -> some View {
            let calls = group.members.compactMap { member -> ACPMessage.ToolCall? in
                if case .toolCall(let call) = transcript.messages[member.index] { return call }
                return nil
            }
            return ACPToolCallGroupHeaderRow(
                summary: ACPToolCallGroupSummary(toolCalls: calls, isLive: group.isLive),
                expanded: expandedActivityIDs.contains(group.id)
            ) { expanded in
                if expanded {
                    expandedActivityIDs.insert(group.id)
                } else {
                    expandedActivityIDs.remove(group.id)
                }
            }
        }

        @ViewBuilder
        private func row(_ message: ACPMessage, isFirstOfTurn: Bool) -> some View {
            switch message {
            case .user(_, _, let text, _, _, _):
                // The question that opened the card is already the header.
                if !(isFirstOfTurn && earlierQuestions.isEmpty) {
                    followUpLine(text)
                }
            case .agent(_, _, let buffer):
                AgentText(buffer: buffer, typography: typography)
            case .toolCall(let call):
                Text(call.title)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-faint"))
                    .lineLimit(1)
            default:
                EmptyView()
            }
        }

        private func followUpLine(_ text: String) -> some View {
            Text("↳ \(text)")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-muted"))
                .lineLimit(2)
        }

        @ViewBuilder
        private func queuedFollowUp(_ item: QueuedPrompt) -> some View {
            let preview = ACPQueueItemRow.textPreview(of: item.blocks)
            if let error = item.lastError {
                VStack(alignment: .leading, spacing: scale.space[1]) {
                    Text("Couldn't send “\(preview)”: \(error)")
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("del"))
                        .lineLimit(3)
                    HStack(spacing: scale.space[2]) {
                        Button("Retry") { onRetryQueued(item.id) }.controlSize(.small)
                        Button("Remove") { onRemoveQueued(item.id) }.controlSize(.small)
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: scale.space[2]) {
                    Text("↳ \(preview)")
                        .foregroundStyle(theme.color("fg-muted"))
                        .lineLimit(2)
                    Text("queued")
                        .foregroundStyle(theme.color("fg-faint"))
                    Spacer(minLength: 4)
                    Button("Remove") { onRemoveQueued(item.id) }.controlSize(.small)
                }
                .font(scale.metaFont)
            }
        }

        private static func scopeKey(for pending: ACPSession.PendingPermission?) -> String {
            guard let pending else { return "" }
            return "tool:\(pending.params.toolCall.title ?? pending.params.toolCall.toolCallId)"
        }
    }

    private struct AgentText: View {
        @ObservedObject var buffer: StreamingText
        let typography: ACPChatTypography

        var body: some View {
            ACPMarkdownText(raw: buffer.value, typography: typography)
                .textSelection(.enabled)
        }
    }
}

/// Header, scrolling answer, pinned prompt, and follow-up footer shared by
/// every card state.
/// Hands its content whether the review's card shows, re-rendering as it changes.
private struct CodexHooksReviewPresence<Content: View>: View {
    @ObservedObject var coordinator: ACPCodexHooksReviewCoordinator
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(coordinator.presentation != nil)
    }
}

/// Also the peer card's, so a peer's `/btw` looks the same.
struct ACPSideQuestionCardChrome<Content: View, Prompt: View>: View {
    @Environment(\.designScale) private var scale
    let question: String
    let phase: ACPSideQuestionPhase
    let modelName: String?
    let enforcesReadOnly: Bool
    /// The agent is waiting on the user; a collapsed card opens.
    let needsAttention: Bool
    /// `prompt` has something to show; it is pinned under the answer.
    let hasPendingInput: Bool
    /// The latest answer, for Copy and Insert; nil until there is one.
    let answer: String?
    let hasContent: Bool
    let canAsk: Bool
    /// Calls the read-only gate blocked in the latest turn.
    let blocked: ACPSideQuestionBlockedSummary
    let onAsk: ACPSideQuestionAsk
    let onDismiss: () -> Void
    let onInsert: (String) -> Void
    let onKeep: (() -> Void)?
    /// Offers the dock menu; a card that only sits above the composer has none.
    var movesBetweenDocks = true
    @ViewBuilder let content: () -> Content
    @ViewBuilder let prompt: () -> Prompt

    init(
        question: String, phase: ACPSideQuestionPhase, modelName: String?, enforcesReadOnly: Bool,
        needsAttention: Bool, hasPendingInput: Bool, answer: String?, hasContent: Bool, canAsk: Bool,
        blocked: ACPSideQuestionBlockedSummary, onAsk: @escaping ACPSideQuestionAsk,
        onDismiss: @escaping () -> Void, onInsert: @escaping (String) -> Void, onKeep: (() -> Void)?,
        movesBetweenDocks: Bool = true,
        @ViewBuilder content: @escaping () -> Content, @ViewBuilder prompt: @escaping () -> Prompt
    ) {
        self.question = question
        self.phase = phase
        self.modelName = modelName
        self.enforcesReadOnly = enforcesReadOnly
        self.needsAttention = needsAttention
        self.hasPendingInput = hasPendingInput
        self.answer = answer
        self.hasContent = hasContent
        self.canAsk = canAsk
        self.blocked = blocked
        self.onAsk = onAsk
        self.onDismiss = onDismiss
        self.onInsert = onInsert
        self.onKeep = onKeep
        self.movesBetweenDocks = movesBetweenDocks
        self.content = content
        self.prompt = prompt
    }

    /// Fallbacks for when no host shares `ACPSideQuestionCardState`.
    @State private var localCollapsed = false
    @State private var localFollowUp = ""
    @State private var headerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var promptIdeal: CGFloat = 0
    @State private var showsBlocked = false
    @GestureState private var isDraggingHeader = false
    @FocusState private var fieldFocused: Bool
    @Environment(\.theme) private var theme
    @Environment(\.acpSideQuestionCardLayout) private var layout
    @Environment(\.acpSideQuestionDockActions) private var dockActions
    @Environment(\.acpSideQuestionCardState) private var sharedState

    /// Kept by the host when it shares state, so a dock switch keeps them.
    private var isCollapsed: Bool {
        get { sharedState?.isCollapsed ?? localCollapsed }
        nonmutating set {
            if let sharedState { sharedState.isCollapsed = newValue } else { localCollapsed = newValue }
        }
    }

    private var followUp: String {
        get { sharedState?.followUp ?? localFollowUp }
        nonmutating set {
            if let sharedState { sharedState.followUp = newValue } else { localFollowUp = newValue }
        }
    }

    private var followUpBinding: Binding<String> {
        Binding(get: { followUp }, set: { followUp = $0 })
    }

    /// The side dock gives the card the column's full height.
    private var fillsColumn: Bool { layout.dock == .side }

    private var heights: ACPSideQuestionDockLayout.BodyHeights {
        ACPSideQuestionDockLayout.bodyHeights(
            cap: layout.cap,
            limit: layout.limit,
            chrome: headerHeight + footerHeight,
            promptIdeal: hasPendingInput ? promptIdeal : 0
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            // Collapsing hides the body rather than removing it, so a
            // half-filled input prompt keeps what the user typed.
            VStack(alignment: .leading, spacing: 0) {
                body(for: phase)
                if fillsColumn { Spacer(minLength: 0) }
                footer
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
            }
            .frame(height: isCollapsed ? 0 : nil, alignment: .top)
            .clipped()
            .opacity(isCollapsed ? 0 : 1)
            // Disabling resigns focus anywhere in the hidden body, including
            // the prompts' own fields, so it can't keep taking keystrokes.
            .disabled(isCollapsed)
            .accessibilityHidden(isCollapsed)
        }
        .frame(maxHeight: fillsColumn && !isCollapsed ? .infinity : nil, alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .fill(theme.color("bg-1"))
                .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).fill(theme.color("warn").opacity(0.06)))
        )
        .overlay(RoundedRectangle(cornerRadius: scale.radius.medium).strokeBorder(theme.color("warn").opacity(0.45)))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
        .background {
            // ⌘. collapses the card from anywhere in the tab.
            Button("") { isCollapsed.toggle() }
                .keyboardShortcut(".", modifiers: .command)
                .hidden()
        }
        .onAppear { fieldFocused = phase == .composing }
        // A drag cut short by dismissal or a dock switch never reaches `onEnded`.
        .onDisappear { dockActions.onHeaderDragCancel() }
        .onChange(of: needsAttention) { _, needed in
            if needed { isCollapsed = false }
        }
    }

    private var header: some View {
        HStack(spacing: scale.space[2]) {
            ACPCommandPill(suggestion: ACPAlasSlashCommand.btwSuggestion)
            Text(question.isEmpty ? "Side question" : question)
                .font(scale.metaFont)
                .foregroundStyle(theme.color(question.isEmpty ? "fg-faint" : "fg"))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Text(enforcesReadOnly ? "read-only" : "read-only, not enforced")
                .font(scale.caption.font(weight: .regular))
                .foregroundStyle(theme.color(enforcesReadOnly ? "fg-muted" : "warn"))
                .padding(.horizontal, scale.space[2])
                .padding(.vertical, scale.space[0])
                .overlay(Capsule().strokeBorder(theme.color("line")))
                .help(enforcesReadOnly
                    ? "The side agent runs in a read-only mode, and Alas rejects writes and commands."
                    : "This agent can run tools without asking, so it may still change files or run commands. Alas rejects the writes and commands it's asked about.")
            status
            if movesBetweenDocks { dockMenu }
            Button { isCollapsed.toggle() } label: {
                Image(systemName: isCollapsed ? "chevron.up" : "chevron.down")
            }
            .buttonStyle(.plain)
            .help("Collapse (⌘.)")
            Button(action: onDismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .help("Discard side question (Esc)")
        }
        .font(scale.metaFont)
        .foregroundStyle(theme.color("fg-muted"))
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .contentShape(Rectangle())
        .onTapGesture { isCollapsed.toggle() }
        // Dragging the header moves the card; the host shows the drop zones.
        .gesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .updating($isDraggingHeader) { _, state, _ in state = true }
                .onChanged { dockActions.onHeaderDrag($0.location) }
                .onEnded { dockActions.onHeaderDrop($0.location) }
        )
        // The gesture state also resets on release, where the drop clears the
        // drag either way; on a cancelled gesture this is the only signal.
        .onChange(of: isDraggingHeader) { _, active in
            if !active { dockActions.onHeaderDragCancel() }
        }
    }

    private var dockMenu: some View {
        Menu {
            ForEach(ACPSideQuestionDock.allCases, id: \.self) { dock in
                Button {
                    dockActions.onSelectDock(dock)
                } label: {
                    if dock == layout.dock {
                        Label(dock.title, systemImage: "checkmark")
                    } else {
                        Text(dock.title)
                    }
                }
            }
        } label: {
            Image(systemName: layout.dock.symbol)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Move the side question (or drag its header)")
    }

    @ViewBuilder
    private var status: some View {
        switch phase {
        case .starting, .streaming:
            ProgressView().controlSize(.mini)
        case .answered:
            if let modelName { Text(modelName).lineLimit(1) }
        case .composing, .failed:
            EmptyView()
        }
    }

    @ViewBuilder
    private func body(for phase: ACPSideQuestionPhase) -> some View {
        Divider().overlay(theme.color("warn").opacity(0.2))
        switch phase {
        case .composing:
            EmptyView()
        case .starting where !hasContent:
            Text("Forking the session…")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-muted"))
                .padding(.horizontal, scale.space[3])
                .padding(.vertical, scale.space[2])
        case .failed(let message):
            Text(message)
                .font(scale.metaFont)
                .foregroundStyle(theme.color("del"))
                .textSelection(.enabled)
                .padding(.horizontal, scale.space[3])
                .padding(.vertical, scale.space[2])
        default:
            ScrollView {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, scale.space[3])
                    .padding(.vertical, scale.space[2])
            }
            // Hugs a short answer up to the chosen height; fills the side column.
            .frame(maxHeight: fillsColumn ? .infinity : heights.answer)
            .fixedSize(horizontal: false, vertical: !fillsColumn)
            .layoutPriority(1)
            if hasPendingInput {
                Divider().overlay(theme.color("warn").opacity(0.2))
                // Outside the answer's scroll view, so the prompt is never
                // scrolled out of sight under a long answer.
                ScrollView {
                    prompt()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, scale.space[3])
                        .padding(.vertical, scale.space[2])
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { promptIdeal = $0 }
                }
                .frame(maxHeight: heights.prompt)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: scale.space[2]) {
            if blocked.total > 0 {
                blockedChip
            }
            HStack(spacing: scale.space[2]) {
                TextField(phase == .composing ? "Ask a side question…" : "Ask a follow-up…", text: followUpBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(scale.metaFont)
                    .focused($fieldFocused)
                    .disabled(!canAsk)
                    .onSubmit(submit)
                    .onExitCommand(perform: onDismiss)
                if let answer {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(answer, forType: .string)
                    }
                    .controlSize(.small)
                    Button("Insert into composer") { onInsert(answer) }.controlSize(.small)
                }
                if let onKeep, phase != .composing {
                    Button("Keep as session", action: onKeep).controlSize(.small)
                }
            }
        }
        .padding(scale.space[2])
    }

    private var blockedChip: some View {
        Button { showsBlocked.toggle() } label: {
            HStack(spacing: scale.space[1]) {
                Image(systemName: "nosign")
                Text(blocked.label)
            }
            .font(scale.metaFont)
            .foregroundStyle(theme.color("fg-muted"))
            .padding(.horizontal, scale.space[2])
            .padding(.vertical, scale.space[0])
            .overlay(Capsule().strokeBorder(theme.color("line")))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Show what the side agent tried to do")
        .popover(isPresented: $showsBlocked, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: scale.space[2]) {
                Text("Side questions can only read. Alas skipped:")
                    .font(scale.meta.font(weight: .medium))
                ForEach(blocked.entries, id: \.title) { entry in
                    Text(entry.count > 1 ? "\(entry.title) ×\(entry.count)" : entry.title)
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("fg-muted"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let onKeep {
                    Button("Continue as full session") {
                        showsBlocked = false
                        onKeep()
                    }
                    .controlSize(.small)
                    .help("Keep this side question as a session that can change files and run commands")
                }
            }
            .padding(scale.space[3])
            .frame(width: 320, alignment: .leading)
        }
    }

    private func submit() {
        let text = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAsk, !text.isEmpty else { return }
        // Keep the text when the side session can't take it, so it can be
        // sent again.
        let accepted = onAsk(text) { delivered in
            if !delivered, followUp.isEmpty { followUp = text }
        }
        if accepted { followUp = "" }
    }
}
