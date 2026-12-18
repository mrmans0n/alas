import SwiftUI

/// Everything `ACPPermissionCard` renders, folded out of the transport that
/// carried the request: the local `_meta`-bearing ACP params or the flattened
/// payload a peer forwards.
struct ACPPermissionCardContent: Equatable {
    struct Option: Equatable, Identifiable {
        let optionId: String
        let name: String
        let kind: String        // "allow_once" | "allow_always" | "reject_once" | "reject_always"
        let description: String?
        var id: String { optionId }
    }

    /// `_meta.permission.title`; nil falls back to the generic "Allow this?".
    let heading: String?
    let kind: String?
    let mcpServerName: String?
    /// The command or tool title, always shown in monospace.
    let title: String
    /// Optional preview block (stdin, script body). Dropped when it would
    /// only repeat `title`.
    let summary: String?
    /// The presentation record's description, the reason line under the summary.
    let reason: String?
    let defaultToNo: Bool
    let options: [Option]
    /// The proposed change, shown for review only: it never decides the
    /// options or the default answer.
    let diffSections: [ACPToolCallDiffSection]

    /// `existingToolCall` is the transcript row with the request's
    /// `toolCallId`; its diffs preview a request that carries none (Codex),
    /// and its title names one that carries only the id (a Codex MCP
    /// approval of a call that already started).
    init(
        params: ACPPermissionRequestParams,
        existingToolCall: ACPMessage.ToolCall? = nil,
        worktreeRoot: String? = nil
    ) {
        let presentation = ACPPermissionPresentation(metadata: params.metadata)
        var summary: String?
        for block in params.toolCall.content ?? [] {
            if case .content(.text(let text)) = block {
                summary = text
                break
            }
        }
        self.init(
            heading: presentation?.title,
            kind: params.toolCall.kind,
            mcpServerName: params.toolCall.mcpServerName,
            title: params.toolCall.title ?? existingToolCall?.title ?? params.toolCall.toolCallId,
            summary: summary,
            reason: presentation?.description,
            defaultToNo: presentation?.defaultToNo ?? false,
            options: Self.options(of: params),
            diffSections: ACPToolCallPresentation.diffSections(
                ACPToolCallDiff.permissionPreview(request: params.toolCall, existingRow: existingToolCall),
                status: "pending",
                worktreeRoot: worktreeRoot
            )
        )
    }

    init(permission: ACPV2InteractiveRequest.Permission, existingToolCall: ACPMessage.ToolCall? = nil,
         worktreeRoot: String? = nil) {
        let update = permission.subject?.toolCallUpdate
        let title: String
        if let update, case .value(let value) = update.title { title = value }
        else if let subject = permission.subject, case .object(let fields) = subject.rawValue,
                case .string(let command)? = fields["command"] { title = command }
        else { title = permission.title }
        let kind: String?
        if let update, case .value(let value) = update.kind { kind = value }
        else { kind = nil }
        let diffs = existingToolCall.flatMap { row in
            update?.toolCallID.utf8.elementsEqual(row.toolCallId.utf8) == true ? row.diffs : nil
        } ?? []
        let summary: String?
        if let update, case .value(.object(let input)) = update.rawInput,
           case .string(let command)? = input["command"] { summary = command }
        else { summary = nil }
        self.init(heading: permission.title, kind: kind, mcpServerName: nil, title: title, summary: summary,
            reason: permission.description, defaultToNo: true,
            options: permission.options.map { Option(optionId: $0.optionID, name: $0.name, kind: $0.kind, description: nil) },
            diffSections: ACPToolCallPresentation.diffSections(diffs, status: "pending", worktreeRoot: worktreeRoot))
    }

    init(payload: RemotePermissionPayload) {
        self.init(
            heading: payload.title,
            kind: nil,
            mcpServerName: payload.mcpServerName,
            title: payload.toolName,
            summary: payload.commandSummary,
            reason: payload.reason,
            defaultToNo: payload.defaultToNo,
            options: payload.options.map {
                Option(optionId: $0.optionId, name: $0.name, kind: $0.kind, description: $0.description)
            }
        )
    }

