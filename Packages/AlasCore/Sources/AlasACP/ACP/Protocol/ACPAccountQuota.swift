import Foundation

// ACP's unstable Quotas and Limits: the account quota an agent advertises
// with `agentCapabilities.quota`, read with `quota/status` and replaced
// whole by each `quota/status_update`. Not the per-turn `_meta.quota` of a
// prompt response (`ACPPromptQuota`).

/// One quota pool, such as a plan's usage windows or a credit balance.
public struct ACPQuotaPool: Codable, Equatable, Sendable, Identifiable {
    public let poolId: String
    public let label: String?
    public let description: String?
    public let url: URL?
    /// `available`, `exhausted`, `unavailable`, or an unknown value, which
    /// clients treat as `unavailable`. Nil when the agent does not know.
    public let state: String?
    public let meters: [ACPQuotaMeter]

    public var id: String { poolId }

    public init(poolId: String, label: String? = nil, description: String? = nil, url: URL? = nil,
                state: String? = nil, meters: [ACPQuotaMeter]) {
        self.poolId = poolId
        self.label = label
        self.description = description
        self.url = url
        self.state = state
        self.meters = meters
    }

    private enum CodingKeys: String, CodingKey { case poolId, label, description, url, state, meters }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        poolId = try c.decode(String.self, forKey: .poolId)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        url = (try? c.decodeIfPresent(String.self, forKey: .url))
            .flatMap(URL.init(string:))
            .flatMap { $0.scheme == "https" || $0.scheme == "http" ? $0 : nil }
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        meters = (try? c.decodeIfPresent([Lenient<ACPQuotaMeter>].self, forKey: .meters))?
            .compactMap(\.value) ?? []
    }
}

/// One measurement of a pool: a usage window, a balance, or a spend cap.
public struct ACPQuotaMeter: Codable, Equatable, Sendable, Identifiable {
    public let meterId: String
    public let label: String?
    /// 0 to 100; above 100 when the provider reports usage over the limit.
    public let usedPercent: Double?
    public let used: Double?
    public let limit: Double?
    public let remaining: Double?
    /// An ISO 4217 currency code, or a lowercase unit such as `credits`.
    public let unit: String?
    /// An ISO 8601 duration such as `PT5H` or `P7D`.
    public let window: String?
    public let resetsAt: Date?
    /// `ok`, `warning`, `exceeded`, or an unknown value.
    public let status: String?

    public var id: String { meterId }
    public var isExceeded: Bool { status == "exceeded" }

    public init(meterId: String, label: String? = nil, usedPercent: Double? = nil, used: Double? = nil,
                limit: Double? = nil, remaining: Double? = nil, unit: String? = nil, window: String? = nil,
                resetsAt: Date? = nil, status: String? = nil) {
        self.meterId = meterId
        self.label = label
        self.usedPercent = usedPercent
        self.used = used
        self.limit = limit
        self.remaining = remaining
        self.unit = unit
        self.window = window
        self.resetsAt = resetsAt
        self.status = status
    }

    private enum CodingKeys: String, CodingKey {
        case meterId, label, usedPercent, used, limit, remaining, unit, window, resetsAt, status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        meterId = try c.decode(String.self, forKey: .meterId)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        usedPercent = try? c.decodeIfPresent(Double.self, forKey: .usedPercent)
        used = try? c.decodeIfPresent(Double.self, forKey: .used)
        limit = try? c.decodeIfPresent(Double.self, forKey: .limit)
        remaining = try? c.decodeIfPresent(Double.self, forKey: .remaining)
        unit = try? c.decodeIfPresent(String.self, forKey: .unit)
        window = try? c.decodeIfPresent(String.self, forKey: .window)
        resetsAt = (try? c.decodeIfPresent(String.self, forKey: .resetsAt)).flatMap { $0 }
            .flatMap(ACPSessionIndexDates.parse)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(meterId, forKey: .meterId)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(usedPercent, forKey: .usedPercent)
        try c.encodeIfPresent(used, forKey: .used)
        try c.encodeIfPresent(limit, forKey: .limit)
        try c.encodeIfPresent(remaining, forKey: .remaining)
        try c.encodeIfPresent(unit, forKey: .unit)
        try c.encodeIfPresent(window, forKey: .window)
        try c.encodeIfPresent(resetsAt.map { ISO8601DateFormatter().string(from: $0) }, forKey: .resetsAt)
        try c.encodeIfPresent(status, forKey: .status)
    }
}

/// The body of a `quota/status` response and of a `quota/status_update`.
/// A pool or meter that does not decode is dropped, not the snapshot.
/// A `quota/status_update` push, stamped when the client received it, so a
/// push buffered before a `quota/status` request is not mistaken for one
/// newer than its answer.
public struct ACPQuotaStatusUpdate: Sendable {
    public let status: ACPQuotaStatus
    public let receivedAt: ContinuousClock.Instant

    public init(_ status: ACPQuotaStatus, receivedAt: ContinuousClock.Instant = .now) {
        self.status = status
        self.receivedAt = receivedAt
    }
}

public struct ACPQuotaStatus: Codable, Equatable, Sendable {
    public static let statusMethod = "quota/status"
    public static let updateMethod = "quota/status_update"

    public let pools: [ACPQuotaPool]

    public init(pools: [ACPQuotaPool]) {
        self.pools = pools
    }

    private enum CodingKeys: String, CodingKey { case pools }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pools = try c.decode([Lenient<ACPQuotaPool>].self, forKey: .pools).compactMap(\.value)
    }
}

private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}
