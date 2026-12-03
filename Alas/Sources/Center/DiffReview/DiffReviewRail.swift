import AppKit
import SwiftUI

enum DiffReviewRailTooltip {
    static func text(for file: DiffReviewFileSummary) -> String {
        file.path
    }
}

/// Open-thread counts per path plus the rail-wide totals, derived in a single
/// pass. The rail evaluates on every review-surface body pass — including the
/// ones a scroll-spy file change triggers mid-fling — so counting per visible
/// row rescanned every thread each time.
struct DiffReviewRailThreadCounts: Equatable {
    private let openByPath: [String: Int]
    let openTotal: Int
    let resolvedTotal: Int

    init(threads: [ReviewThread]) {
        var openByPath: [String: Int] = [:]
        var openTotal = 0
        var resolvedTotal = 0
        for thread in threads {
            if thread.isResolved {
                resolvedTotal += 1
                continue
            }
            guard !thread.isOutdated else { continue }
            openTotal += 1
            if let path = thread.path {
                openByPath[path, default: 0] += 1
            }
        }
        self.openByPath = openByPath
        self.openTotal = openTotal
        self.resolvedTotal = resolvedTotal
    }

    func openCount(forPath path: String) -> Int {
        openByPath[path] ?? 0
    }
}

/// Hides both side panes while the active center tab stays selected, like the VM tab's button.
struct TabMaximize {
    let isMaximized: Bool
    let toggle: () -> Void
}

extension EnvironmentValues {
    @Entry var tabMaximize: TabMaximize? = nil
}

struct DiffReviewRail: View {
    @Environment(\.designScale) private var scale
    @Environment(\.tabMaximize) private var tabMaximize
    let session: DiffReviewSessionModel
    @Binding var selectedFileID: DiffReviewFileID
    @Binding var collapsed: Bool
    var displayControls: DiffReviewDisplayControlBindings? = nil
    var threads: [ReviewThread] = []
    let onSelectFile: (DiffReviewFileID) -> Void

    @Environment(\.theme) private var theme
    @State private var filterQuery = ""
    @State private var onScreenFiles = DiffReviewRailOnScreenFiles()

    init(
        session: DiffReviewSessionModel,
        selectedFileID: Binding<DiffReviewFileID>,
        collapsed: Binding<Bool>,
        displayControls: DiffReviewDisplayControlBindings? = nil,
        threads: [ReviewThread] = [],
        filterQuery: String = "",
        onSelectFile: @escaping (DiffReviewFileID) -> Void
    ) {
        self.session = session
        _selectedFileID = selectedFileID
        _collapsed = collapsed
        self.displayControls = displayControls
        self.threads = threads
        _filterQuery = State(initialValue: filterQuery)
        self.onSelectFile = onSelectFile
    }

    private var filteredSession: DiffReviewSessionModel {
        DiffReviewRailFilter.session(session, matching: filterQuery)
    }

