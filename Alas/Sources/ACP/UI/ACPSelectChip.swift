import AppKit
import SwiftUI

/// Styled chip + custom popover dropdown used for the composer's model and
/// mode pickers. Shows a label and chevron; tapping opens a popover with
/// optional search (auto-shown when items > 5) and a list of rows. Mirrors
/// the design's `chat-model` button visual.
struct ACPSelectChip: View {
    enum Icon: Equatable {
        case system(String)
        /// Full-color artwork, such as an agent logo; drawn untinted.
        case image(NSImage)
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let name: String
        let description: String?
        /// Shown before the name: mode symbols in the composer, agent logos
        /// in agent chips. Absent for model and option chips.
        var icon: Icon? = nil
        /// A short note after the name, such as "Recommended".
        var badge: String? = nil
        /// Where a model row stands in its agent's curation; nil on rows that
        /// aren't models (an "Agent default" row) and on every non-model chip.
        var curation: Curation? = nil

        enum Curation: Equatable { case pinned, listed, hidden }
    }

    let label: String
    let placeholder: String
    let accent: Color
    let items: [Item]
    let selectedId: String?
    let searchDescriptions: Bool
    let searchIdentifiers: Bool
    let fillsWidth: Bool
    /// Drawn on the chip when the selected item carries no icon of its own.
    var fallbackIcon: Icon? = nil
    let onSelect: (Item) -> Void
    /// Pin, hide and manage actions for a model chip's rows. Nil hides them,
    /// as on a peer's composer, which shows the host's curation as it is.
    var curationActions: CurationActions? = nil

    struct CurationActions {
        let pin: (Item) -> Void
        let unpin: (Item) -> Void
        let hide: (Item) -> Void
        let show: (Item) -> Void
        /// False when hiding the row would leave nothing visible.
        let canHide: (Item) -> Bool
        /// Points Settings at this agent's models; the chip opens the window.
        let requestSettings: () -> Void
    }

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @Environment(\.openWindow) private var openWindow
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            // Matches Anthropic's `.chat-model` chip in the Alas design
            // handoff: dark accent-tinted fill, 0.75px accent-colored
            // outline at low opacity, accent-tinted (not white) text.
            // Outline-on-fill, not a solid bright pill.
            HStack(spacing: ACPSelectChipMetrics.labelChevronSpacing) {
                if let icon = items.first(where: { $0.id == selectedId })?.icon ?? fallbackIcon {
                    Self.iconView(icon, symbolFont: scale.glyphFont, accent: accent)
                }
                Text(label.isEmpty ? placeholder : label)
                    .font(scale.meta.font(weight: .medium))
                    .foregroundStyle(Self.labelForeground(accent: accent, theme: theme))
                    .lineLimit(1)
                if fillsWidth { Spacer(minLength: 0) }
                Image(systemName: "chevron.down")
                    .font(scale.glyph.font(weight: .bold))
                    .foregroundStyle(accent)
            }
            .padding(.horizontal, scale.space[2])
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .fill(accent.opacity(Self.fillOpacity(darkMode: theme.darkMode)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: scale.radius.medium)
                    .strokeBorder(accent.opacity(theme.darkMode ? 0.45 : 0.30), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .disabled(items.isEmpty)
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            DropdownPanel(
                items: items,
                selectedId: selectedId,
                accent: accent,
                searchDescriptions: searchDescriptions,
                searchIdentifiers: searchIdentifiers,
                curationActions: curationActions,
                onSelect: { item in
                    onSelect(item)
                    showPopover = false
                },
                onManage: {
                    curationActions?.requestSettings()
                    openWindow(id: "settings")
                    showPopover = false
                }
            )
            .environment(\.theme, theme)
            .environment(\.designScale, scale)
        }
    }

