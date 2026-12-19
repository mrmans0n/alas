import Foundation
import Testing
@testable import Alas

@Suite("ACPConfigOption")
struct ACPConfigOptionTests {
    @Test("a saved Fast mode boolean restores onto the Speed select that replaced it", arguments: [
        (ACPConfigValue.boolean(true), ACPConfigValue.string("fast")),
        (.boolean(false), .string("off")),
        (.string("ultrafast"), .string("ultrafast")),
    ])
    func migratesSavedFastModeBoolean(saved: ACPConfigValue, restored: ACPConfigValue) throws {
        let speed = try JSONDecoder().decode(ACPConfigOption.self, from: Data(#"""
        {"id":"fast-mode","name":"Speed","category":"speed","type":"select","currentValue":"off","options":[
          {"value":"off","name":"Standard"},{"value":"fast","name":"Fast"},{"value":"ultrafast","name":"Ultrafast"}]}
        """#.utf8))
        let migrated = speed.migratingPersistedValue(saved)
        #expect(migrated == restored)
        #expect(speed.acceptsPersistedValue(migrated))
    }

    @Test("decodes a select config option")
    func decodeSelect() throws {
        let json = """
        {
          "id": "effort",
          "name": "Effort",
          "type": "select",
          "category": "ThoughtLevel",
          "currentValue": "medium",
          "options": [
            { "id": "low", "name": "Low" },
            { "id": "medium", "name": "Medium" },
            { "id": "high", "name": "High", "description": "Use more reasoning" }
          ]
        }
        """.data(using: .utf8)!
        let opt = try JSONDecoder().decode(ACPConfigOption.self, from: json)
        #expect(opt.id == "effort")
        #expect(opt.name == "Effort")
        #expect(opt.type == "select")
        #expect(opt.category == "ThoughtLevel")
        #expect(opt.currentValue == .string("medium"))
        #expect(opt.options.count == 3)
        #expect(opt.options[2].description == "Use more reasoning")
    }

    @Test("option items decode the `value` wire key")
    func decodeOptionValueKey() throws {
        let json = """
        {
          "id": "effort",
          "name": "Effort",
          "type": "select",
          "currentValue": "high",
          "options": [
            { "value": "low", "name": "Low" },
            { "value": "high", "name": "High" }
          ]
        }
        """.data(using: .utf8)!
        let opt = try JSONDecoder().decode(ACPConfigOption.self, from: json)
        #expect(opt.options.count == 2)
        #expect(opt.options[0].id == "low")
        #expect(opt.options[1].id == "high")
    }

    @Test("option items decode `_meta.kind`")
    func decodeOptionKind() throws {
        let json = """
        {
          "id": "mode",
          "name": "Mode",
          "type": "select",
          "category": "mode",
          "currentValue": "agent-full-access",
          "options": [
            { "value": "read-only", "name": "Ask for approval", "_meta": {"kind": "standard"} },
            { "value": "agent-full-access", "name": "Full access", "_meta": {"kind": "full_access"} },
            { "value": "legacy", "name": "Legacy" }
          ]
        }
        """.data(using: .utf8)!
        let opt = try JSONDecoder().decode(ACPConfigOption.self, from: json)
        #expect(opt.options[0].kind == .standard)
        #expect(opt.options[1].kind == .fullAccess)
        #expect(opt.options[2].kind == nil)
    }

    @Test("non-select type decodes with empty options")
    func decodeUnknownType() throws {
        let json = """
        { "id": "x", "name": "X", "type": "text", "currentValue": "" }
        """.data(using: .utf8)!
        let opt = try JSONDecoder().decode(ACPConfigOption.self, from: json)
        #expect(opt.type == "text")
        #expect(opt.options.isEmpty)
    }

    @Test("boolean config option decodes a boolean current value")
    func decodeBooleanCurrentValue() throws {
        let json = """
        {
          "id": "fast-mode",
          "name": "Fast mode",
          "type": "boolean",
          "category": "model_config",
          "currentValue": true
        }
        """.data(using: .utf8)!

        let opt = try JSONDecoder().decode(ACPConfigOption.self, from: json)

        #expect(opt.type == "boolean")
        #expect(opt.currentValue == .boolean(true))
        #expect(opt.currentStringValue == nil)
        #expect(opt.currentBoolValue == true)
    }

    @Test("encodes setConfigOption params")
    func encodeSetParams() throws {
        let params = ACPSessionSetConfigOptionParams(
            sessionId: "s", configId: "effort", value: .string("high"))
        let data = try JSONEncoder().encode(params)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["sessionId"] as? String == "s")
        #expect(json["configId"] as? String == "effort")
        #expect(json["type"] as? String == "id")
        #expect(json["value"] as? String == "high")
    }

    @Test("encodes boolean setConfigOption params")
    func encodeBooleanSetParams() throws {
        let params = ACPSessionSetConfigOptionParams(
            sessionId: "s", configId: "fast-mode", value: .boolean(false))
        let data = try JSONEncoder().encode(params)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["sessionId"] as? String == "s")
        #expect(json["configId"] as? String == "fast-mode")
        #expect(json["type"] as? String == "boolean")
        #expect(json["value"] as? Bool == false)
    }

    @Test("reads the recommendation only from a version 1 record", arguments: [
        (#"{"recommendedConfigValue":{"version":1,"value":"high"}}"#, "high"),
        (#"{"recommendedConfigValue":{"version":2,"value":"high"}}"#, nil),
        (#"{"recommendedConfigValue":{"version":1,"value":3}}"#, nil),
        (#"{"recommendedConfigValue":{"value":"high"}}"#, nil),
        (#"{"recommendedConfigValue":true}"#, nil),
        (#"{"jetbrains":{"air":{"version":1,"recommendedValue":"high"}}}"#, nil),
        ("null", nil),
    ] as [(String, String?)])
    func decodesRecommendation(meta: String, expected: String?) throws {
        let json = #"{"id":"effort","name":"Effort","type":"select","currentValue":"low","options":[],"_meta":\#(meta)}"#
        let option = try JSONDecoder().decode(ACPConfigOption.self, from: Data(json.utf8))
        #expect(option.recommendedValue == expected)
        #expect(option.currentStringValue == "low")
    }

    @Test("reads a model entry's effort levels only from a version 1 record", arguments: [
        (#"{"reasoningEfforts":{"version":1,"values":["low","high"],"recommended":"low"}}"#,
         ACPModelReasoningEfforts(values: ["low", "high"], recommended: "low") as ACPModelReasoningEfforts?),
        (#"{"reasoningEfforts":{"version":1,"values":["high"]}}"#, ACPModelReasoningEfforts(values: ["high"])),
        (#"{"reasoningEfforts":{"version":2,"values":["high"]}}"#, nil),
        (#"{"reasoningEfforts":{"version":1,"values":[]}}"#, nil),
        (#"{"jetbrains":{"air":{"version":1,"reasoningEfforts":{"values":["high"]}}}}"#, nil),
    ])
    func decodesModelEfforts(meta: String, expected: ACPModelReasoningEfforts?) throws {
        let json = #"{"value":"sonnet","name":"Sonnet","_meta":\#(meta)}"#
        let item = try JSONDecoder().decode(ACPConfigOptionItem.self, from: Data(json.utf8))
        #expect(item.reasoningEfforts == expected)
        #expect(item.id == "sonnet")
    }

    @Test("a stored copy of an option carries no recommendation")
    func encodingDropsRecommendation() throws {
        let option = ACPConfigOption(
            id: "effort", name: "Effort", currentValue: .string("low"),
            options: [ACPConfigOptionItem(id: "low", name: "Low")], recommendedValue: "low")
        let stored = try JSONDecoder().decode(ACPConfigOption.self, from: JSONEncoder().encode(option))
        #expect(stored.recommendedValue == nil)
        #expect(stored.currentStringValue == "low")
    }

    @Test("a set response replaces the recommendation and keeps the choice", arguments: [
        "high" as String?, nil,
    ])
    func setResponseRefreshesRecommendation(refreshed: String?) throws {
        let items = [ACPConfigOptionItem(id: "low", name: "Low"), ACPConfigOptionItem(id: "high", name: "High")]
        let current = ACPConfigOption(
            id: "effort", name: "Effort", currentValue: .string("low"), options: items, recommendedValue: "low")
        let response = ACPConfigOption(
            id: "effort", name: "Effort", currentValue: .string("high"), options: items, recommendedValue: refreshed)

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [response], configId: "effort", selectedValue: .string("low"), currentConfigOptions: [current]))

        #expect(merged.first?.recommendedValue == refreshed)
        #expect(merged.first?.currentStringValue == "low")
    }

    @Test("successful set response preserves the selected config value")
    func mergeSuccessfulSetResponsePreservesSelectedValue() throws {
        let staleFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "false",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let refreshedContext = ACPConfigOption(
            id: "context", name: "Context", type: "select", currentValue: "1m",
            options: [
                ACPConfigOptionItem(id: "272k", name: "272k"),
                ACPConfigOptionItem(id: "1m", name: "1m"),
            ])
        let currentFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: staleFast.options)

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [staleFast, refreshedContext],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [currentFast, refreshedContext]))

        #expect(merged.map(\.id) == ["fast", "context"])
        #expect(merged.first(where: { $0.id == "fast" })?.currentValue == .string("true"))
        #expect(merged.first(where: { $0.id == "context" })?.currentValue == .string("1m"))
    }

    @Test("stale set response is ignored after a newer local selection")
    func staleSetResponseIsIgnoredAfterNewerSelection() {
        let oldResponse = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let currentFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "false",
            options: oldResponse.options)

        let merged = ACPConfigOption.mergingSuccessfulSetResponse(
            [oldResponse],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [currentFast])

        #expect(merged == nil)
    }

    @Test("successful set response preserves concurrently changed dependent value")
    func mergeSuccessfulSetResponsePreservesConcurrentlyChangedDependentValue() throws {
        let baselineFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let baselineEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "low",
            options: [
                ACPConfigOptionItem(id: "low", name: "Low"),
                ACPConfigOptionItem(id: "high", name: "High"),
            ])
        let staleEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "low",
            options: baselineEffort.options)
        let currentEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "high",
            options: baselineEffort.options)

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [baselineFast, staleEffort],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [baselineFast, currentEffort],
            baselineConfigOptions: [baselineFast, baselineEffort]))

        #expect(merged.first(where: { $0.id == "effort" })?.currentValue == .string("high"))
    }

    @Test("successful set response preserves concurrently changed dependent metadata")
    func mergeSuccessfulSetResponsePreservesConcurrentlyChangedDependentMetadata() throws {
        let baselineFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let baselineEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "low",
            options: [
                ACPConfigOptionItem(id: "low", name: "Low"),
                ACPConfigOptionItem(id: "high", name: "High"),
            ])
        let staleEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "low",
            options: baselineEffort.options)
        let currentEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "low",
            options: [
                ACPConfigOptionItem(id: "low", name: "Low"),
                ACPConfigOptionItem(id: "medium", name: "Medium"),
                ACPConfigOptionItem(id: "high", name: "High"),
            ])

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [baselineFast, staleEffort],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [baselineFast, currentEffort],
            baselineConfigOptions: [baselineFast, baselineEffort]))

        let effort = try #require(merged.first(where: { $0.id == "effort" }))
        #expect(effort.options.map(\.id) == ["low", "medium", "high"])
    }

    @Test("successful set response preserves concurrent option membership changes")
    func mergeSuccessfulSetResponsePreservesConcurrentOptionMembershipChanges() throws {
        let fast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let removed = ACPConfigOption(
            id: "removed", name: "Removed", type: "select", currentValue: "old")
        let added = ACPConfigOption(
            id: "added", name: "Added", type: "select", currentValue: "new")

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [fast, removed],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [fast, added],
            baselineConfigOptions: [fast, removed]))

        #expect(merged.map(\.id) == ["fast", "added"])
    }

    @Test("successful set response does not resurrect option added then removed concurrently")
    func mergeSuccessfulSetResponseSkipsOptionAddedThenRemovedConcurrently() throws {
        let fast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let transient = ACPConfigOption(
            id: "transient", name: "Transient", type: "select", currentValue: "new")

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [fast, transient],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [fast],
            baselineConfigOptions: [fast],
            baselineConfigOptionsRevision: 1,
            currentConfigOptionsRevision: 3))

        #expect(merged.map(\.id) == ["fast"])
    }

    @Test("successful set response preserves selected option metadata changed concurrently")
    func mergeSuccessfulSetResponsePreservesSelectedOptionMetadataChangedConcurrently() throws {
        let baselineFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let staleFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: baselineFast.options)
        let currentFast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "auto", name: "Auto"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [staleFast],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [currentFast],
            baselineConfigOptions: [baselineFast]))

        #expect(merged.first?.options.map(\.id) == ["false", "auto", "true"])
    }

    @Test("successful set response preserves omitted baseline option changed concurrently")
    func mergeSuccessfulSetResponsePreservesOmittedBaselineOptionChangedConcurrently() throws {
        let fast = ACPConfigOption(
            id: "fast", name: "Fast", type: "select", currentValue: "true",
            options: [
                ACPConfigOptionItem(id: "false", name: "Off"),
                ACPConfigOptionItem(id: "true", name: "On"),
            ])
        let baselineEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "low")
        let currentEffort = ACPConfigOption(
            id: "effort", name: "Effort", type: "select", currentValue: "high")

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [fast],
            configId: "fast",
            selectedValue: .string("true"),
            currentConfigOptions: [fast, currentEffort],
            baselineConfigOptions: [fast, baselineEffort]))

        #expect(merged.map(\.id) == ["fast", "effort"])
        #expect(merged.first(where: { $0.id == "effort" })?.currentValue == .string("high"))
    }

    @Test("successful boolean set response preserves the selected config value")
    func mergeSuccessfulBooleanSetResponsePreservesSelectedValue() throws {
        let staleFast = ACPConfigOption(
            id: "fast-mode", name: "Fast mode", type: "boolean", currentValue: .boolean(false))
        let currentFast = ACPConfigOption(
            id: "fast-mode", name: "Fast mode", type: "boolean", currentValue: .boolean(true))

        let merged = try #require(ACPConfigOption.mergingSuccessfulSetResponse(
            [staleFast],
            configId: "fast-mode",
            selectedValue: .boolean(true),
            currentConfigOptions: [currentFast]))

        #expect(merged.first?.currentValue == .boolean(true))
    }

    @Test("initial entries follow the preview's order and keep a choice it cannot check")
    func initialEntriesFollowThePreview() throws {
        let preview = [
            ACPConfigOption(id: "fast", name: "Fast", type: "boolean", currentValue: .boolean(false)),
            ACPConfigOption(id: "model", name: "Model", category: "model", currentValue: "opus",
                            options: [.init(id: "opus", name: "Opus"), .init(id: "sonnet", name: "Sonnet")]),
            // Previewed for opus, which has no "max" level; sonnet may.
            ACPConfigOption(id: "effort", name: "Effort", currentValue: "medium",
                            options: [.init(id: "medium", name: "Medium")]),
            ACPConfigOption(id: "sandbox", name: "Sandbox", type: "boolean", currentValue: .boolean(true)),
        ]

        let entries = ACPInitialConfigOption.entries(
            model: "sonnet",
            values: ["effort": .string("max"), "fast": .boolean(true), "gone": .string("x"), "sandbox": .string("off")],
            preview: preview)

        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries)) as? [NSDictionary]
        #expect(wire == [
            ["configId": "fast", "type": "boolean", "value": true],
            ["configId": "model", "type": "id", "value": "sonnet"],
            ["configId": "effort", "type": "id", "value": "max"],
        ])
    }
}
