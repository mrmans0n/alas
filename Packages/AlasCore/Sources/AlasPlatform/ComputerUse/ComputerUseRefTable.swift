/// Refs of one window in one session's snapshot: a ref follows its element across reads.
public struct ComputerUseRefTable: Sendable, Equatable {
    public static let maxNumber = 99_999

    private var refByHandle: [Int: String] = [:]
    private var nextNumber = 1

    /// Refs of the read last assigned that named the same element in the read before; empty after
    /// a first read or a restart, when a ref's number says nothing about what it named before.
    public private(set) var carried: Set<String> = []

    public init() {}

    /// Stable ref -> handle in the read last assigned.
    public var handles: [String: Int] {
        Dictionary(uniqueKeysWithValues: refByHandle.map { ($0.value, $0.key) })
    }

    /// `walk`: the read's nodes in walk order, each with its walk ref and handle (nil when the
    /// node has none). `matches`: new handle -> handle of the same element in the previous read.
    /// Returns walk ref -> stable ref for every node, and updates the table to this read.
    /// A number is never reused; when the numbers run out the table restarts from e1.
    public mutating func assign(
        walk: [(walkRef: String, handle: Int?)], matches: [Int: Int]
    ) -> [String: String] {
        var reused: [String?] = []
        var claimed = Set<String>()
        for node in walk {
            if let handle = node.handle, let old = matches[handle],
               let ref = refByHandle[old], claimed.insert(ref).inserted {
                reused.append(ref)
            } else {
                reused.append(nil)
            }
        }
        let fresh = reused.reduce(0) { $0 + ($1 == nil ? 1 : 0) }
        if nextNumber - 1 + fresh > Self.maxNumber {
            refByHandle = [:]
            nextNumber = 1
            reused = Array(repeating: nil, count: walk.count)
        }
        carried = Set(reused.compactMap { $0 })

        var result: [String: String] = [:]
        var next: [Int: String] = [:]
        for (node, kept) in zip(walk, reused) {
            let ref: String
            if let kept {
                ref = kept
            } else {
                ref = "e\(nextNumber)"
                nextNumber += 1
            }
            result[node.walkRef] = ref
            if let handle = node.handle { next[handle] = ref }
        }
        refByHandle = next
        return result
    }
}
