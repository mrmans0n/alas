import SwiftUI

struct ChangedRow: View {
    let file: ChangedFile
    let fileContextTarget: FileContextMenuTarget
    var depth: Int = 0
    let onSelect: () -> Void
    var onStage: (() -> Void)? = nil
    var stageState: StageChip.DisplayState? = nil
    var displayAdd: Int? = nil
    var displayDel: Int? = nil
    var onStageEntries: (() -> Void)? = nil
    var onUnstageEntries: (() -> Void)? = nil
    var onOpenFile:       (() -> Void)? = nil
    var onCopyRelative:   (() -> Void)? = nil
    var onCopyFull:       (() -> Void)? = nil
    var onViewStagedChanges: (() -> Void)? = nil
    var onViewUnstagedChanges: (() -> Void)? = nil
    var onCopyDiff:       (() -> Void)? = nil
    var onViewAtHEAD:     (() -> Void)? = nil
    var onCompareWithHEAD: (() -> Void)? = nil
    var onFileHistory:    (() -> Void)? = nil
    var onDiscard:        (() -> Void)? = nil
    var openFileEnabled:  Bool = true
    var viewAtHEADEnabled: Bool = true
    var ignoreMenu:       AnyView? = nil
    var dragPayload: (() -> DragOutPayload?)? = nil
    /// Peer rows: open and copy only. No diff copy, stage or discard, which
    /// have no peer endpoints.
    var readOnly: Bool = false
    var pluginCommands: [PluginCommandItem] = []
    var onRunPluginCommand: (PluginCommandItem) -> Void = { _ in }
    var pluginDecorations: [PluginDecorationItem] = []
    var onRunPluginDecoration: (PluginDecorationItem) -> Void = { _ in }
    @Environment(\.theme) var theme
    @Environment(\.designScale) private var scale

    nonisolated static func rowLeadingPadding(depth: Int) -> CGFloat {
        12 + CGFloat(depth * 14)
    }

    /// As wide as a typical short deletion count ("−999"), right-aligned;
    /// a longer one just widens its own row.
    private func deletionColumn(_ text: String) -> some View {
        ZStack(alignment: .trailing) {
            Text("−999").hidden()
            Text(text).foregroundColor(theme.color("del"))
        }
        .accessibilityHidden(text.isEmpty)
    }