    @ViewBuilder
    static func iconView(_ icon: Icon, symbolFont: Font, accent: Color) -> some View {
        switch icon {
        case .system(let name):
            Image(systemName: name)
                .font(symbolFont)
                .foregroundStyle(accent)
        case .image(let image):
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 14, height: 14)
        }
    }

    /// Case-insensitive substring filter used by the dropdown. Model pickers
    /// disable hidden metadata matching so invisible ids/descriptions do not
    /// keep display-name misses in the result list.
    static func filteredItems(
        _ items: [Item],
        query: String,
        searchDescriptions: Bool = true,
        searchIdentifiers: Bool = true
    ) -> [Item] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return items }
        return items.filter {
            $0.name.lowercased().contains(q)
                || (searchIdentifiers && $0.id.lowercased().contains(q))
                || (searchDescriptions && ($0.description?.lowercased().contains(q) ?? false))
        }
    }

    struct Sections: Equatable {
        var listed: [Item]
        var hidden: [Item]
        var rows: [Item] { listed + hidden }
    }

    /// The rows the dropdown lists. Hidden rows other than the selected one
    /// leave the list, and come back below it when a search matches them.
    /// Duplicate ids keep the first: agent-supplied lists aren't validated,
    /// and duplicate SwiftUI ids are undefined behavior.
    static func sections(
        _ items: [Item],
        query: String,
        selectedId: String?,
        searchDescriptions: Bool = true,
        searchIdentifiers: Bool = true
    ) -> Sections {
        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.id).inserted }
        let setAside: (Item) -> Bool = { $0.curation == .hidden && $0.id != selectedId }
        let listed = filteredItems(unique.filter { !setAside($0) }, query: query,
                                   searchDescriptions: searchDescriptions, searchIdentifiers: searchIdentifiers)
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hidden = searching
            ? filteredItems(unique.filter(setAside), query: query,
                            searchDescriptions: searchDescriptions, searchIdentifiers: searchIdentifiers)
            : []
        return Sections(listed: listed, hidden: hidden)
    }

    /// On a light page a strong tint of a dark accent reads as mud, so the
    /// fill is lighter there; the hue stays.
    static func fillOpacity(darkMode: Bool) -> Double {
        darkMode ? 0.18 : 0.10
    }

    static func labelForeground(accent: Color, theme: Theme) -> Color {
        if theme.darkMode {
            return Color.blend(accent, .white, t: 0.55)
        }

        let chipBackground = Color.composited(accent, alpha: fillOpacity(darkMode: false), over: theme.color("bg-1"))
        let minimumContrast = 4.5
        let preferredBlend = Color.blend(accent, .black, t: 0.30)
        if Color.contrastRatio(preferredBlend, chipBackground) >= minimumContrast {
            return preferredBlend
        }

        var lower = 0.30
        var upper = 1.0
        for _ in 0..<12 {
            let midpoint = (lower + upper) / 2
            let candidate = Color.blend(accent, .black, t: midpoint)
            if Color.contrastRatio(candidate, chipBackground) >= minimumContrast {
                upper = midpoint
            } else {
                lower = midpoint
            }
        }
        return Color.blend(accent, .black, t: upper)
    }
}

enum ACPSelectChipMetrics {
    static let labelChevronSpacing: CGFloat = 5
    static let leadingIndicatorDiameter: CGFloat = 0
}

/// Popover content: optional search field + scrollable list.
private struct DropdownPanel: View {
    let items: [ACPSelectChip.Item]
    let selectedId: String?
    let accent: Color
    let searchDescriptions: Bool
    let searchIdentifiers: Bool
    let curationActions: ACPSelectChip.CurationActions?
    let onSelect: (ACPSelectChip.Item) -> Void
    let onManage: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var query: String = ""
    @State private var highlight: Int = 0
    /// Bumps only on keyboard navigation. The scroll tracker watches
    /// this — NOT `highlight` — so hovering with the mouse can update
    /// the row tint without scrolling the list. The previous setup made
    /// hover → highlight → scroll → cursor over new row → loop, which
    /// produced the jumpy feel.
    @State private var keyboardScrollTick: Int = 0
    @FocusState private var searchFocused: Bool

