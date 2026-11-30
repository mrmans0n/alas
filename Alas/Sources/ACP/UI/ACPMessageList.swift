import SwiftUI

struct ACPMessageList: View {
    @Environment(\.designScale) private var scale
    @ObservedObject var session: ACPSession
    @ObservedObject var transcript: ACPTranscript
    let contentMaxWidth: CGFloat
    let typography: ACPChatTypography
    let onOpenDiff: (String) -> Void
    let onOpenTranscriptLink: (URL) -> Bool
    let policy: ACPPermissionPolicy?
    let trustedImageRoot: URL?
    let scopeKey: String
    let onUserInputResponse: (UUID, ACPUserInputAction) -> Void
    let onPlanResponse: (JSONRPCID, ACPCursorPlanResponse) -> Void
    let onOpenElicitationURL: (UUID) async -> Bool
    let onDismissElicitationURLWait: (String) -> Void
    /// Callbacks invoked by the pending bubbles + header. The host wires
    /// these to the runner.
    let onQueueEdit: (QueuedPrompt) -> Void
    let onQueueForceSend: (UUID) -> Void
    let onQueuePromote: (UUID) -> Void
    let onQueueRemove: (UUID) -> Void
    let onQueueRetry: (UUID) -> Void
    let onQueueReorder: (Int, Int) -> Void
    let onQueueClearAll: () -> Void
    let onRetryContextRecovery: () -> Void
    let reconnectAvailable: Bool
    let onReconnect: () -> Void
    let rememberedScrollAnchor: () -> String?
    let onRememberScrollAnchor: (String?, Int?, Bool) -> Void
    /// Resolves the full persisted content of a tool call by id when an
    /// expanded card's in-memory content was truncated. Wired by the host
    /// to `ACPSessionManager.reloadFullToolCallContent`. Returns nil when
    /// the row is gone or the payload is undecodable.
    let onLoadFullToolCallContent: (String) async -> String?
    let forkTargets: [ACPSessionForkTarget]
    let onQuote: (String) -> Void
    let onFork: (ACPForkMessageBoundary, String) -> Void
    var onRestoreCheckpoint: (CheckpointID) -> Void = { _ in }
    var messageMenuItems: () -> [ACPMessageMenuItem] = { [] }
    /// The "Edit message…" item of a user message, by its row id; nil when it can't be edited in place.
    var editMessageItem: (UUID) -> ACPMessageMenuItem? = { _ in nil }
    /// Cancels one native subagent by child session id. Nil hides the row's
    /// Cancel action (read-only hosts).
    var onCancelSubagent: ((String) -> Void)?
    /// Opens a link clicked in a subagent's transcript; the id selects the
    /// child whose directory relative paths resolve against.
    var onOpenSubagentLink: ((URL, String) -> Bool)?
    let onOpenForkSource: (String) -> Void
    let agentDisplayName: (String) -> String
    var showMinimap: Bool = false
    var collapsesFinishedToolCalls: Bool = false
    var upstreamReferences: ACPUpstreamReferenceStore? = nil
    var promptCardContext: ACPPromptCardContext? = nil
    var visualAidActions: ACPVisualAidActions = .readOnly
    var openArtifact: ((ACPArtifactReference) -> Void)? = nil
    var failureIncidentActions: ACPFailureIncidentActions = .readOnly
    var delegatedChildActions: ACPDelegatedChildActions?
    /// Opens a plan's file by its path on the session's host.
    var onOpenPlanFile: (String) -> Void = { _ in }
    var reportedChangesActions: ACPReportedChangesActions? = nil
    /// Height of an invisible spacer at the tail of the transcript stack, as
    /// tall as everything stacked on the composer. Scrolling THAT element to
    /// the viewport bottom keeps the streaming caret / last message above the
    /// composer instead of behind it.
    var composerSpacerHeight: CGFloat = ACPComposerMetrics.restingTailSpacerHeight
    /// Nil shows turn changes cards without captions.
    var turnCaptions: ACPTurnCaptionStore? = nil
    var onOpenTurnDiff: ((ACPTurnDiffTabState) -> Void)?
    @Environment(\.theme) private var theme
    @Environment(\.acpChatBackgroundIsMaterial) private var backgroundIsMaterial

