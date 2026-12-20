import SwiftUI

struct CommitRow: View {
    static let ggCheckoutTitle = "Checkout Commit"
    static let ggContextMenuTitle = "Stacked Diffs (GG)"
    static let ggContextMenuSystemImage = GGStackIcon.systemName

    enum ContextMenuAction: Hashable {
        case edit
        case review
        case reviewRange
    }

    enum CopyContextMenuAction: Hashable {
        case copySHA
        case copyMessage
        case copyGGID(String)
    }

    let commit: CommitInfo
    let isLast: Bool
    var isHistorical: Bool = false
    let onSelect: () -> Void
    let onCopySHA: () -> Void
    var onCopyMessage: (() -> Void)? = nil
    var ggID: String? = nil
    var onOpenRemote: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil
    var onReview: (() -> Void)? = nil
    /// Opens the review scope palette anchored at this commit. Only offered on
    /// commits the palette lists, i.e. commits ahead of the base.
    var onReviewRange: (() -> Void)? = nil
    var onCherryPick: (() -> Void)? = nil
    var onRevert: (() -> Void)? = nil
    var ggMenu: GGCommitMenuModel? = nil
    var onGGAction: ((GGCommitAction) -> Void)? = nil
    var onGGOpenPR: (() -> Void)? = nil
    /// Stack entry for this commit when the branch is a gg stack.
    var stackEntry: GGStackEntry? = nil
    var currentPositionIndicator: GGCurrentPositionIndicator? = nil
    var codeHostKind: CodeHostKind? = nil
    var pluginCommands: [PluginCommandItem] = []
    var onRunPluginCommand: (PluginCommandItem) -> Void = { _ in }

    @StateObject private var copyFeedback = CopyFeedbackState()
    @State private var pendingRevert = false
    var body: some View {
        Button(action: onSelect) {
            CommitRowLabel(
                commit: CommitRowSummary(commit),
                isLast: isLast,
                isHistorical: isHistorical,
                stackEntry: stackEntry,
                currentPositionIndicator: currentPositionIndicator,
                codeHostKind: codeHostKind,
                onGGOpenPR: onGGOpenPR,
                onCopySHA: copySHA
            )
        }
        .buttonStyle(.plain)
        .copyFeedbackOverlay(message: copyFeedback.message)
        .contextMenu {
            ForEach(Self.leadingContextMenuActions(
                canEdit: onEdit != nil,
                canReview: onReview != nil,
                canReviewRange: onReviewRange != nil
            ), id: \.self) { action in
                switch action {
                case .edit:
                    Button("Edit Commit…") { onEdit?() }
                case .review:
                    Button("Review Commit…") { onReview?() }
                case .reviewRange:
                    Button("Review Range From Here…") { onReviewRange?() }
                }
            }
            if onEdit != nil || onReview != nil || onReviewRange != nil {
                Divider()
            }
            ForEach(Self.copyContextMenuActions(ggID: ggID), id: \.self) { action in
                switch action {
                case .copySHA:
                    Button("Copy Commit SHA") { copySHA() }
                case .copyMessage:
                    Button("Copy Commit Message") { copyMessage() }
                case .copyGGID(let ggID):
                    Button("Copy GG-ID") { copyGGID(ggID) }
                }
            }
            if let onOpenRemote {
                Button("Open Commit on Remote") { onOpenRemote() }
            }
            if let ggMenu {
                Divider()
                Menu(Self.ggContextMenuTitle, systemImage: Self.ggContextMenuSystemImage) {
                    ForEach(ggMenu.visibleItems) { item in
                        if item.isSeparator {
                            Divider()
                        } else if let title = item.title, let action = item.action {
                            Button {
                                onGGAction?(action)
                            } label: {
                                if let systemImage = item.systemImage {
                                    Label(title, systemImage: systemImage)
                                } else {
                                    Text(title)
                                }
                            }
                            .disabled(!item.isEnabled)
                            .help(item.disabledReason ?? "")

                            if !item.isEnabled, let reason = item.disabledReason {
                                Text(reason)
                                    .foregroundStyle(.secondary)
                                    .disabled(true)
                            }
                        }
                    }
                }
            }
            if onCherryPick != nil {
                Divider()
                Button("Cherry-pick…") { onCherryPick?() }
            }
            if !pluginCommands.isEmpty {
                Divider()
                PluginCommandButtons(items: pluginCommands, run: onRunPluginCommand)
            }
            if onRevert != nil {
                Divider()
                Button("Revert Commit…", role: .destructive) { pendingRevert = true }
            }
        }
        .confirmationDialog(
            "Revert commit?",
            isPresented: $pendingRevert,
            titleVisibility: .visible
        ) {
            Button("Revert \(String(commit.sha.prefix(7)))", role: .destructive) {
                onRevert?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create a new commit that reverses this commit.")
        }
    }

    static func leadingContextMenuActions(canEdit: Bool, canReview: Bool, canReviewRange: Bool) -> [ContextMenuAction] {
        var actions: [ContextMenuAction] = []
        if canEdit {
            actions.append(.edit)
        }
        if canReview {
            actions.append(.review)
        }
        if canReviewRange {
            actions.append(.reviewRange)
        }
        return actions
    }

    static func copyContextMenuActions(ggID: String?) -> [CopyContextMenuAction] {
        var actions: [CopyContextMenuAction] = [.copySHA, .copyMessage]
        if let ggID {
            actions.append(.copyGGID(ggID))
        }
        return actions
    }

    private func copySHA() {
        onCopySHA()
        copyFeedback.show("Copied SHA")
    }

    private func copyMessage() {
        if let onCopyMessage {
            onCopyMessage()
        } else {
            Clipboard.copy(commit.fullMessage)
        }
        copyFeedback.show("Copied message")
    }

    private func copyGGID(_ ggID: String) {
        Clipboard.copy(ggID)
        copyFeedback.show("Copied GG-ID")
    }
}

/// What a commit row shows, from a local commit or a peer's.
struct CommitRowSummary: Equatable {
    let sha: String
    let shortSha: String
    /// Without its conventional prefix, which `tag` names.
    let subject: String
    let tag: String?
    let author: String
    let authorInitials: String
    let date: Date?
    let filesChanged: Int?
    let insertions: Int
    let deletions: Int

