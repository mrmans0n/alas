import Foundation

extension AppState {
    func modelCurationControls(agentID: String) -> ModelCurationControls {
        ModelCurationControls(
            agentID: agentID,
            curation: config.agents.modelCuration[agentID],
            knownKeys: modelCurationKnownKeys(agentID: agentID),
            update: { [weak self] change in self?.updateModelCuration(agentID: agentID, change) },
            requestSettings: { [weak self] in self?.requestModelSettings(agentID: agentID) }
        )
    }

    /// The Model Keys of the models `agentID` last listed.
    func modelCurationKnownKeys(agentID: String) -> [String] {
        ModelCuration.knownKeys(ids: acpModelCatalog.models(for: agentID).map(\.id), agentID: agentID)
    }

    /// Applies `change` and saves. A curation back at the default is removed.
    func updateModelCuration(agentID: String, _ change: (inout AgentModelCuration) -> Void) {
        var curation = config.agents.modelCuration[agentID] ?? AgentModelCuration()
        change(&curation)
        config.agents.modelCuration[agentID] = curation.isDefault ? nil : curation
        saveConfig()
    }

    /// Opens Settings › Agents on `agentID`'s models. The caller shows the
    /// Settings window.
    func requestModelSettings(agentID: String) {
        pendingModelSettingsAgentID = agentID
        pendingSettingsSection = .agents
    }
}