    init(heading: String, title: String, reason: String, options: [Option]) {
        self.init(
            heading: heading, kind: nil, mcpServerName: nil, title: title,
            summary: nil, reason: reason, defaultToNo: false, options: options
        )
    }

    private init(
        heading: String?, kind: String?, mcpServerName: String?, title: String,
        summary: String?, reason: String?, defaultToNo: Bool, options: [Option],
        diffSections: [ACPToolCallDiffSection] = []
    ) {
        // Claude's heading normally repeats the tool call's title.
        self.heading = Self.nonEmpty(heading).flatMap { $0 == title ? nil : $0 }
        self.kind = Self.nonEmpty(kind)
        self.mcpServerName = Self.nonEmpty(mcpServerName)
        self.title = title
        self.summary = Self.nonEmpty(summary).flatMap { $0 == title ? nil : $0 }
        self.reason = Self.nonEmpty(reason)
        self.defaultToNo = defaultToNo
        self.options = options.map {
            Option(optionId: $0.optionId, name: $0.name, kind: $0.kind, description: Self.nonEmpty($0.description))
        }
        self.diffSections = diffSections
    }

    /// The request's options, as offered.
    static func options(of params: ACPPermissionRequestParams) -> [Option] {
        params.options.map {
            Option(optionId: $0.optionId, name: $0.name, kind: $0.kind, description: nonEmpty($0.presentationDescription))
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

/// Inline permission prompt for a local session. Resolves the pending
/// request through the runner's policy; the visuals live in
/// `ACPPermissionCard` so a mirrored peer session can show the same card.
struct ACPPermissionPrompt: View {
    @ObservedObject var session: ACPSession
    let policy: ACPPermissionPolicy
    let scopeKey: String
    var worktreeRoot: String? = nil
    /// The plan review's Markdown typography.
    var typography: ACPChatTypography = .default
    /// Opens the plan review's file by its path on the session's host. Nil
    /// hides the action.
    var onOpenPlanFile: ((String) -> Void)? = nil
    @State private var contentCache = ACPPermissionCardContentCache()

    var body: some View {
        if let pending = session.transcript.pendingPermission {
            // The parked params and the policy's binding belong together:
            // the policy binds the request it parks as `pendingPermission`.
            let counters = session.planReviewCounters(forSession: pending.params.sessionId)
            if let review = ACPPlanReviewPresentation.make(
                params: pending.params, planFileNegotiated: session.planFile != nil,
                fileRead: session.planReviewFiles[pending.params.toolCall.toolCallId],
                binding: policy.planReviewBinding, planRevisions: counters.planRevisions,
                contextResetCount: counters.contextResetCount,
                foregroundTurnActive: session.foregroundTurnActive()) {
                ACPPlanReviewCard(
                    review: review,
                    options: ACPPermissionCardContent.options(of: pending.params),
                    defaultToNo: ACPPermissionPresentation(metadata: pending.params.metadata)?.defaultToNo ?? false,
                    typography: typography,
                    onOpenFile: onOpenPlanFile
                ) { option in
                    choose(option: option, planDigest: review.digest)
                }
            } else {
                let existing = session.toolCall(
                    id: pending.params.toolCall.toolCallId, sessionId: pending.params.sessionId)
                ACPPermissionCard(
                    content: contentCache.content(
                        params: pending.params, existingToolCall: existing, worktreeRoot: worktreeRoot)
                ) { option in
                    handle(option: option, scopeKey: scopeKey)
                }
            }
        }
    }

    /// A plan review is never remembered, and its approval names the plan
    /// text the card showed.
    private func choose(option: ACPPermissionCardContent.Option, planDigest: String?) {
        let decision: ACPPermissionDecision = option.kind.hasPrefix("allow") ? .allow : .deny
        Task {
            await policy.userDecided(
                scopeKey: scopeKey, optionId: option.optionId, decision: decision,
                persistScope: nil, planDigest: planDigest)
        }
    }

    private func handle(option: ACPPermissionCardContent.Option, scopeKey: String) {
        let decision: ACPPermissionDecision = option.kind.hasPrefix("allow") ? .allow : .deny
        let persistScope: ACPPermissionScopeKind?
        switch option.kind {
        case "allow_once", "reject_once":     persistScope = nil
        case "allow_always", "reject_always": persistScope = .project
        default:                              persistScope = .session
        }
        Task {
            await policy.userDecided(
                scopeKey: scopeKey,
                optionId: option.optionId,
                decision: decision,
                persistScope: persistScope
            )
        }
    }
}

/// Keeps the last card content so a session update that leaves the request,
/// the row's diffs and the root alone does not re-parse the previewed patches.
private final class ACPPermissionCardContentCache {
    private struct Key: Equatable {
        let params: ACPPermissionRequestParams
        let rowDiffs: [ACPToolCallDiff]?
        let rowTitle: String?
        let worktreeRoot: String?
    }

    private var key: Key?
    private var cached: ACPPermissionCardContent?

    func content(
        params: ACPPermissionRequestParams, existingToolCall: ACPMessage.ToolCall?, worktreeRoot: String?
    ) -> ACPPermissionCardContent {
        let key = Key(params: params, rowDiffs: existingToolCall?.diffs, rowTitle: existingToolCall?.title,
                      worktreeRoot: worktreeRoot)
        if self.key == key, let cached { return cached }
        let content = ACPPermissionCardContent(
            params: params, existingToolCall: existingToolCall, worktreeRoot: worktreeRoot)
        self.key = key
        cached = content
        return content
    }
}

/// Inline permission card. Visual mirrors the design's pending edit card —
/// teal glow border, "Awaiting approval" pulse, body summary, sticky
/// Accept/Reject action row.
struct ACPPermissionCard: View {
    @Environment(\.designScale) private var scale
    let content: ACPPermissionCardContent
    let onChoose: (ACPPermissionCardContent.Option) -> Void
    var statusText: String? = nil
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            commandBody
            actionRow
        }
        .background(
            LinearGradient(
                colors: [theme.color("bg-2").opacity(0.6), theme.color("bg-1").opacity(0.6)],
                startPoint: .top, endPoint: .bottom
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                // Heavier than any other transcript outline: this card blocks the agent.
                .strokeBorder(theme.color("accent"), lineWidth: 1.5)
        )
        // On the light page the outline carries the card; a shadow only made it heavy.
        .modifier(PermissionCardDarkElevation(theme: theme))
        // Contains, not combines, so Accept and Reject stay separate buttons.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(content.kind.map { "Permission request: \($0)" } ?? "Permission request")
    }

    /// Header is a short status row only. The long command / details live
    /// in `commandBody` so they don't fight the title for space.
    private var header: some View {
        HStack(spacing: scale.space[2]) {
            ZStack {
                RoundedRectangle(cornerRadius: scale.radius.small)
                    .fill(theme.color("accent").opacity(0.18))
                Image(systemName: "hand.raised")
                    .font(scale.caption.font(weight: .regular))
                    .foregroundStyle(theme.color("accent"))
            }
            .frame(width: 18, height: 18)

            // "Awaiting approval" is the card's one status label; the kind
            // says what is being asked for.
            if let kind = content.kind {
                Text(kind)
                    .font(scale.meta.font(weight: .semibold))
                    .foregroundStyle(theme.color("fg"))
            }

            if let server = content.mcpServerName {
                Text("· via \(server)")
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-dim"))
            }

            Spacer(minLength: 6)

            PendingPulse()
                .frame(width: 6, height: 6)
            Text(statusText ?? "Awaiting approval")
                .font(scale.caption.font(weight: .semibold))
                .tracking(0.5)
                .textCase(.uppercase)
                .foregroundStyle(theme.color("accent"))
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("accent").opacity(0.22))
    }

    /// The actual `Allow … ?` body. Title (e.g. the command) sits on its
    /// own line; if the agent included a separate content block (e.g. a
    /// preview of stdin), that follows below in monospace. When the
    /// adapter attached a presentation record, its `title` replaces the
    /// generic "Allow this?" heading and its `description` renders as a
    /// reason line under the command summary.
    private var commandBody: some View {
        VStack(alignment: .leading, spacing: scale.space[2]) {
            Text(content.heading ?? "Allow this?")
                .font(scale.titleFont)
                .foregroundStyle(theme.color("fg"))
            Text(content.title)
                .font(scale.meta.font(design: .monospaced))
                .foregroundStyle(theme.color("fg"))
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(content.diffSections) { section in
                ACPToolCallDiffSectionView(section: section, collapsedMaxLines: 15)
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    .overlay(RoundedRectangle(cornerRadius: scale.radius.medium)
                        .strokeBorder(theme.color("line"), lineWidth: 0.5))
            }
            if let summary = content.summary {
                Text(summary)
                    .font(scale.meta.font(design: .monospaced))
                    .foregroundStyle(theme.color("fg-muted"))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, scale.space[2]).padding(.vertical, scale.space[2])
                    .background(theme.color("bg-0").opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
                    .overlay(RoundedRectangle(cornerRadius: scale.radius.medium)
                        .strokeBorder(theme.color("line"), lineWidth: 0.5))
            }
            if let reason = content.reason {
                Text(reason)
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-muted"))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[3])
    }

    private var actionRow: some View {
        ACPPermissionOptionList(
            options: content.options, defaultToNo: content.defaultToNo,
            isVertical: content.options.contains { $0.description != nil },
            onChoose: onChoose
        )
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("bg-1").opacity(0.55))
        .overlay(alignment: .top) {
            Rectangle().fill(theme.color("line-soft")).frame(height: 0.5)
        }
    }

    private func optionButton(_ option: ACPPermissionCardContent.Option) -> some View {
        ACPPermissionOptionButton(option: option, defaultToNo: content.defaultToNo) { onChoose(option) }
    }
}

/// A request's options. Compact horizontal buttons, or, when `isVertical`,
/// one option per line with its description text under it.
struct ACPPermissionOptionList: View {
    @Environment(\.designScale) private var scale
    let options: [ACPPermissionCardContent.Option]
    let defaultToNo: Bool
    let isVertical: Bool
    var isDisabled: (ACPPermissionCardContent.Option) -> Bool = { _ in false }
    let onChoose: (ACPPermissionCardContent.Option) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        if isVertical {
            VStack(alignment: .leading, spacing: scale.space[2]) {
                ForEach(options) { option in
                    VStack(alignment: .leading, spacing: scale.space[1]) {
                        HStack {
                            Spacer()
                            button(option)
                        }
                        if let description = option.description {
                            Text(description)
                                .font(scale.caption.font(weight: .regular))
                                .foregroundStyle(theme.color("fg-faint"))
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
        } else {
            HStack(spacing: scale.space[2]) {
                Spacer()
                ForEach(options) { option in
                    button(option)
                }
            }
        }
    }

    private func button(_ option: ACPPermissionCardContent.Option) -> some View {
        ACPPermissionOptionButton(option: option, defaultToNo: defaultToNo) { onChoose(option) }
            .disabled(isDisabled(option))
    }
}

/// The card's accent glow and drop shadow, on dark themes only.
private struct PermissionCardDarkElevation: ViewModifier {
    let theme: Theme

    func body(content: Content) -> some View {
        if theme.darkMode {
            content
                .shadow(color: theme.color("accent").opacity(0.10), radius: 16, y: 4)
                .acpElevation(darkMode: true)
        } else {
            content
        }
    }
}

/// One permission option as a button, styled by its kind.
struct ACPPermissionOptionButton: View {
    @Environment(\.designScale) private var scale
    let option: ACPPermissionCardContent.Option
    let defaultToNo: Bool
    let action: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: scale.space[2]) {
                Image(systemName: glyph)
                    .font(scale.caption.font(weight: isDefaultStyled ? .semibold : .regular))
                Text(option.name)
                    .font(scale.meta.font(weight: isDefaultStyled ? .semibold : .medium))
            }
            .padding(.horizontal, isDefaultStyled ? scale.space[3] : scale.space[2])
            .frame(height: 28)
            .background(isDefaultStyled ? theme.color("accent") : theme.color("bg-3"))
            .foregroundStyle(isDefaultStyled ? theme.color("bg-0") : theme.color("fg"))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
            // The filled default needs no edge; the others get one that shows on both themes.
            .overlay(
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .strokeBorder(
                        isDefaultStyled ? theme.color("accent") : theme.color("fg-faint"),
                        lineWidth: isDefaultStyled ? 0.5 : 1
                    )
            )
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(isDefaultAction ? .defaultAction : nil)
    }

    private var glyph: String {
        if option.kind == "reject_once" || option.kind == "reject_always" { return "xmark" }
        if option.kind == "allow_once" || option.kind == "allow_always" { return "checkmark" }
        return "circle"
    }

    /// The option that should carry default-button styling and the return
    /// key. Normally the once-only allow option; when the adapter set
    /// the record's `defaultToNo`, the once-only reject option takes
    /// its place instead.
    private var isDefaultStyled: Bool {
        defaultToNo ? option.kind == "reject_once" : option.kind == "allow_once"
    }

    /// Only bind the return key when the adapter explicitly asked for
    /// `defaultToNo` — untagged adapters keep the earlier behavior (no
    /// keyboard shortcut at all) per the #1365 acceptance criteria.
    private var isDefaultAction: Bool {
        defaultToNo && isDefaultStyled
    }
}

/// A plan review: the plan under review, its file's state, and the
/// request's options. Laid out like `ACPPlanApprovalPrompt`. Every label and
/// enablement comes from `ACPPlanReviewPresentation`; the options are the
/// request's own.
struct ACPPlanReviewCard: View {
    @Environment(\.designScale) private var scale
    let review: ACPPlanReviewPresentation
    let options: [ACPPermissionCardContent.Option]
    let defaultToNo: Bool
    let typography: ACPChatTypography
    let onOpenFile: ((String) -> Void)?
    let onChoose: (ACPPermissionCardContent.Option) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(alignment: .leading, spacing: scale.space[3]) {
                planBody
                if let label = review.fileLabel {
                    ACPPlanFileLine(label: label, path: review.filePath, onOpen: openAction)
                }
            }
            .padding(scale.space[3])
            VStack(alignment: .trailing, spacing: scale.space[2]) {
                // Claude's long review labels need a line each.
                ACPPermissionOptionList(
                    options: options, defaultToNo: defaultToNo,
                    isVertical: options.count > 2 || options.contains { $0.description != nil },
                    isDisabled: { review.disablesOption(kind: $0.kind) },
                    onChoose: onChoose
                )
                if review.isStale {
                    Text(ACPPlanReviewPresentation.staleNotice)
                        .font(scale.caption.font(weight: .regular))
                        .foregroundStyle(theme.color("fg-faint"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(scale.space[3])
            .background(theme.color("bg-0").opacity(0.45))
        }
        .background(theme.color("bg-1").opacity(0.96))
        .clipShape(.rect(cornerRadius: scale.radius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .strokeBorder(theme.color("accent").opacity(0.55), lineWidth: 1)
        )
    }

    private var header: some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "checklist")
                .font(scale.meta.font(weight: .semibold))
                .foregroundStyle(theme.color("accent"))
                .frame(width: 18, height: 18)
            Text("Plan review")
                .font(scale.meta.font(weight: .semibold))
                .foregroundStyle(theme.color("accent"))
            if review.isOutOfTurn {
                Text("· Not in a turn")
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-faint"))
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .background(theme.color("accent").opacity(0.08))
    }

    @ViewBuilder
    private var planBody: some View {
        if review.hasPlanText, let text = review.planText {
            // Shown in full, like `ACPPlanApprovalPrompt`: the transcript
            // scrolls, so a nested scroll area would only fight it.
            ACPMarkdownText(raw: text, typography: typography)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(ACPPlanReviewPresentation.noPlanTextNotice)
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-muted"))
        }
    }

    private var openAction: (() -> Void)? {
        guard let onOpenFile, let path = review.openableFilePath else { return nil }
        return { onOpenFile(path) }
    }
}

private struct PendingPulse: View {
    @State private var pulse = false
    @Environment(\.theme) private var theme
    var body: some View {
        Circle()
            .fill(theme.color("accent"))
            .overlay(
                Circle()
                    .strokeBorder(theme.color("accent").opacity(0.5), lineWidth: 2)
                    .scaleEffect(pulse ? 2.2 : 1)
                    .opacity(pulse ? 0 : 0.6)
                    .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: pulse)
            )
            .onAppear { pulse = true }
    }
}