    var body: some View {
        VStack(spacing: 0) {
            if collapsed {
                collapsedBody
            } else {
                expandedBody
            }
        }
        .frame(width: collapsed ? DiffReviewRailMetrics.collapsedWidth : DiffReviewRailMetrics.expandedWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(theme.color("bg-2"))
        .overlay(Rectangle().fill(theme.color("line")).frame(width: 0.5), alignment: .trailing)
    }

    private var expandedBody: some View {
        let visibleSession = filteredSession
        let threadCounts = DiffReviewRailThreadCounts(threads: threads)
        return VStack(spacing: 0) {
            expandedHeader
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: scale.space[0]) {
                        if DiffReviewRailFilter.isActive(filterQuery), visibleSession.files.isEmpty {
                            Text("No matching files")
                                .font(scale.metaFont)
                                .foregroundStyle(theme.color("fg-faint"))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, scale.space[4])
                                .background(
                                    DiffReviewAccessibilityMarker(
                                        identifier: "diff-review-rail-filter-empty",
                                        label: "No matching files"
                                    )
                                )
                        } else {
                            ForEach(DiffReviewRailRows.rows(for: visibleSession)) { row in
                                expandedRow(row, threadCounts: threadCounts)
                            }
                        }
                    }
                    .padding(.horizontal, scale.space[2])
                    .padding(.vertical, scale.space[2])
                }
                .onAppear {
                    proxy.scrollTo(selectedFileID.rawValue, anchor: .center)
                }
                .onChange(of: selectedFileID) { _, id in
                    scrollToSelection(id, using: proxy)
                }
            }
            if threadCounts.openTotal > 0 || threadCounts.resolvedTotal > 0 {
                threadSummaryStrip(threadCounts)
            }
        }
    }

    private func threadSummaryStrip(_ counts: DiffReviewRailThreadCounts) -> some View {
        HStack(spacing: scale.space[1]) {
            Image(systemName: "bubble.left")
                .font(scale.captionFont)
                .foregroundColor(theme.color("fg-faint"))
            Text(Self.threadSummaryLabel(counts))
                .font(.caption)
                .foregroundColor(theme.color("fg-muted"))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[2])
        .background(theme.color("bg-2"))
        .overlay(Rectangle().fill(theme.color("line")).frame(height: 0.5), alignment: .top)
    }

    private static func threadSummaryLabel(_ counts: DiffReviewRailThreadCounts) -> String {
        switch (counts.openTotal, counts.resolvedTotal) {
        case (let o, 0):
            return "\(o) open"
        case (0, let r):
            return "\(r) resolved"
        case (let o, let r):
            return "\(o) open · \(r) resolved"
        }
    }

    private var collapsedBody: some View {
        let visibleFiles = filteredSession.files
        return VStack(spacing: scale.space[2]) {
            collapseButton
                .padding(.top, scale.space[2])
            maximizeButton
            Divider()
                .overlay(theme.color("line"))
                .padding(.horizontal, scale.space[2])
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: scale.space[2]) {
                        ForEach(visibleFiles) { file in
                            collapsedMarker(for: file)
                                .id(file.id.rawValue)
                                .trackingRailVisibility(of: file.id, in: onScreenFiles)
                        }
                    }
                    .padding(.vertical, scale.space[1])
                }
                .onAppear {
                    proxy.scrollTo(selectedFileID.rawValue, anchor: .center)
                }
                .onChange(of: selectedFileID) { _, id in
                    scrollToSelection(id, using: proxy)
                }
            }
        }
    }

    /// The scroll spy moves the selection each time the review crosses a
    /// file boundary, so the rail only scrolls when the new row is out of
    /// view, and never animates: a SwiftUI scroll animation here competes
    /// with the review's own scrolling on the main thread.
    private func scrollToSelection(_ id: DiffReviewFileID, using proxy: ScrollViewProxy) {
        guard !onScreenFiles.contains(id) else { return }
        proxy.scrollTo(id.rawValue, anchor: .center)
    }

    private var expandedHeader: some View {
        VStack(alignment: .leading, spacing: scale.space[3]) {
            HStack(spacing: scale.space[3]) {
                VStack(alignment: .leading, spacing: scale.space[1]) {
                    Text("\(session.fileCount) changed \(session.fileCount == 1 ? "file" : "files")")
                        .font(scale.meta.font(weight: .semibold))
                        .foregroundColor(theme.color("fg"))
                        .lineLimit(1)
                    HStack(spacing: scale.space[2]) {
                        Text("+\(session.totalAdditions)")
                            .foregroundColor(theme.color("add"))
                        Text("-\(session.totalDeletions)")
                            .foregroundColor(theme.color("del"))
                    }
                    .font(scale.meta.font(weight: .medium, design: .monospaced))
                }
                Spacer(minLength: 8)
                maximizeButton
                collapseButton
            }

            if let displayControls {
                DiffReviewDisplayControls(bindings: displayControls)
            }

            DiffReviewRailFilterField(text: $filterQuery)
        }
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[3])
        .background(theme.color("bg-2"))
        .overlay(Rectangle().fill(theme.color("line")).frame(height: 0.5), alignment: .bottom)
    }

    @ViewBuilder
    private var maximizeButton: some View {
        if let tabMaximize {
            let maximized = tabMaximize.isMaximized
            Button(action: tabMaximize.toggle) {
                Image(systemName: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(scale.meta.font(weight: .medium))
                    .foregroundColor(theme.color("fg-muted"))
                    .frame(width: 26, height: 24)
                    .background(theme.color("bg-3"))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
            }
            .buttonStyle(.plain)
            .help(maximized ? "Show sidebars" : "Hide sidebars")
            .accessibilityIdentifier("diff-review-rail-maximize-toggle")
        }
    }

    private var collapseButton: some View {
        Button {
            collapsed.toggle()
        } label: {
            Image(systemName: collapsed ? "sidebar.left" : "sidebar.leading")
                .font(scale.meta.font(weight: .medium))
                .foregroundColor(theme.color("fg-muted"))
                .frame(width: 26, height: 24)
                .background(theme.color("bg-3"))
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
        }
        .buttonStyle(.plain)
        .help(collapsed ? "Expand file rail" : "Collapse file rail")
        .accessibilityIdentifier("diff-review-rail-collapse-toggle")
    }

    @ViewBuilder
    private func expandedRow(
        _ row: DiffReviewRailRow,
        threadCounts: DiffReviewRailThreadCounts
    ) -> some View {
        switch row.kind {
        case let .sourceHeader(id, title, fileCount):
            sourceHeader(id: id, title: title, fileCount: fileCount)
        case let .directory(name, depth):
            directoryRow(name: name, depth: depth)
        case let .file(file, depth, name):
            fileRow(file, depth: depth, name: name, threadCounts: threadCounts)
        case .divider:
            Divider()
                .overlay(theme.color("line"))
                .padding(.vertical, scale.space[2])
        }
    }

    private func sourceHeader(id: String, title: String, fileCount: Int) -> some View {
        HStack(spacing: scale.space[2]) {
            Text(title.uppercased())
                .font(scale.caption.font(weight: .semibold))
                .foregroundColor(theme.color("fg-dim"))
            Spacer()
            Text("\(fileCount)")
                .font(scale.caption.font(weight: .semibold, design: .monospaced))
                .foregroundColor(theme.color("fg-faint"))
        }
        .padding(.horizontal, scale.space[1])
        .padding(.top, scale.space[2])
        .padding(.bottom, scale.space[1])
        .accessibilityIdentifier("diff-review-rail-source-\(id)")
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-rail-source-\(id)",
                label: title
            )
        )
    }

    private func directoryRow(name: String, depth: Int) -> some View {
        HStack(spacing: scale.space[1]) {
            Image(systemName: "folder")
                .font(scale.captionFont)
                .foregroundColor(theme.color("fg-faint"))
                .frame(width: 13)
            Text(name)
                .font(scale.meta.font(weight: .medium))
                .foregroundColor(theme.color("fg-dim"))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.leading, CGFloat(depth) * DiffReviewRailSelectedRowStyle.fileDepthIndent + 4)
        .frame(height: 22)
    }

    private func fileRow(
        _ file: DiffReviewFileSummary,
        depth: Int,
        name: String,
        threadCounts: DiffReviewRailThreadCounts
    ) -> some View {
        // Equatable so a selection change, which the scroll spy makes a few
        // times a second while the review scrolls, re-renders only the two
        // rows whose highlight flips instead of every row's platform views.
        DiffReviewRailFileRow(
            file: file,
            depth: depth,
            name: name,
            openThreadCount: threadCounts.openCount(forPath: file.path),
            isSelected: selectedFileID == file.id,
            theme: theme
        ) {
            selectedFileID = file.id
            onSelectFile(file.id)
        }
        .equatable()
        .trackingRailVisibility(of: file.id, in: onScreenFiles)
    }

    private func collapsedMarker(for file: DiffReviewFileSummary) -> some View {
        let selected = selectedFileID == file.id
        return Button {
            selectedFileID = file.id
            onSelectFile(file.id)
        } label: {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(selected ? theme.color(DiffReviewRailSelectedRowStyle.backgroundToken) : theme.color("bg-3"))
                    .frame(width: 28, height: 26)
                Rectangle()
                    .fill(selected ? theme.color("accent") : Color.clear)
                    .frame(
                        width: DiffReviewRailSelectedRowStyle.accentRailWidth,
                        height: DiffReviewRailSelectedRowStyle.accentRailHeight
                    )
                    .cornerRadius(DiffReviewRailSelectedRowStyle.accentRailCornerRadius)
                    .offset(x: DiffReviewRailSelectedRowStyle.accentRailXOffset)
                Text(file.status.glyph)
                    .font(scale.meta.font(weight: .semibold, design: .monospaced))
                    .foregroundColor(selected ? theme.color("fg") : statusColor(file.status))
                    .frame(width: 28, height: 26)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("diff-review-rail-marker-\(file.id.rawValue)")
        .background(
            ZStack {
                DiffReviewAccessibilityMarker(
                    identifier: "diff-review-rail-marker-\(file.id.rawValue)",
                    label: file.path
                )
                DiffReviewAccessibilityMarker(
                    identifier: "diff-review-rail-marker-scroll-id-\(file.id.rawValue)",
                    label: file.id.rawValue
                )
                if selected {
                    DiffReviewAccessibilityMarker(
                        identifier: "diff-review-rail-marker-selected-\(file.id.rawValue)",
                        label: file.path
                    )
                }
            }
        )
        .help(DiffReviewRailTooltip.text(for: file))
    }

    private func statusColor(_ status: DiffReviewFileStatus) -> Color {
        switch status {
        case .added:
            theme.color("add")
        case .deleted:
            theme.color("del")
        case .renamed, .copied:
            theme.color("accent")
        case .conflicted:
            theme.color("warn")
        case .modified, .unknown:
            theme.color("fg-dim")
        }
    }
}

