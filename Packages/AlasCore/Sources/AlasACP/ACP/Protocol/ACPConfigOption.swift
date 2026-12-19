import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode

/// Per-session configurable option advertised by the agent in
/// `session/new`. Wire format follows
/// https://agentclientprotocol.com/protocol/session-config-options —
/// select options are rendered as chips, boolean options as toggles.
public struct ACPConfigOption: Codable, Equatable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let type: String           // "select" or negotiated "boolean"; other shapes ignored
    public let category: String?      // e.g. "ThoughtLevel" — used as a routing hint
    public let currentValue: ACPConfigValue?
    public let options: [ACPConfigOptionItem]
    /// The value the adapter recommends, from `_meta.recommendedConfigValue`.
    /// Display only: it never selects anything, and `ChipSpec` drops one the
    /// option doesn't advertise. It isn't encoded, so only a live adapter
    /// message can set it, never a stored copy.
    public let recommendedValue: String?

    public var currentStringValue: String? {
        guard case .string(let value) = currentValue else { return nil }
        return value
    }

    public var currentBoolValue: Bool? {
        guard case .boolean(let value) = currentValue else { return nil }
        return value
    }

    public enum CodingKeys: String, CodingKey, Sendable {
        case id, name, type, category, currentValue, options
        case meta = "_meta"
    }

    private struct Metadata: Decodable {
        struct Recommendation: Decodable {
            let version: Int
            let value: String
        }

        let recommendedConfigValue: Recommendation?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        type = (try? c.decode(String.self, forKey: .type)) ?? "select"
        category = try? c.decode(String.self, forKey: .category)
        currentValue = try? c.decode(ACPConfigValue.self, forKey: .currentValue)
        options = (try? c.decode([ACPConfigOptionItem].self, forKey: .options)) ?? []
        let recommendation = (try? c.decodeIfPresent(Metadata.self, forKey: .meta))?.recommendedConfigValue
        recommendedValue = recommendation?.version == 1 ? recommendation?.value : nil
    }

    public init(id: String, name: String, type: String = "select",
         category: String? = nil, currentValue: String? = nil,
         options: [ACPConfigOptionItem] = []) {
        self.init(
            id: id,
            name: name,
            type: type,
            category: category,
            currentValue: currentValue.map(ACPConfigValue.string),
            options: options)
    }

    public init(id: String, name: String, type: String = "select",
         category: String? = nil, currentValue: ACPConfigValue?,
         options: [ACPConfigOptionItem] = [], recommendedValue: String? = nil) {
        self.id = id
        self.name = name
        self.type = type
        self.category = category
        self.currentValue = currentValue
        self.options = options
        self.recommendedValue = recommendedValue
    }

    /// This option with another selection. Everything the adapter said about it stays.
    public func withCurrentValue(_ value: ACPConfigValue?) -> ACPConfigOption {
        ACPConfigOption(id: id, name: name, type: type, category: category,
                        currentValue: value, options: options, recommendedValue: recommendedValue)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(currentValue, forKey: .currentValue)
        try c.encode(options, forKey: .options)
    }

    public static func currentValues(in options: [ACPConfigOption]) -> [String: ACPConfigValue] {
        var values: [String: ACPConfigValue] = [:]
        values.reserveCapacity(options.count)
        for option in options {
            if let value = option.currentValue {
                values[option.id] = value
            }
        }
        return values
    }

    /// A value saved before this option changed type, as it reads now.
    /// codex-acp 2.16 replaced the Fast mode boolean with the Speed select.
    public func migratingPersistedValue(_ value: ACPConfigValue) -> ACPConfigValue {
        guard type == "select", category == "speed", case .boolean(let isFast) = value else { return value }
        let id = isFast ? "fast" : "off"
        return options.contains { $0.id == id } ? .string(id) : value
    }

    public func acceptsPersistedValue(_ value: ACPConfigValue) -> Bool {
        switch (type, value) {
        case ("boolean", .boolean):
            return true
        case ("select", .string(let id)):
            return options.contains { $0.id == id }
        default:
            return false
        }
    }

    public static func mergingSuccessfulSetResponse(
        _ configOptions: [ACPConfigOption],
        configId: String,
        selectedValue: ACPConfigValue,
        currentConfigOptions: [ACPConfigOption],
        baselineConfigOptions: [ACPConfigOption]? = nil,
        baselineConfigOptionsRevision: Int? = nil,
        currentConfigOptionsRevision: Int? = nil
    ) -> [ACPConfigOption]? {
        guard currentConfigOptions.first(where: { $0.id == configId })?.currentValue == selectedValue else {
            return nil
        }

        var merged: [ACPConfigOption] = []
        for option in configOptions {
            if option.id == configId {
                if let baselineConfigOptions,
                   let baseline = baselineConfigOptions.first(where: { $0.id == option.id }),
                   let current = currentConfigOptions.first(where: { $0.id == option.id }),
                   current != baseline {
                    merged.append(current)
                    continue
                }
                merged.append(option.withCurrentValue(selectedValue))
                continue
            }
            if let baselineConfigOptions,
               let baseline = baselineConfigOptions.first(where: { $0.id == option.id }) {
                guard let current = currentConfigOptions.first(where: { $0.id == option.id }) else {
                    continue
                }
                merged.append(current == baseline ? option : current)
                continue
            }
            if let baselineConfigOptions,
               baselineConfigOptions.contains(where: { $0.id == option.id }) == false {
                if let current = currentConfigOptions.first(where: { $0.id == option.id }) {
                    merged.append(current)
                } else if baselineConfigOptionsRevision == nil
                    || baselineConfigOptionsRevision == currentConfigOptionsRevision {
                    merged.append(option)
                }
                continue
            }
            merged.append(option)
        }
        if let baselineConfigOptions {
            let mergedIds = Set(merged.map(\.id))
            merged.append(contentsOf: currentConfigOptions.filter { current in
                guard !mergedIds.contains(current.id) else { return false }
                guard let baseline = baselineConfigOptions.first(where: { $0.id == current.id }) else {
                    return true
                }
                return current != baseline
            })
        }
        return merged
    }
}

