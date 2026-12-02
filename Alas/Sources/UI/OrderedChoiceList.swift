import SwiftUI

/// A filterable list in two sections: the chosen items in the user's order,
/// reordered by dragging, then the rest. Callers draw each row's controls;
/// the list adds the drag handle, the section headers and the filter field.
/// Settings › Agents › Models and the workspace editor's repositories use it.
struct OrderedChoiceList<Item: Identifiable, Row: View>: View where Item.ID == String {
    /// Lists longer than this get a filter field.
    static var filterThreshold: Int { 5 }

    let summary: String
    let chosenTitle: String
    let chosen: [Item]
    let othersTitle: String
    let others: [Item]
    let filterPlaceholder: String
    /// The strings a filter query is matched against.
    let searchTerms: (Item) -> [String]
    /// Moves chosen item `id` to the place of chosen item `target`; returns
    /// false to refuse the drop.
    let move: (_ id: String, _ target: String) -> Bool
    let row: (Item) -> Row

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var filter = ""

    init(
        summary: String,
        chosenTitle: String,
        chosen: [Item],
        othersTitle: String,
        others: [Item],
        filterPlaceholder: String,
        searchTerms: @escaping (Item) -> [String],
        move: @escaping (_ id: String, _ target: String) -> Bool,
        @ViewBuilder row: @escaping (Item) -> Row
    ) {
        self.summary = summary
        self.chosenTitle = chosenTitle
        self.chosen = chosen
        self.othersTitle = othersTitle
        self.others = others
        self.filterPlaceholder = filterPlaceholder
        self.searchTerms = searchTerms
        self.move = move
        self.row = row
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(summary)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
                Spacer(minLength: 0)
                // A query stays visible while it filters, even after the list
                // shrinks below the threshold, so it can always be cleared.
                if chosen.count + others.count > Self.filterThreshold || !filter.isEmpty {
                    AlasField(text: $filter, placeholder: filterPlaceholder, leadingIcon: "magnifyingglass")
                        .frame(width: 200)
                }
            }
            .padding(.vertical, scale.space[3])

            if !chosen.isEmpty {
                header(chosen.count > 1 ? "\(chosenTitle) · drag to reorder" : chosenTitle)
                ForEach(matching(chosen)) { item in
                    rowView(item, showsHandle: true)
                        .draggable(item.id)
                        .dropDestination(for: String.self) { dragged, _ in
                            guard let id = dragged.first, id != item.id else { return false }
                            return move(id, item.id)
                        }
                        .accessibilityActions { reorderActions(for: item) }
                }
            }
            if !others.isEmpty {
                header(othersTitle)
                ForEach(matching(others)) { item in
                    rowView(item, showsHandle: false)
                }
            }
        }
    }

    private func rowView(_ item: Item, showsHandle: Bool) -> some View {
        HStack(spacing: scale.space[2]) {
            // Unchosen rows keep the handle's width so both sections align.
            Image(systemName: "line.3.horizontal")
                .font(scale.caption.font(weight: .regular))
                .foregroundStyle(theme.color("fg-faint"))
                .opacity(showsHandle ? 1 : 0)
                .accessibilityHidden(true)
            row(item)
        }
        .padding(.vertical, scale.space[1])
        .contentShape(Rectangle())
    }

    /// Dragging has no keyboard or VoiceOver path, so chosen rows also offer
    /// moving one place up or down.
    @ViewBuilder
    private func reorderActions(for item: Item) -> some View {
        if let index = chosen.firstIndex(where: { $0.id == item.id }) {
            if index > 0 {
                Button("Move up") { _ = move(item.id, chosen[index - 1].id) }
            }
            if index < chosen.count - 1 {
                Button("Move down") { _ = move(item.id, chosen[index + 1].id) }
            }
        }
    }

    private func header(_ title: String) -> some View {
        Text(title.uppercased())
            .font(scale.caption.font(weight: .semibold))
            .tracking(0.6)
            .foregroundColor(theme.color("fg-dim"))
            .padding(.top, scale.space[3])
            .padding(.bottom, scale.space[1])
    }

    private func matching(_ items: [Item]) -> [Item] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return items }
        return items.filter { searchTerms($0).contains { $0.lowercased().contains(query) } }
    }
}