    init(_ commit: CommitInfo) {
        sha = commit.sha
        shortSha = commit.shortSha
        subject = commit.subject
        tag = commit.conventionalTag
        author = commit.author
        authorInitials = commit.authorInitials
        date = commit.date
        filesChanged = commit.filesChanged
        insertions = commit.insertions
        deletions = commit.deletions
    }

    /// A host sends the subject as written, so its tag is read here as a local commit's is.
    init(_ commit: RemoteCommit) {
        let parsed = CommitInfo.parseConventional(subject: commit.subject)
        sha = commit.revision
        shortSha = commit.shortSha
        subject = parsed.stripped
        tag = parsed.tag
        author = commit.author
        authorInitials = CommitInfo.initials(for: commit.author)
        date = commit.authoredAt.map { Date(timeIntervalSince1970: $0) }
        filesChanged = commit.filesChanged
        insertions = commit.add
        deletions = commit.del
    }
}

/// A commit row's content: its rail, tag, subject and gg chips over its SHA,
/// author, date and size. Its row owns the click, the menu and the copy feedback.
struct CommitRowLabel: View {
    let commit: CommitRowSummary
    let isLast: Bool
    var isHistorical: Bool = false
    /// Stack entry for this commit when the branch is a gg stack.
    var stackEntry: GGStackEntry? = nil
    var currentPositionIndicator: GGCurrentPositionIndicator? = nil
    var codeHostKind: CodeHostKind? = nil
    var onGGOpenPR: (() -> Void)? = nil
    /// Shows a disclosure chevron, for a row that lists its files below it.
    var isExpanded: Bool? = nil
    let onCopySHA: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var shaHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            rail
            VStack(alignment: .leading, spacing: 2) {
                subjectLine
                metaLine
            }
            .padding(.bottom, isLast ? scale.space[1] : scale.space[2])
        }
        .padding(.leading, scale.space[4])
        .padding(.trailing, scale.space[3])
        .padding(.top, scale.space[1])
        .contentShape(Rectangle())
        .opacity(stackEntry?.prState == .merged ? 0.55 : 1)
        .background(alignment: .leading) {
            if stackEntry?.isCurrent == true {
                Rectangle()
                    .fill(theme.color("accent"))
                    .frame(width: 2)
                    .cornerRadius(1)
            }
        }
    }

    private var rail: some View {
        GeometryReader { geo in
            let dotSize: CGFloat = 8
            let outerHalo: CGFloat = 14
            let dotCenterY: CGFloat = 8
            let centerX: CGFloat = 7
            let lineTop = dotCenterY + dotSize / 2 + 2
            let lineBottom: CGFloat = isLast ? lineTop : geo.size.height

            // Vertical gradient line (only when not last)
            if !isLast {
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                theme.color("accent-glow"),
                                theme.color("accent-glow-soft").opacity(0.5),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 1.5, height: max(0, lineBottom - lineTop))
                    .position(x: centerX, y: lineTop + max(0, lineBottom - lineTop) / 2)
            }

            // Outer halo ring
            Circle()
                .stroke(theme.color("accent-glow-soft"), lineWidth: 2)
                .frame(width: outerHalo, height: outerHalo)
                .position(x: centerX, y: dotCenterY)

            // Inner colored ring + bg-1 fill (hole-punch look)
            Circle()
                .fill(theme.color("bg-1"))
                .overlay(
                    Circle()
                        .stroke(isHistorical ? theme.color("warn") : theme.color("accent"), lineWidth: 1.5)
                )
                .frame(width: dotSize, height: dotSize)
                .position(x: centerX, y: dotCenterY)
        }
        .frame(width: 14)
    }

    private var subjectLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let tag = commit.tag {
                Text(tag)
                    .font(scale.caption.font(weight: .bold, design: .monospaced))
                    .foregroundColor(tagLabelColor(tag))
                    .padding(.horizontal, scale.space[1]).padding(.vertical, scale.space[0])
                    .background(tagColor(tag).opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
            }
            Text(commit.subject)
                .font(scale.body.font)
                .foregroundColor(theme.color("fg"))
                .lineLimit(2)
            if let stackEntry {
                Spacer(minLength: 4)
                if stackEntry.prNumber != nil {
                    GGCIDot(status: stackEntry.ciStatus)
                }
                if let chip = GGStackChipModel.model(for: stackEntry, kind: codeHostKind) {
                    GGStackChip(model: chip, onTap: onGGOpenPR)
                        .layoutPriority(1)
                }
            }
        }
    }

    private var metaLine: some View {
        HStack(spacing: 6) {
            Text(commit.shortSha)
                .font(scale.meta.font(design: .monospaced))
                .foregroundColor(shaHovering ? theme.color("accent") : theme.color("fg-faint"))
                .onTapGesture { onCopySHA() }
                .onHover { hovering in
                    shaHovering = hovering
                }
                .pointingHandCursor()
                .help("Click to copy SHA")
                .dragOut { .commitSHA(commit.sha) }
            AuthorAvatar(name: commit.author, initials: commit.authorInitials)
            // A peer's older host leaves out the date and file count.
            if let date = commit.date {
                Text(relativeTime(date))
                    .font(scale.meta.font)
                    .foregroundColor(theme.color("fg-faint"))
            }
            if let files = commit.filesChanged {
                Text("· \(files) file\(files == 1 ? "" : "s")")
                    .font(scale.meta.font)
                    .foregroundColor(theme.color("fg-faint"))
            }
            if shouldShowChangeSummary(additions: commit.insertions, deletions: commit.deletions) {
                Text("+\(commit.insertions)").foregroundColor(theme.color("add"))
                Text("−\(commit.deletions)").foregroundColor(theme.color("del"))
            }
            Spacer(minLength: 0)
            if let indicator = currentPositionIndicator {
                Text(indicator.text)
                    .font(scale.caption.font(weight: .semibold))
                    .foregroundColor(theme.color("accent"))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, scale.space[2])
                    .padding(.vertical, scale.space[0])
                    .background(theme.color("accent").opacity(0.12))
                    .clipShape(Capsule())
                    .accessibilityLabel(indicator.accessibilityLabel)
            }
            if let isExpanded {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(scale.glyphFont)
                    .foregroundColor(theme.color("fg-faint"))
            }
        }
        .font(scale.meta.font(design: .monospaced))
    }

    /// The tag hues are tuned for dark surfaces; on light they are darkened
    /// so the text holds up over its own 14% wash.
    private func tagLabelColor(_ tag: String) -> Color {
        theme.darkMode ? tagColor(tag) : Color.blend(tagColor(tag), .black, t: 0.45)
    }

    private func tagColor(_ tag: String) -> Color {
        switch tag {
        case "feat":     return Color(hex: "61dafb")
        case "fix":      return Color(hex: "cc342d")
        case "perf":     return Color(hex: "e0c33b")
        case "refactor": return Color(hex: "a87fc4")
        case "docs":     return Color(hex: "5a8fc4")
        case "test":     return Color(hex: "7aa86a")
        case "chore":    return Color(hex: "9c7b56")
        case "ci":       return Color(hex: "7a8089")
        case "build":    return Color(hex: "9c8e6e")
        default:         return theme.color("fg-muted")
        }
    }
}