    private let goToNewestButtonSize: CGFloat = 32
    private let goToNewestButtonComposerGap: CGFloat = 12

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ACPTranscriptScroller(
                session: session,
                transcript: transcript,
                contentMaxWidth: contentMaxWidth,
                typography: typography,
                trustedImageRoot: trustedImageRoot,
                onOpenDiff: onOpenDiff,
                onLoadFullToolCallContent: onLoadFullToolCallContent,
                forkTargets: forkTargets,
                onQuote: onQuote,
                onFork: onFork,
                onRestoreCheckpoint: onRestoreCheckpoint,
                messageMenuItems: messageMenuItems,
                editMessageItem: editMessageItem,
                onCancelSubagent: onCancelSubagent,
                onOpenSubagentLink: onOpenSubagentLink,
                rememberedScrollAnchor: rememberedScrollAnchor,
                onRememberScrollAnchor: onRememberScrollAnchor,
                onOpenTranscriptLink: onOpenTranscriptLink,
                policy: policy,
                scopeKey: scopeKey,
                onUserInputResponse: onUserInputResponse,
                onPlanResponse: onPlanResponse,
                onOpenElicitationURL: onOpenElicitationURL,
                onDismissElicitationURLWait: onDismissElicitationURLWait,
                onQueueEdit: onQueueEdit,
                onQueueForceSend: onQueueForceSend,
                onQueuePromote: onQueuePromote,
                onQueueRemove: onQueueRemove,
                onQueueRetry: onQueueRetry,
                onQueueReorder: onQueueReorder,
                onQueueClearAll: onQueueClearAll,
                onRetryContextRecovery: onRetryContextRecovery,
                reconnectAvailable: reconnectAvailable,
                onReconnect: onReconnect,
                onOpenForkSource: onOpenForkSource,
                agentDisplayName: agentDisplayName,
                showMinimap: showMinimap,
                collapsesFinishedToolCalls: collapsesFinishedToolCalls,
                upstreamReferences: upstreamReferences,
                promptCardContext: promptCardContext,
                visualAidActions: visualAidActions,
                openArtifact: openArtifact,
                failureIncidentActions: failureIncidentActions,
                delegatedChildActions: delegatedChildActions,
                onOpenPlanFile: onOpenPlanFile,
                reportedChangesActions: reportedChangesActions,
                composerSpacerHeight: composerSpacerHeight,
                turnCaptions: turnCaptions,
                onOpenTurnDiff: onOpenTurnDiff
            )
            if Self.shouldShowGoToNewestAffordance(
                followsTranscriptTail: session.followsTranscriptTail
            ) {
                goToNewestButton {
                    session.followsTranscriptTail = true
                    transcript.resetWindowToTail()
                    onRememberScrollAnchor(nil, nil, true)
                }
                .padding(.trailing, showMinimap ? MinimapView.width : 0)
            }
        }
        // Rows scrolling up meet the toolbar's hairline through a short fade,
        // so a half-cut row reads as scrolled rather than covered.
        .overlay(alignment: .top) {
            if !backgroundIsMaterial {
                LinearGradient(
                    colors: [theme.color("bg-1"), theme.color("bg-1").opacity(0)],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 16)
                .allowsHitTesting(false)
            }
        }
        .background {
            if !backgroundIsMaterial {
                LinearGradient(
                    colors: [theme.color("bg-1"), theme.color("bg-0")],
                    startPoint: .top, endPoint: .bottom
                )
            }
        }
    }

    private func goToNewestButton(action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Image(systemName: "arrow.down")
                .font(scale.titleFont)
                .frame(width: goToNewestButtonSize, height: goToNewestButtonSize)
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.color("fg"))
        .goToNewestChrome(theme: theme)
        .accessibilityLabel("Go to newest message")
        .help("Go to newest message")
        .padding(.trailing, scale.space[4])
        .padding(.bottom, Self.goToNewestAffordanceBottomPadding(
            composerSpacerHeight: composerSpacerHeight,
            gap: goToNewestButtonComposerGap
        ))
        .transition(.opacity.combined(with: .scale(scale: 0.94)))
    }

    nonisolated static func shouldShowGoToNewestAffordance(
        followsTranscriptTail: Bool
    ) -> Bool {
        !followsTranscriptTail
    }

    nonisolated static func goToNewestAffordanceBottomPadding(
        composerSpacerHeight: CGFloat,
        gap: CGFloat
    ) -> CGFloat {
        composerSpacerHeight + gap
    }
}

private extension View {
    /// Liquid Glass on macOS 26+, the opaque themed disc before it.
    @ViewBuilder
    func goToNewestChrome(theme: Theme) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular.interactive(), in: Circle())
        } else {
            background(
                Circle()
                    .fill(theme.color("bg-1").opacity(0.95))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            )
            .overlay(
                Circle()
                    .strokeBorder(theme.color("line").opacity(0.9), lineWidth: 0.5)
            )
        }
    }
}
