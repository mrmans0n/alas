import Foundation
import AlasFoundation
import AlasModel

/// Applies an agent's `AgentModelCuration` to the model ids it lists. Every
/// picker, the remote projection and agent mentions arrange through here.
public enum ModelCuration: Sendable {
    public struct Arrangement: Equatable, Sendable {
        /// Pinned ids, in the user's order.
        public var pinned: [String]
        /// The other visible ids in the agent's order, a hidden current id included.
        public var rest: [String]
        /// Hidden ids in the agent's order, the current one excluded.
        public var hidden: [String]
        /// The hidden current id `rest` keeps, so its row can say so.
        public var hiddenCurrentID: String?

        public init(pinned: [String], rest: [String], hidden: [String], hiddenCurrentID: String?) {
            self.pinned = pinned
            self.rest = rest
            self.hidden = hidden
            self.hiddenCurrentID = hiddenCurrentID
        }

        /// What a picker lists without a search.
        public var listed: [String] { pinned + rest }
    }

    /// The identity curation stores for `modelID`. Cursor's ids carry the
    /// thinking selection in brackets and change with it, so its key is the
    /// variant base.
    public static func key(agentID: String, modelID: String) -> String {
        agentID == "cursor-agent" ? CursorModelVariants.parse(modelID).base : modelID
    }

    /// The distinct Model Keys of `ids`, in order.
    public static func knownKeys(ids: [String], agentID: String) -> [String] {
        var seen = Set<String>()
        return ids.map { key(agentID: agentID, modelID: $0) }.filter { seen.insert($0).inserted }
    }

    /// The model a new session starts on: of `ids`, the agent's models now,
    /// the one matching the default, else the first pin. A key the agent no
    /// longer lists is skipped; nil, when none match, keeps the agent's own.
    public static func preferredModelID(ids: [String], agentID: String, curation: AgentModelCuration?) -> String? {
        guard let curation else { return nil }
        for preferred in curation.preferredKeys {
            if let id = ids.first(where: { key(agentID: agentID, modelID: $0) == preferred }) { return id }
        }
        return nil
    }

    /// `ids` in the agent's order, arranged by `curation`. Ids that share a
    /// key collapse to the first.
    public static func arrange(
        ids: [String], agentID: String, curation: AgentModelCuration?, currentID: String?
    ) -> Arrangement {
        let curation = curation ?? AgentModelCuration()
        var firstIDByKey: [String: String] = [:]
        var entries: [(id: String, key: String)] = []
        for id in ids {
            let modelKey = key(agentID: agentID, modelID: id)
            guard firstIDByKey[modelKey] == nil else { continue }
            firstIDByKey[modelKey] = id
            entries.append((id, modelKey))
        }
        let currentKey = currentID.map { key(agentID: agentID, modelID: $0) }
        var arrangement = Arrangement(
            pinned: curation.pinned.compactMap { firstIDByKey[$0] }, rest: [], hidden: [], hiddenCurrentID: nil)
        for entry in entries where !curation.isPinned(entry.key) {
            if !curation.isHidden(entry.key) {
                arrangement.rest.append(entry.id)
            } else if entry.key == currentKey {
                arrangement.rest.append(entry.id)
                arrangement.hiddenCurrentID = entry.id
            } else {
                arrangement.hidden.append(entry.id)
            }
        }
        return arrangement
    }
}

extension ChipSpec {
    /// This chip as a viewer that can't edit curation sees it: pinned options
    /// first, hidden ones dropped except the current one.
    public func curated(agentID: String, curation: AgentModelCuration?) -> ChipSpec {
        guard let curation else { return self }
        let arrangement = ModelCuration.arrange(
            ids: options.map(\.id), agentID: agentID, curation: curation, currentID: currentId)
        let byID = Dictionary(options.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ChipSpec(source: source, options: arrangement.listed.compactMap { byID[$0] },
                        currentId: currentId, recommendedId: recommendedId)
    }
}