/// Which rail rows are on screen. A reference type so that rows reporting
/// their visibility while the rail scrolls don't re-render the rail.
@MainActor
private final class DiffReviewRailOnScreenFiles {
    private var ids: Set<DiffReviewFileID> = []

    func contains(_ id: DiffReviewFileID) -> Bool { ids.contains(id) }

    func set(_ id: DiffReviewFileID, visible: Bool) {
        if visible { ids.insert(id) } else { ids.remove(id) }
    }
}

private extension View {
    func trackingRailVisibility(of id: DiffReviewFileID, in onScreenFiles: DiffReviewRailOnScreenFiles) -> some View {
        onScrollVisibilityChange(threshold: 0.9) { visible in
            onScreenFiles.set(id, visible: visible)
        }
        .onDisappear { onScreenFiles.set(id, visible: false) }
    }
}

private struct DiffReviewRailFileRow: View, Equatable {
    @Environment(\.designScale) private var scale
    let file: DiffReviewFileSummary
    let depth: Int
    let name: String
    let openThreadCount: Int
    let isSelected: Bool
    let theme: Theme
    let select: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.file == rhs.file && lhs.depth == rhs.depth && lhs.name == rhs.name
            && lhs.openThreadCount == rhs.openThreadCount && lhs.isSelected == rhs.isSelected
            && lhs.theme == rhs.theme
    }

    var body: some View {
        Button(action: select) {
            HStack(spacing: scale.space[2]) {
                FileTypeIconView(filename: name, size: 16)
                    .frame(width: 16, height: 16)
                    .background(
                        DiffReviewAccessibilityMarker(
                            identifier: "diff-review-rail-row-icon-\(file.id.rawValue)",
                            label: name
                        )
                    )
                ReviewDraftCommentActionPressMarker(
                    identifier: "diff-review-rail-row-\(file.id.rawValue)",
                    label: file.path,
                    action: select
                )
                .frame(width: 1, height: 1)
                VStack(alignment: .leading, spacing: scale.space[0]) {
                    Text(name)
                        .font(scale.meta.font(weight: .medium))
                        .foregroundColor(isSelected ? theme.color("fg") : theme.color("fg-muted"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let directory = file.directory {
                        Text(directory)
                            .font(scale.caption.font(weight: .regular))
                            .foregroundColor(theme.color("fg-faint"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                if openThreadCount > 0 {
                    threadBadge(openThreadCount)
                }
                changeSummary(file)
            }
            .padding(
                .leading,
                CGFloat(depth) * DiffReviewRailSelectedRowStyle.fileDepthIndent
                    + DiffReviewRailSelectedRowStyle.contentLeadingPadding
            )
            .padding(.trailing, scale.space[2])
            .frame(height: 34)
            .background(alignment: .leading) {
                if isSelected {
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: DiffReviewRailSelectedRowStyle.cornerRadius)
                            .fill(theme.color(DiffReviewRailSelectedRowStyle.backgroundToken))
                        Rectangle()
                            .fill(theme.color("accent"))
                            .frame(
                                width: DiffReviewRailSelectedRowStyle.accentRailWidth,
                                height: DiffReviewRailSelectedRowStyle.accentRailHeight
                            )
                            .cornerRadius(DiffReviewRailSelectedRowStyle.accentRailCornerRadius)
                            .offset(x: DiffReviewRailSelectedRowStyle.accentRailXOffset)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .id(file.id.rawValue)
        .accessibilityIdentifier("diff-review-rail-row-\(file.id.rawValue)")
        .background(
            ZStack {
                DiffReviewAccessibilityMarker(
                    identifier: "diff-review-rail-row-\(file.id.rawValue)",
                    label: file.path
                )
                DiffReviewAccessibilityMarker(
                    identifier: "diff-review-rail-row-scroll-id-\(file.id.rawValue)",
                    label: file.id.rawValue
                )
                if isSelected {
                    DiffReviewAccessibilityMarker(
                        identifier: "diff-review-rail-row-selected-\(file.id.rawValue)",
                        label: file.path
                    )
                }
            }
        )
        .help(DiffReviewRailTooltip.text(for: file))
    }

    private func threadBadge(_ count: Int) -> some View {
        Label("\(count)", systemImage: "bubble.left")
            .font(scale.captionFont)
            .foregroundColor(theme.color("fg-muted"))
            .labelStyle(ThreadBadgeLabelStyle())
    }

    private func changeSummary(_ file: DiffReviewFileSummary) -> some View {
        HStack(spacing: scale.space[1]) {
            if file.additions > 0 {
                Text("+\(file.additions)")
                    .foregroundColor(theme.color("add"))
            }
            if file.deletions > 0 {
                Text("-\(file.deletions)")
                    .foregroundColor(theme.color("del"))
            }
        }
        .font(scale.caption.font(design: .monospaced))
    }
}

private struct DiffReviewRailFilterField: View {
    @Environment(\.designScale) private var scale
    @Binding var text: String

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: scale.space[2]) {
            Image(systemName: "magnifyingglass")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-dim"))
                .accessibilityHidden(true)
            TextField("Filter files…", text: $text)
                .textFieldStyle(.plain)
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg"))
                .autocorrectionDisabled(true)
                .accessibilityIdentifier("diff-review-rail-filter-field")
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(scale.metaFont)
                        .foregroundStyle(theme.color("fg-faint"))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear file filter")
                .background(
                    DiffReviewAccessibilityMarker(
                        identifier: "diff-review-rail-filter-clear",
                        label: "Clear file filter"
                    )
                )
            }
        }
        .padding(.horizontal, scale.space[2])
        .frame(height: 26)
        .background(theme.color("bg-1"))
        .overlay(
            RoundedRectangle(cornerRadius: scale.radius.medium)
                .strokeBorder(theme.color("line"), lineWidth: 0.5)
        )
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: scale.radius.medium))
    }
}

struct ThreadBadgeLabelStyle: LabelStyle {
    @Environment(\.designScale) private var scale
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: scale.space[0]) {
            configuration.icon
            configuration.title
        }
    }
}

