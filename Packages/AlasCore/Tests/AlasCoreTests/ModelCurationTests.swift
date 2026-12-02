import Foundation
import Testing
import AlasCore

struct ModelCurationTests {
    private static let known = ["a", "b", "c"]

    private static func visible(_ curation: AgentModelCuration, _ keys: [String]) -> [String] {
        keys.filter { !curation.isHidden($0) }
    }

    @Test(arguments: [AgentModelCuration.NewModels.show, .hide])
    func switchingNewModelsKeepsWhatIsVisibleAndOnlyChangesUnseenModels(start: AgentModelCuration.NewModels) {
        var curation = AgentModelCuration()
        curation.setNewModels(start, knownKeys: Self.known)
        curation.pin("gone")
        curation.setHidden("b", true, knownKeys: Self.known)
        let before = Self.visible(curation, Self.known)

        let flipped: AgentModelCuration.NewModels = start == .show ? .hide : .show
        curation.setNewModels(flipped, knownKeys: Self.known)

        #expect(Self.visible(curation, Self.known) == before)
        #expect(curation.newModels == flipped)
        #expect(curation.isPinned("gone"))
        #expect(curation.isHidden("new") == (flipped == .hide))
    }

    @Test(arguments: [AgentModelCuration.NewModels.show, .hide])
    func hidingTheLastVisibleModelIsRefused(policy: AgentModelCuration.NewModels) {
        var curation = AgentModelCuration()
        curation.setNewModels(policy, knownKeys: ["a", "b"])
        // A pin the agent no longer lists does not count as visible.
        curation.pin("gone")
        let hidA = curation.setHidden("a", true, knownKeys: ["a", "b"])
        #expect(hidA)
        #expect(!curation.canHide("b", knownKeys: ["a", "b"]))
        let hidB = curation.setHidden("b", true, knownKeys: ["a", "b"])
        #expect(!hidB)
        #expect(!curation.isHidden("b"))
    }

    @Test(arguments: [AgentModelCuration.NewModels.show, .hide])
    func pinningUnhidesAndUnpinningKeepsTheModelVisible(policy: AgentModelCuration.NewModels) {
        var curation = AgentModelCuration()
        curation.setNewModels(policy, knownKeys: Self.known)
        curation.setHidden("a", true, knownKeys: Self.known)
        curation.pin("a")
        #expect(curation.isPinned("a") && !curation.isHidden("a"))
        curation.unpin("a")
        #expect(!curation.isPinned("a") && !curation.isHidden("a"))
        curation.pin("b")
        curation.setHidden("b", true, knownKeys: Self.known)
        #expect(!curation.isPinned("b") && curation.isHidden("b"))
    }

    @Test(arguments: [
        ("a", "c", ["b", "c", "a"]),
        ("c", "a", ["c", "a", "b"]),
        ("b", "b", ["a", "b", "c"]),
        ("x", "a", ["a", "b", "c"]),
    ] as [(String, String, [String])])
    func movingAPinTakesTheDestinationsPlace(key: String, destination: String, expected: [String]) {
        var curation = AgentModelCuration()
        ["a", "b", "c"].forEach { curation.pin($0) }
        curation.movePin(key, to: destination)
        #expect(curation.pinned == expected)
    }

    @Test func bulkActionsKeepPinsVisibleAndRefuseWithoutAListedPin() {
        var curation = AgentModelCuration()
        let refused = curation.hideAllExceptPinned(knownKeys: Self.known)
        #expect(!refused)
        #expect(curation.isDefault)
        curation.pin("b")
        let applied = curation.hideAllExceptPinned(knownKeys: Self.known)
        #expect(applied)
        #expect(Self.visible(curation, Self.known) == ["b"])
        curation.showAll(knownKeys: Self.known)
        #expect(Self.visible(curation, Self.known) == Self.known)
    }