    private var showSearch: Bool { items.count > 5 }

    private var sections: ACPSelectChip.Sections {
        ACPSelectChip.sections(items, query: query, selectedId: selectedId,
                               searchDescriptions: searchDescriptions, searchIdentifiers: searchIdentifiers)
    }

    /// Every row in display order: arrow keys walk across both sections.
    private var filtered: [ACPSelectChip.Item] { sections.rows }

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if showSearch {
                searchBar
                Divider()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        let sections = self.sections
                        let firstPinned = isSearching ? nil : sections.listed.firstIndex { $0.curation == .pinned }
                        let lastPinned = isSearching ? nil : sections.listed.lastIndex { $0.curation == .pinned }
                        ForEach(Array(sections.listed.enumerated()), id: \.element.id) { idx, item in
                            if idx == firstPinned { sectionHeader("Pinned") }
                            row(idx: idx, item: item)
                                // Data-based id, not the row position: a
                                // positional id freezes LazyVStack rows against
                                // the substring filter shrinking the list.
                                .id(item.id)
                            if idx == lastPinned, idx < sections.listed.count - 1 {
                                Divider().padding(.vertical, scale.space[1])
                            }
                        }
                        if !sections.hidden.isEmpty {
                            sectionHeader("Hidden")
                            ForEach(Array(sections.hidden.enumerated()), id: \.element.id) { offset, item in
                                row(idx: sections.listed.count + offset, item: item).id(item.id)
                            }
                        }
                        if sections.rows.isEmpty {
                            Text("No matches")
                                .font(scale.metaFont)
                                .foregroundStyle(theme.color("fg-faint"))
                                .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[3])
                        }
                    }
                    .padding(.vertical, scale.space[1])
                }
                .onChange(of: keyboardScrollTick) { _, _ in
                    let items = filtered
                    guard items.indices.contains(highlight) else { return }
                    withAnimation(.easeOut(duration: 0.10)) {
                        proxy.scrollTo(items[highlight].id, anchor: .center)
                    }
                }
            }
            if curationActions != nil {
                Divider()
                footer
            }
        }
        .frame(width: 280)
        .frame(maxHeight: 260)
        .background(theme.color("bg-1"))
        .onKeyPress { press in
            switch press.key {
            case .upArrow:
                highlight = max(0, highlight - 1)
                keyboardScrollTick &+= 1
                return .handled
            case .downArrow:
                highlight = min(max(0, filtered.count - 1), highlight + 1)
                keyboardScrollTick &+= 1
                return .handled
            case .return:
                let items = filtered
                if items.indices.contains(highlight) {
                    let item = items[highlight]
                    // SwiftUI handles Return during a view update. The selection
                    // can publish session changes, so commit after the key event.
                    DispatchQueue.main.async { onSelect(item) }
                }
                return .handled
            default:
                return .ignored
            }
        }
        .onAppear {
            searchFocused = showSearch
            // Seed the highlight at the currently selected item so ↑↓
            // (and the visible row tint) starts where the user is now,
            // not at index 0.
            if let selectedId,
               let idx = filtered.firstIndex(where: { $0.id == selectedId }) {
                highlight = idx
                keyboardScrollTick &+= 1
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(scale.metaFont)
                .foregroundStyle(theme.color("fg-faint"))
            TextField("Search…", text: $query)
                .textFieldStyle(.plain)
                .font(scale.metaFont)
                .focused($searchFocused)
                .onChange(of: query) { _, _ in highlight = 0 }
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
        .background(theme.color("bg-0").opacity(0.6))
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(scale.caption.font(weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(theme.color("fg-faint"))
            .padding(.horizontal, scale.space[3]).padding(.top, scale.space[2]).padding(.bottom, scale.space[1])
    }

    private var footer: some View {
        let hiddenCount = items.filter { $0.curation == .hidden && $0.id != selectedId }.count
        return HStack(spacing: scale.space[2]) {
            if hiddenCount > 0 {
                Text("\(hiddenCount) hidden")
                    .font(scale.metaFont)
                    .foregroundStyle(theme.color("fg-faint"))
            }
            Spacer(minLength: 0)
            Button("Manage models…", action: onManage)
                .buttonStyle(.plain)
                .font(scale.metaFont)
                .foregroundStyle(accent)
        }
        .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
    }

    /// Star and hide for a listed row, Show for a hidden one. Drawn over the
    /// row's button, not inside it, so the clicks reach them.
    @ViewBuilder
    private func curationButtons(_ item: ACPSelectChip.Item) -> some View {
        if let actions = curationActions, let curation = item.curation {
            HStack(spacing: scale.space[2]) {
                switch curation {
                case .hidden:
                    Button("Show") { actions.show(item) }
                        .foregroundStyle(accent)
                case .pinned, .listed:
                    let pinned = curation == .pinned
                    Button { pinned ? actions.unpin(item) : actions.pin(item) } label: {
                        Image(systemName: pinned ? "star.fill" : "star")
                            .foregroundStyle(pinned ? accent : theme.color("fg-dim"))
                    }
                    .help(pinned ? "Unpin" : "Pin to the top")
                    Button { actions.hide(item) } label: {
                        Image(systemName: "eye.slash").foregroundStyle(theme.color("fg-dim"))
                    }
                    .disabled(!actions.canHide(item))
                    .help("Hide from the model list")
                }
            }
            .buttonStyle(.plain)
            .font(scale.caption.font(weight: .semibold))
            .padding(.trailing, scale.space[3])
        }
    }

    @ViewBuilder
    private func curationMenu(_ item: ACPSelectChip.Item) -> some View {
        if let actions = curationActions, let curation = item.curation {
            switch curation {
            case .hidden:
                Button("Show") { actions.show(item) }
            case .pinned:
                Button("Unpin") { actions.unpin(item) }
                Button("Hide") { actions.hide(item) }.disabled(!actions.canHide(item))
            case .listed:
                Button("Pin to the top") { actions.pin(item) }
                Button("Hide") { actions.hide(item) }.disabled(!actions.canHide(item))
            }
        }
    }

    @ViewBuilder
    private func row(idx: Int, item: ACPSelectChip.Item) -> some View {
        let isSelected = item.id == selectedId
        let isHighlighted = idx == highlight
        Button { onSelect(item) } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        if let icon = item.icon {
                            ACPSelectChip.iconView(icon, symbolFont: scale.caption.font(weight: .semibold), accent: accent)
                        }
                        Text(item.name)
                            .font(scale.body.font(weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(theme.color(item.curation == .hidden && !isSelected ? "fg-faint" : "fg"))
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(scale.glyph.font(weight: .bold))
                                .foregroundStyle(accent)
                        }
                        if let badge = item.badge {
                            Text(badge)
                                .font(scale.caption.font(weight: .regular))
                                .foregroundStyle(theme.color("fg-faint"))
                        }
                    }
                    if let desc = item.description, !desc.isEmpty {
                        Text(desc)
                            .font(scale.caption.font(weight: .regular))
                            .foregroundStyle(theme.color("fg-faint"))
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.trailing, curationActions != nil && item.curation != nil ? 44 : 0)
            .padding(.horizontal, scale.space[3]).padding(.vertical, scale.space[2])
            .background(rowBg(isHighlighted: isHighlighted, isSelected: isSelected))
            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if isHighlighted { curationButtons(item) }
        }
        .contextMenu { curationMenu(item) }
        .onHover { hovering in
            if hovering { highlight = idx }
        }
    }

    private func rowBg(isHighlighted: Bool, isSelected: Bool) -> Color {
        if isHighlighted { return accent.opacity(0.15) }
        if isSelected    { return accent.opacity(0.07) }
        return .clear
    }
}
