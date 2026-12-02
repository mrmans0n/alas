import SwiftUI

/// Settings › Agents › Models: one agent's Model Curation in full: pins in
/// the user's order, every model's visibility, and what happens to models
/// the agent adds later.
struct AgentModelsSection: View {
    @Bindable var state: AppState
    /// The agent shown; nil or an agent no longer offered shows the first.
    @Binding var agentID: String?
    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var confirmingReset = false

    private struct Row: Identifiable {
        let key: String
        let name: String
        /// False for a pin the agent no longer lists.
        let isListed: Bool
        var id: String { key }
    }

    private var agents: [AgentDefinition] {
        RepositoryAgentMenuPolicy.acpAgents(from: state.agentRegistry.enabled())
    }

    private var agent: AgentDefinition? {
        agents.first { $0.id == agentID } ?? agents.first
    }

    var body: some View {
        SettingsGroup(title: "Models") {
            if let agent {
                SettingsRow(
                    name: "Agent",
                    desc: "Pinned models come first in every model picker. Hidden models only appear when a search matches them, and sessions can still use them."
                ) {
                    agentPicker(selected: agent)
                }
                curationRows(for: agent)
            } else {
                Text("Turn on a chat agent to choose which of its models pickers show.")
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
            }
        }
    }

    private func agentPicker(selected: AgentDefinition) -> some View {
        Picker("", selection: Binding(get: { selected.id }, set: { agentID = $0 })) {
            ForEach(agents) { agent in
                Label {
                    Text(agent.displayName)
                } icon: {
                    Image(nsImage: AgentLogoView.menuImage(for: agent, size: 14))
                }
                .tag(agent.id)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .settingsDropdownFrame()
    }

    @ViewBuilder
    private func curationRows(for agent: AgentDefinition) -> some View {
        let models = state.acpModelCatalog.models(for: agent.id)
        let keys = state.modelCurationKnownKeys(agentID: agent.id)
        let curation = state.config.agents.modelCuration[agent.id] ?? AgentModelCuration()
        if models.isEmpty {
            SettingsRow(
                name: "No models yet",
                desc: "\(agent.displayName) hasn't listed its models on this Mac. Start a chat with it, or ask it now."
            ) {
                AlasButton(title: "Load models", style: .subtle) {
                    Task { await state.previewACPAgentOptions(agentID: agent.id) }
                }
            }
        } else {
            let names = Dictionary(
                models.map { (ModelCuration.key(agentID: agent.id, modelID: $0.id), $0.name) },
                uniquingKeysWith: { first, _ in first })
            let pinned = curation.pinned.map { Row(key: $0, name: names[$0] ?? $0, isListed: names[$0] != nil) }
            let others = keys.filter { !curation.isPinned($0) }.map { Row(key: $0, name: names[$0] ?? $0, isListed: true) }

            SettingsRow(
                name: "New sessions start on",
                desc: "Unless a session asks for a model. A model \(agent.displayName) no longer lists is skipped for the next pin, then for its own default."
            ) {
                Picker("", selection: Binding(
                    get: { curation.defaultModel },
                    set: { key in update(agent.id) { $0.setDefault(key, knownKeys: keys) } }
                )) {
                    Text(curation.pinned.isEmpty ? "\(agent.displayName)'s default" : "First pinned model")
                        .tag(String?.none)
                    if let stale = curation.defaultModel, names[stale] == nil {
                        Text("\(stale) · not listed").tag(String?.some(stale))
                    }
                    ForEach(keys, id: \.self) { key in
                        Text(names[key] ?? key).tag(String?.some(key))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .settingsDropdownFrame()
            }

            SettingsRow(name: "New models", desc: "What happens to models \(agent.displayName) starts listing later.") {
                Picker("", selection: Binding(
                    get: { curation.newModels },
                    set: { policy in update(agent.id) { $0.setNewModels(policy, knownKeys: keys) } }
                )) {
                    Text("Show them").tag(AgentModelCuration.NewModels.show)
                    Text("Keep them hidden").tag(AgentModelCuration.NewModels.hide)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .settingsDropdownFrame()
            }

            VStack(alignment: .leading, spacing: 0) {
                OrderedChoiceList(
                    summary: summary(keys: keys, curation: curation),
                    chosenTitle: "Pinned",
                    chosen: pinned,
                    othersTitle: "All models",
                    others: others,
                    filterPlaceholder: "Filter models",
                    searchTerms: { [$0.name, $0.key] },
                    move: { key, target in
                        guard curation.isPinned(key) else { return false }
                        update(agent.id) { $0.movePin(key, to: target) }
                        return true
                    }
                ) { row in
                    modelRow(row, agentID: agent.id, keys: keys, curation: curation)
                }
                .id(agent.id)

                HStack(spacing: scale.space[2]) {
                    AlasButton(title: "Show all", style: .subtle) {
                        update(agent.id) { $0.showAll(knownKeys: keys) }
                    }
                    AlasButton(title: "Hide all except pinned", style: .subtle) {
                        update(agent.id) { _ = $0.hideAllExceptPinned(knownKeys: keys) }
                    }
                    .disabled(!keys.contains(where: curation.isPinned))
                    Spacer(minLength: 0)
                    AlasButton(title: "Reset…", style: .subtle) { confirmingReset = true }
                        .disabled(curation.isDefault)
                }
                .padding(.top, scale.space[3])
            }
            .confirmationDialog(
                "Reset \(agent.displayName)'s models?",
                isPresented: $confirmingReset
            ) {
                Button("Reset", role: .destructive) {
                    update(agent.id) { $0 = AgentModelCuration() }
                }
            } message: {
                Text("Pickers will list every model \(agent.displayName) offers, in its own order.")
            }
        }
    }

    private func modelRow(_ row: Row, agentID: String, keys: [String], curation: AgentModelCuration) -> some View {
        let pinned = curation.isPinned(row.key)
        let hidden = curation.isHidden(row.key)
        return HStack(spacing: scale.space[2]) {
            Text(row.isListed ? row.name : "\(row.name) · not listed")
                .font(scale.body.font(weight: .regular))
                .foregroundColor(theme.color(hidden || !row.isListed ? "fg-faint" : "fg"))
            Spacer(minLength: 0)
            Button {
                update(agentID) { pinned ? $0.unpin(row.key) : $0.pin(row.key) }
            } label: {
                Image(systemName: pinned ? "star.fill" : "star")
                    .foregroundStyle(pinned ? theme.color("accent") : theme.color("fg-dim"))
            }
            .buttonStyle(.plain)
            .help(pinned ? "Unpin" : "Pin to the top")
            if row.isListed {
                AlasToggle(on: Binding(
                    get: { !hidden },
                    set: { show in update(agentID) { _ = $0.setHidden(row.key, !show, knownKeys: keys) } }
                ))
                .disabled(!hidden && !curation.canHide(row.key, knownKeys: keys))
                .help(hidden ? "Show in model pickers" : "Hide from model pickers")
            }
        }
    }

    /// "22 models · 2 pinned · 14 hidden"
    private func summary(keys: [String], curation: AgentModelCuration) -> String {
        let pinned = keys.filter(curation.isPinned).count
        let hidden = keys.filter(curation.isHidden).count
        return "\(keys.count) model\(keys.count == 1 ? "" : "s") · \(pinned) pinned · \(hidden) hidden"
    }

    private func update(_ agentID: String, _ change: (inout AgentModelCuration) -> Void) {
        state.updateModelCuration(agentID: agentID, change)
    }
}