    var body: some View {
        let basename = file.path.split(separator: "/").last.map(String.init) ?? file.path
        let add = displayAdd ?? file.add
        let del = displayDel ?? file.del
        let resolvedStageState = stageState ?? (file.stage == .staged ? .staged : .unstaged)
        return Button(action: onSelect) {
            HStack(spacing: 6) {
                if onStage != nil || stageState != nil {
                    StageChip(state: resolvedStageState, action: onStage)
                }
                HStack(spacing: 6) {
                    FileTypeIconView(filename: basename, size: 18)
                    Text(basename)
                        .font(scale.body.font)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    PluginDecorationBadges(items: pluginDecorations, run: onRunPluginDecoration)
                }
                .contentShape(Rectangle())
                Spacer()
                // A fixed gutter keeps the status letter from reading as part
                // of the counts.
                HStack(spacing: scale.space[2]) {
                    // The − figure sits in a fixed column, so counts end on one
                    // edge down the list. Rows without counts reserve nothing.
                    if add > 0 || del > 0 {
                        HStack(spacing: scale.space[1]) {
                            if add > 0 { Text("+" + WorktreeRowPresentation.compactCount(add)).foregroundColor(theme.color("add")) }
                            deletionColumn(del > 0 ? "−" + WorktreeRowPresentation.compactCount(del) : "")
                        }
                        .fixedSize()
                        .help("\(add) lines added, \(del) lines deleted")
                    }
                    StatusBadge(status: file.status)
                }
            }
            .font(scale.meta.font(design: .monospaced))
            .padding(.leading, Self.rowLeadingPadding(depth: depth))
            .padding(.trailing, scale.space[3])
            .padding(.vertical, scale.space[1])
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if readOnly {
                FileContextMenuActions(
                    configuration: .readOnlyFile(kind: .file),
                    onOpenInAlas: onOpenFile,
                    onFileHistory: onFileHistory,
                    onCopyRelativePath: onCopyRelative,
                    onCopyFullPath: onCopyFull
                )
                if onViewStagedChanges != nil || onViewUnstagedChanges != nil {
                    Divider()
                    if let onViewStagedChanges {
                        Button("View Staged Changes") { onViewStagedChanges() }
                    }
                    if let onViewUnstagedChanges {
                        Button("View Unstaged Changes") { onViewUnstagedChanges() }
                    }
                }
                // Copying a patch changes nothing, so a read-only row offers it too.
                if let onCopyDiff {
                    Divider()
                    Button("Copy Diff") { onCopyDiff() }
                }
            } else {
                FileContextMenuActions(
                    configuration: workingTreeMenu,
                    onOpenInAlas: onOpenFile,
                    openInAlasEnabled: openFileEnabled,
                    onViewAtHEAD: onViewAtHEAD,
                    viewAtHEADEnabled: viewAtHEADEnabled,
                    onCompareWithHEAD: onCompareWithHEAD,
                    onFileHistory: onFileHistory,
                    onCopyRelativePath: onCopyRelative,
                    onCopyFullPath: onCopyFull
                )
                if onViewStagedChanges != nil || onViewUnstagedChanges != nil {
                    Divider()
                    if let onViewStagedChanges {
                        Button("View Staged Changes") { onViewStagedChanges() }
                    }
                    if let onViewUnstagedChanges {
                        Button("View Unstaged Changes") { onViewUnstagedChanges() }
                    }
                }
                Divider()
                if let onCopyDiff {
                    Button("Copy Diff") { onCopyDiff() }
                    Divider()
                }
                if onStageEntries != nil || onUnstageEntries != nil {
                    if let onStageEntries {
                        Button("Stage") { onStageEntries() }
                    }
                    if let onUnstageEntries {
                        Button("Unstage") { onUnstageEntries() }
                    }
                } else if onStage != nil {
                    Button(file.stage == .staged ? "Unstage" : "Stage") { onStage?() }
                }
                Button("Discard Changes…", role: .destructive) { onDiscard?() }
                if let ignoreMenu {
                    Divider()
                    ignoreMenu
                }
            }
            if !pluginCommands.isEmpty {
                Divider()
                PluginCommandButtons(items: pluginCommands, run: onRunPluginCommand)
            }
        }
        .dragOut { dragPayload?() }
    }
}

extension ChangedRow {
    /// The working-tree menu without the HEAD actions nothing handles, as on
    /// a peer's worktree.
    fileprivate var workingTreeMenu: FileContextMenuConfiguration {
        let menu = FileContextMenuConfiguration.workingTreeFile(target: fileContextTarget)
        return FileContextMenuConfiguration(target: menu.target, actions: menu.actions.filter { action in
            switch action {
            case .viewAtHEAD: onViewAtHEAD != nil
            case .compareWithHEAD: onCompareWithHEAD != nil
            case .fileHistory: onFileHistory != nil
            default: true
            }
        })
    }
}

struct StatusBadge: View {
    let status: String
    @Environment(\.theme) var theme
    @Environment(\.designScale) private var scale
    var body: some View {
        Text(status)
            .font(scale.caption.font(weight: .bold))
            .padding(.horizontal, scale.space[1])
            .background(badgeBg)
            .foregroundColor(badgeFg)
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
    }
    private var badgeBg: Color {
        switch status {
        case "A": return theme.color("add").opacity(0.18)
        case "D": return theme.color("del").opacity(0.18)
        case "R": return theme.color("info").opacity(0.18)
        case "U": return theme.color("warn").opacity(0.20)
        default:  return theme.color("mod").opacity(0.20)
        }
    }
    private var badgeFg: Color {
        switch status {
        case "A": return theme.color("add")
        case "D": return theme.color("del")
        case "R": return theme.color("info")
        case "U": return theme.color("warn")
        default:  return theme.color("mod")
        }
    }
}
