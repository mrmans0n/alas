import Foundation
import Testing
@testable import Alas

struct RemoteSessionConfigProjectionTests {
    private func select(_ id: String, category: String?, current: String, _ ids: [String]) -> ACPConfigOption {
        ACPConfigOption(id: id, name: id.capitalized, type: "select", category: category,
                        currentValue: ACPConfigValue.string(current),
                        options: ids.map { ACPConfigOptionItem(id: $0, name: $0.uppercased(), description: nil) })
    }

    @Test func configBackedModelKeepsConfigSourceAndThinkingIsProjected() {
        let options = [
            select("model", category: "model", current: "gpt", ["gpt", "mini"]),
            select("reasoning_effort", category: "thought_level", current: "high", ["low", "high"]),
            ACPConfigOption(id: "web", name: "Web search", type: "boolean", category: nil,
                            currentValue: ACPConfigValue.boolean(true), options: []),
        ]
        let state = ACPChipState.normalize(agentId: "codex", availableModels: [], currentModel: nil,
                                           availableModes: [], currentMode: nil, configOptions: options)
        let chips = RemoteSessionConfigProjection.chips(state, configOptions: options, agentID: "codex", curation: nil)
        #expect(chips.model?.source == "config")
        #expect(chips.model?.configId == "model")
        #expect(chips.model?.currentId == "gpt")
        #expect(chips.thinking?.configId == "reasoning_effort")
        #expect(chips.thinking?.options.map(\.id) == ["low", "high"])
        #expect(chips.booleans == [RemoteBooleanOption(id: "web", name: "Web search", value: true)])
    }

    @Test func aRecommendationReachesTheViewerAndOlderHostsDecodeWithoutOne() throws {
        let spec = ChipSpec(source: .configOption(id: "model"),
                            options: [.init(id: "a", name: "A", description: nil)],
                            currentId: "b", recommendedId: "a")
        let chips = RemoteSessionConfigProjection.chips(
            ACPChipState(models: spec, parameters: [], autoRun: .ignored), configOptions: [],
            agentID: "codex", curation: nil)
        #expect(chips.model?.recommendedId == "a")

        let older = try JSONDecoder().decode(RemoteChip.self, from: Data(#"{"source":"model","options":[]}"#.utf8))
        #expect(older.recommendedId == nil)
    }

    @Test func legacyModelsAndModesKeepTheirSources() {
        let state = ACPChipState.normalize(
            agentId: "claude",
            availableModels: [ACPModelInfo(id: "opus", name: "Opus", description: nil)], currentModel: "opus",
            availableModes: [ACPModeInfo(id: "plan", name: "Plan", description: nil)], currentMode: "plan",
            configOptions: [])
        let chips = RemoteSessionConfigProjection.chips(state, configOptions: [], agentID: "claude", curation: nil)
        #expect(chips.model?.source == "model")
        #expect(chips.model?.configId == nil)
        #expect(chips.mode?.source == "mode")
    }

    /// A phone gets the host's curation: pins first, hidden models gone,
    /// except the one the session is on.
    @Test func modelChipArrivesCuratedAndKeepsAHiddenCurrentModel() {
        let options = [select("model", category: "model", current: "old", ["old", "mid", "new", "junk"])]
        let state = ACPChipState.normalize(agentId: "codex", availableModels: [], currentModel: nil,
                                           availableModes: [], currentMode: nil, configOptions: options)
        let curation = AgentModelCuration(pinned: ["new"], visibility: .allExcept(hidden: ["old", "junk"]))
        let chips = RemoteSessionConfigProjection.chips(state, configOptions: options, agentID: "codex", curation: curation)
        #expect(chips.model?.options.map(\.id) == ["new", "old", "mid"])
        #expect(chips.model?.currentId == "old")
    }

    /// Host quota becomes the rows the popover lists (per model, or one
    /// total), and the viewer rebuilds inputs that render those same rows.
    @Test func usageReachesTheViewerAsThePopoverRowsAndIsNilWhenEmpty() throws {
        #expect(RemoteSessionConfigProjection.usage(context: nil, modelName: "Opus", lastTurn: nil, cumulative: nil) == nil)
        // No top-level total, so the popover sums the parts.
        let parts = ACPTokenCount(totalTokens: 0, inputTokens: 10, cachedInputTokens: 0, cachedWriteTokens: 0,
                                  outputTokens: 5, reasoningOutputTokens: 0)
        let usage = try #require(RemoteSessionConfigProjection.usage(
            context: ACPUsageInfo(used: 50, size: 100, cost: .init(amount: 0.5, currency: "USD")), modelName: "Opus",
            lastTurn: ACPPromptQuota(tokenCount: parts, modelUsage: []),
            cumulative: ACPPromptQuota(tokenCount: nil, modelUsage: [ACPModelUsage(model: "opus", tokenCount: parts)])))
        #expect(usage.lastTurn == [RemoteTokenUsage(label: "Total", tokens: 15)])
        #expect(usage.cumulative == [RemoteTokenUsage(label: "opus", tokens: 15)])

        let viewer = NativePeerComposerState.contextUsage(from: usage)
        #expect(viewer.usage == ACPUsageInfo(used: 50, size: 100, cost: .init(amount: 0.5, currency: "USD")))
        #expect(viewer.lastTurn?.modelUsage.map { [$0.model: $0.tokenCount.displayTotal] } == [["Total": 15]])
        #expect(viewer.cumulative?.modelUsage.map { [$0.model: $0.tokenCount.displayTotal] } == [["opus": 15]])
    }
}