    @Test(arguments: [
        // Pins lead in the user's order; hidden ones leave the list.
        (["a", "b", "c", "d"], AgentModelCuration(pinned: ["c", "a"], visibility: .allExcept(hidden: ["b"])), nil,
         ["c", "a"], ["d"], ["b"], nil),
        // A hidden current model stays among the rest, in the agent's order.
        (["a", "b", "c", "d"], AgentModelCuration(pinned: ["c", "a"], visibility: .allExcept(hidden: ["b"])), "b",
         ["c", "a"], ["b", "d"], [], "b"),
        // A pin the agent no longer lists is skipped.
        (["a", "b"], AgentModelCuration(pinned: ["gone", "b"]), nil, ["b"], ["a"], [], nil),
        // A model the allowlist has never seen stays hidden.
        (["a", "b", "new"], AgentModelCuration(pinned: ["a"], visibility: .only(shown: ["b"])), nil,
         ["a"], ["b"], ["new"], nil),
        // Duplicate ids collapse to the first.
        (["a", "a", "b"], nil, nil, [], ["a", "b"], [], nil),
    ] as [([String], AgentModelCuration?, String?, [String], [String], [String], String?)])
    func arrangeOrdersPinsThenTheAgentsOrderAndSetsHiddenAside(
        ids: [String], curation: AgentModelCuration?, current: String?,
        pinned: [String], rest: [String], hidden: [String], hiddenCurrent: String?
    ) {
        let arrangement = ModelCuration.arrange(ids: ids, agentID: "claude", curation: curation, currentID: current)
        #expect(arrangement == .init(pinned: pinned, rest: rest, hidden: hidden, hiddenCurrentID: hiddenCurrent))
    }

    @Test(arguments: [
        // The default leads the pins.
        (["a", "b", "c"], AgentModelCuration(pinned: ["b"], defaultModel: "c"), "c"),
        // Without a default, the first pin.
        (["a", "b", "c"], AgentModelCuration(pinned: ["c", "b"]), "c"),
        // A default the agent no longer lists falls to the first listed pin.
        (["a", "b", "c"], AgentModelCuration(pinned: ["gone", "b"], defaultModel: "old"), "b"),
        // Nothing listed is curated: the agent keeps its own.
        (["a", "b"], AgentModelCuration(pinned: ["gone"], defaultModel: "old"), nil),
        (["a", "b"], nil, nil),
    ] as [([String], AgentModelCuration?, String?)])
    func newSessionsStartOnTheDefaultElseTheFirstListedPin(
        ids: [String], curation: AgentModelCuration?, expected: String?
    ) {
        #expect(ModelCuration.preferredModelID(ids: ids, agentID: "claude", curation: curation) == expected)
    }

    @Test(arguments: [AgentModelCuration.NewModels.show, .hide])
    func theDefaultStaysVisibleUntilHiddenWhichClearsIt(policy: AgentModelCuration.NewModels) {
        var curation = AgentModelCuration()
        curation.setNewModels(policy, knownKeys: Self.known)
        curation.setHidden("c", true, knownKeys: Self.known)
        curation.setDefault("c", knownKeys: Self.known)
        #expect(!curation.isHidden("c"))
        curation.pin("a")
        _ = curation.hideAllExceptPinned(knownKeys: Self.known)
        #expect(Self.visible(curation, Self.known) == ["a", "c"])
        curation.setHidden("c", true, knownKeys: Self.known)
        #expect(curation.defaultModel == nil)
    }

    @Test func cursorVariantsShareOneKeyAcrossThinkingLevels() {
        let high = "claude-opus-4-6[thinking=true,effort=high]"
        let off = "claude-opus-4-6[thinking=false]"
        #expect(ModelCuration.key(agentID: "cursor-agent", modelID: high) == "claude-opus-4-6")
        #expect(ModelCuration.key(agentID: "cursor-agent", modelID: off) == "claude-opus-4-6")
        #expect(ModelCuration.key(agentID: "codex", modelID: high) == high)

        let arrangement = ModelCuration.arrange(
            ids: ["gpt-5[thinking=false]", off], agentID: "cursor-agent",
            curation: AgentModelCuration(pinned: ["claude-opus-4-6"]), currentID: off)
        #expect(arrangement.pinned == [off])
        #expect(arrangement.rest == ["gpt-5[thinking=false]"])
        #expect(ModelCuration.preferredModelID(
            ids: ["gpt-5[thinking=false]", off], agentID: "cursor-agent",
            curation: AgentModelCuration(defaultModel: "claude-opus-4-6")) == off)
    }
}
