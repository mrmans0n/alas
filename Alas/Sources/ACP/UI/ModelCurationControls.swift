import SwiftUI

/// One agent's Model Curation as a model chip shows and edits it.
@MainActor
struct ModelCurationControls {
    let agentID: String
    let curation: AgentModelCuration?
    /// The agent's Model Keys from the catalog: what a hide counts as still
    /// visible.
    let knownKeys: [String]
    let update: (_ change: (inout AgentModelCuration) -> Void) -> Void
    let requestSettings: () -> Void

    /// `items`, in the agent's order, arranged: pinned rows, then the rest,
    /// then hidden rows, each tagged for the chip. A hidden current model
    /// stays among the rest, badged "Hidden".
    func arrange(_ items: [ACPSelectChip.Item], currentID: String?) -> [ACPSelectChip.Item] {
        let arrangement = ModelCuration.arrange(
            ids: items.map(\.id), agentID: agentID, curation: curation, currentID: currentID)
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func tagged(_ id: String, _ state: ACPSelectChip.Item.Curation) -> ACPSelectChip.Item? {
            guard var item = byID[id] else { return nil }
            item.curation = state
            if id == arrangement.hiddenCurrentID {
                item.curation = .hidden
                item.badge = "Hidden"
            }
            return item
        }
        return arrangement.pinned.compactMap { tagged($0, .pinned) }
            + arrangement.rest.compactMap { tagged($0, .listed) }
            + arrangement.hidden.compactMap { tagged($0, .hidden) }
    }

    var actions: ACPSelectChip.CurationActions {
        let agentID = agentID
        let knownKeys = knownKeys
        let current = curation ?? AgentModelCuration()
        let update = update
        let key: (ACPSelectChip.Item) -> String = { ModelCuration.key(agentID: agentID, modelID: $0.id) }
        return ACPSelectChip.CurationActions(
            pin: { item in update { $0.pin(key(item)) } },
            unpin: { item in update { $0.unpin(key(item)) } },
            hide: { item in update { _ = $0.setHidden(key(item), true, knownKeys: knownKeys) } },
            show: { item in update { _ = $0.setHidden(key(item), false, knownKeys: knownKeys) } },
            canHide: { item in current.canHide(key(item), knownKeys: knownKeys) },
            requestSettings: requestSettings
        )
    }
}