/// A model's effort levels and the one the adapter recommends, from a `model`
/// option entry's `_meta.reasoningEfforts` (our Claude and Codex adapter forks).
public struct ACPModelReasoningEfforts: Decodable, Equatable, Hashable, Sendable {
    public let values: [String]
    public let recommended: String?

    public init(values: [String], recommended: String? = nil) {
        self.values = values
        self.recommended = recommended
    }
}

public struct ACPConfigOptionItem: Codable, Equatable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    public let kind: ACPModeKind?
    /// On a `model` option entry: that model's effort levels. Not encoded,
    /// like `ACPConfigOption.recommendedValue`, so only a live adapter message
    /// sets it.
    public let reasoningEfforts: ACPModelReasoningEfforts?

    public init(id: String, name: String, description: String? = nil, kind: ACPModeKind? = nil,
                reasoningEfforts: ACPModelReasoningEfforts? = nil) {
        self.id = id
        self.name = name
        self.description = description
        self.kind = kind
        self.reasoningEfforts = reasoningEfforts
    }

    private struct EffortsMetadata: Decodable {
        struct Efforts: Decodable {
            let version: Int
            let values: [String]
            let recommended: String?
        }
        let reasoningEfforts: Efforts?
    }

    // Wire format uses `value` for the option identifier; accept both
    // shapes so older draft payloads (which used `id`) keep decoding.
    public enum CodingKeys: String, CodingKey, Sendable { case id, value, name, description, meta = "_meta" }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try? c.decode(String.self, forKey: .value) {
            id = v
        } else {
            id = try c.decode(String.self, forKey: .id)
        }
        name = try c.decode(String.self, forKey: .name)
        description = try? c.decode(String.self, forKey: .description)
        let meta = (try? c.decodeIfPresent(ACPModeKindMetadata.self, forKey: .meta)) ?? nil
        kind = meta?.kind.flatMap(ACPModeKind.init(rawValue:))
        let efforts = ((try? c.decodeIfPresent(EffortsMetadata.self, forKey: .meta)) ?? nil)?.reasoningEfforts
        reasoningEfforts = efforts.flatMap {
            $0.version == 1 && !$0.values.isEmpty ? ACPModelReasoningEfforts(values: $0.values, recommended: $0.recommended) : nil
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .value)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(description, forKey: .description)
    }
}

