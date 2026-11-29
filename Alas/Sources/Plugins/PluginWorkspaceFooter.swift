import SwiftUI

struct WorkspaceFooterItem: Identifiable {
    let projectID: String
    let pluginID: String
    let item: PluginFooter.Item
    let command: PluginCommandItem?

    var id: String { "\(projectID)/\(pluginID)/\(item.id)" }
}

struct PluginWorkspaceFooter: View {
    let state: AppState

    var body: some View {
        if let projectID = state.selectedPluginProjectID, let manager = state.pluginManager {
            let items = manager.plugins.flatMap { plugin -> [WorkspaceFooterItem] in
                guard let host = manager.host(pluginID: plugin.id, projectID: projectID), host.state == .active else { return [] }
                return host.footerItems.map { item in
                    let command = plugin.manifest.commands.first { $0.id == item.command }
                    return WorkspaceFooterItem(
                        projectID: projectID, pluginID: plugin.id, item: item,
                        command: command.map { PluginCommandItem(pluginID: plugin.id, projectID: projectID, command: $0) })
                }
            }
            if !items.isEmpty {
                PluginFooterStrip(items: items) { command in
                    guard state.selectedPluginProjectID == command.projectID else { return }
                    state.runPluginCommand(command, slot: .repoMenu)
                }
            }
        }
    }
}

struct PluginFooterStrip: View {
    let items: [WorkspaceFooterItem]
    let run: (PluginCommandItem) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        TimelineView(.everyMinute) { tick in
            ViewThatFits(in: .horizontal) {
                row(now: tick.date, compact: false)
                row(now: tick.date, compact: true)
                ScrollView(.horizontal) { row(now: tick.date, compact: true) }
                    .scrollIndicators(.hidden)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(scale.metaFont)
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, scale.space[3])
        .padding(.vertical, scale.space[1])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color("bg-1"))
        .overlay(alignment: .top) { Divider() }
    }

    private func row(now: Date, compact: Bool) -> some View {
        HStack(spacing: scale.space[3]) {
            ForEach(items.filter { $0.item.trailing != true }) { entry in
                control(entry, now: now, compact: compact)
            }
            Spacer(minLength: 0)
            ForEach(items.filter { $0.item.trailing == true }) { entry in
                control(entry, now: now, compact: compact)
            }
        }
    }

    @ViewBuilder
    private func control(_ entry: WorkspaceFooterItem, now: Date, compact: Bool) -> some View {
        let item = entry.item
        let values = item.values ?? []
        let description = ([item.label] + values.map { value in
            [value.label, value.text, countdown(value, now: now)].compactMap { $0 }.joined(separator: " ")
        } + [item.help].compactMap { $0 }).joined(separator: ", ")
        let content = HStack(spacing: scale.space[1]) {
            if let symbol = item.symbol { Image(systemName: symbol) }
            if item.symbol == nil || !values.isEmpty { Text(item.label) }
            if !compact, let meter = item.meter {
                Capsule().fill(theme.color("line"))
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Capsule().fill(theme.color((item.tone ?? .normal).colorKey))
                                .frame(width: geo.size.width * meter)
                        }
                    }
                    .frame(width: 46, height: 5)
            }
            ForEach(values, id: \.label) { value in
                Text(value.label).foregroundStyle(theme.color("fg-dim"))
                Text(value.text)
                if !compact, let time = countdown(value, now: now) {
                    Text(time).foregroundStyle(theme.color("fg-dim"))
                }
            }
        }
        .foregroundStyle(theme.color((item.tone ?? .normal).colorKey))
        .fixedSize()
        if let command = entry.command {
            Button { run(command) } label: { content }
                .buttonStyle(.plain)
                .accessibilityLabel(description)
                .help(description)
        } else {
            content.accessibilityElement(children: .ignore)
                .accessibilityLabel(description)
                .help(description)
        }
    }

    private func countdown(_ value: PluginFooter.Value, now: Date) -> String? {
        guard let deadline = value.deadline else { return nil }
        let seconds = Double(deadline) / 1000 - now.timeIntervalSince1970
        guard seconds > 0 else { return "due" }
        let minutes = Int(ceil(seconds / 60))
        let hours = minutes / 60
        if hours >= 24 { return "\(hours / 24)d \(hours % 24)h" }
        return hours > 0 ? "\(hours)h \(minutes % 60)m" : "\(minutes)m"
    }
}