enum DiffReviewRailSelectedRowStyle {
    static let backgroundToken = "bg-4"
    static let accentRailWidth: CGFloat = 3
    static let accentRailHeight: CGFloat = 14
    static let accentRailCornerRadius: CGFloat = 2
    static let accentRailXOffset: CGFloat = 2
    static let cornerRadius: CGFloat = 6
    static let fileDepthIndent: CGFloat = 6
    static let contentLeadingPadding: CGFloat = 6
}

struct DiffReviewDisplayControlBindings {
    let layoutMode: Binding<DiffLayoutMode>
    let wrapLines: Binding<Bool>
    let showWhitespace: Binding<Bool>
}

struct DiffReviewDisplayControls: View {
    @Environment(\.designScale) private var scale
    let bindings: DiffReviewDisplayControlBindings

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: scale.space[2]) {
            layoutSwitcher
            controlButton(
                identifier: "diff-review-wrap-toggle",
                systemName: bindings.wrapLines.wrappedValue ? "text.justify.left" : "text.alignleft",
                tooltip: "Wrap lines",
                isActive: bindings.wrapLines.wrappedValue
            ) {
                bindings.wrapLines.wrappedValue.toggle()
            }
            controlButton(
                identifier: "diff-review-whitespace-toggle",
                systemName: "paragraphsign",
                tooltip: "Show whitespace",
                isActive: bindings.showWhitespace.wrappedValue
            ) {
                bindings.showWhitespace.wrappedValue.toggle()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-display-controls",
                label: "Diff display controls"
            )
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
        let active = bindings.layoutMode.wrappedValue == mode
        return Button {
            bindings.layoutMode.wrappedValue = mode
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
        .background(
            DiffReviewAccessibilityMarker(
                identifier: "diff-review-layout-\(mode.rawValue)",
                label: mode.title
            )
        )
    }

    private func controlButton(
        identifier: String,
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
        .background(
            DiffReviewAccessibilityMarker(
                identifier: identifier,
                label: tooltip
            )
        )
    }
}

struct DiffReviewAccessibilityMarker: NSViewRepresentable {
    let identifier: String
    var label: String? = nil

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityLabel(label)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityLabel(label)
    }
}