/// Params for the `session/set_config_option` request — the method that
/// pushes a new selected value back to the agent.
public struct ACPSessionSetConfigOptionParams: Codable, Equatable, Sendable {
    public let sessionId: String
    public let configId: String
    public let value: ACPConfigValue

    public enum CodingKeys: String, CodingKey, Sendable {
        case sessionId, configId, type, value
    }

    public init(sessionId: String, configId: String, value: ACPConfigValue) {
        self.sessionId = sessionId
        self.configId = configId
        self.value = value
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        configId = try c.decode(String.self, forKey: .configId)
        value = try c.decode(ACPConfigValue.self, forKey: .value)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(configId, forKey: .configId)
        switch value {
        case .string:
            try c.encode("id", forKey: .type)
        case .boolean:
            try c.encode("boolean", forKey: .type)
        }
        try c.encode(value, forKey: .value)
    }
}

/// One value sent with `session/new`, `session/load`, `session/resume` or
/// `session/fork` to an agent that advertised `sessionCapabilities.options`.
/// The agent applies the entries in order and skips one it no longer knows
/// or accepts; the setup response carries the values it actually used.
public struct ACPInitialConfigOption: Codable, Equatable, Sendable {
    public let configId: String
    public let value: ACPConfigValue

    public enum CodingKeys: String, CodingKey, Sendable {
        case configId, type, value
    }

    public init(configId: String, value: ACPConfigValue) {
        self.configId = configId
        self.value = value
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configId = try c.decode(String.self, forKey: .configId)
        value = try c.decode(ACPConfigValue.self, forKey: .value)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(configId, forKey: .configId)
        switch value {
        case .string: try c.encode("id", forKey: .type)
        case .boolean: try c.encode("boolean", forKey: .type)
        }
        try c.encode(value, forKey: .value)
    }

    /// The entries for a chosen `model` and `values` (by option id), in the
    /// order `preview` lists their options, as the agent asks: a model entry
    /// can change what the entries after it accept. A value the preview's
    /// option does not list is still sent, because the option was previewed
    /// for the default model. A choice with no option in the preview is left
    /// out, for the caller to set once the session exists.
    public static func entries(
        model: String?,
        values: [String: ACPConfigValue],
        preview: [ACPConfigOption]
    ) -> [ACPInitialConfigOption] {
        let modelOptionId = model == nil ? nil : preview.first {
            $0.type == "select" && !$0.options.isEmpty && ($0.category == "model" || $0.category == "Model")
        }?.id
        return preview.compactMap { option in
            if option.id == modelOptionId, let model {
                return ACPInitialConfigOption(configId: option.id, value: .string(model))
            }
            guard let value = values[option.id] else { return nil }
            switch (option.type, value) {
            case ("boolean", .boolean), ("select", .string):
                return ACPInitialConfigOption(configId: option.id, value: value)
            default:
                return nil
            }
        }
    }
}

/// Params for `session/options`: the options a session would start with in
/// `cwd`, or the ones `sessionId` would restore or fork with, without
/// creating or touching a session.
public struct ACPSessionOptionsParams: Codable, Equatable, Sendable {
    public let cwd: String
    public let additionalDirectories: [String]?
    public let sessionId: String?

    public init(cwd: String, additionalDirectories: [String] = [], sessionId: String? = nil) {
        self.cwd = cwd
        self.additionalDirectories = additionalDirectories.isEmpty ? nil : additionalDirectories
        self.sessionId = sessionId
    }
}

/// Result of `session/set_config_option`. The agent returns the complete
/// refreshed `configOptions` list because a single change can ripple to
/// dependent options (e.g. codex's reasoning effort altering available
/// model variants). Empty when the agent doesn't echo state back; the
/// caller keeps its optimistic local update in that case.
public struct ACPSessionSetConfigOptionResult: Codable, Equatable, Sendable {
    public let configOptions: [ACPConfigOption]

    public enum CodingKeys: String, CodingKey, Sendable { case configOptions }

    public init(configOptions: [ACPConfigOption] = []) {
        self.configOptions = configOptions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configOptions = (try? c.decode([ACPConfigOption].self, forKey: .configOptions)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(configOptions, forKey: .configOptions)
    }
}
