import Foundation

/// One `#N` / `!N` the composer's reference picker can offer, with whatever
/// its source already knew about it.
public struct UpstreamReferenceCandidate: Equatable, Sendable {
    public let reference: CodeHostReference
    public var title: String?
    public var kind: CodeHostReferenceSummary.Kind?
    public var state: CodeHostReferenceSummary.State?

    public init(
        reference: CodeHostReference,
        title: String? = nil,
        kind: CodeHostReferenceSummary.Kind? = nil,
        state: CodeHostReferenceSummary.State? = nil
    ) {
        self.reference = reference
        self.title = title
        self.kind = kind
        self.state = state
    }

    /// A looked-up summary is fresher than a source's copy.
    public func updated(with summary: CodeHostReferenceSummary) -> Self {
        Self(reference: reference, title: summary.title, kind: summary.kind, state: summary.state)
    }
}

/// Merging and ranking for the composer's `#`/`!` picker. Candidates come
/// from what Alas already knows, so nothing here asks the code host.
public enum UpstreamReferenceCompletion {
    public static let maxDisplay = 12

    /// One candidate per reference, at its first position: sources are
    /// passed most relevant first. A later duplicate fills in what the first
    /// lacked, so a bare transcript mention picks up a stack entry's title.
    public static func merged(_ candidates: [UpstreamReferenceCandidate]) -> [UpstreamReferenceCandidate] {
        var result: [UpstreamReferenceCandidate] = []
        var index: [CodeHostReference: Int] = [:]
        for candidate in candidates {
            guard let existing = index[candidate.reference] else {
                index[candidate.reference] = result.count
                result.append(candidate)
                continue
            }
            result[existing].title = result[existing].title ?? candidate.title
            result[existing].kind = result[existing].kind ?? candidate.kind
            result[existing].state = result[existing].state ?? candidate.state
        }
        return result
    }

    /// The candidates for `sigil` matching `query`. Digits match the start
    /// of the number, an exact number first; anything else matches titles,
    /// a word starting with it before a title containing it before a
    /// subsequence. Ties, and an empty query, keep the given order.
    public static func ranked(
        _ candidates: [UpstreamReferenceCandidate],
        sigil: CodeHostReference.Sigil,
        query: String,
        limit: Int = maxDisplay
    ) -> [UpstreamReferenceCandidate] {
        let pool = candidates.filter { $0.reference.sigil == sigil }
        guard !query.isEmpty else { return Array(pool.prefix(limit)) }
        let scored: [(candidate: UpstreamReferenceCandidate, score: Int)]
        if query.allSatisfy({ $0.isASCII && $0.isNumber }) {
            scored = pool.compactMap { candidate in
                let number = String(candidate.reference.number)
                guard number.hasPrefix(query) else { return nil }
                return (candidate, number == query ? 1 : 0)
            }
        } else {
            let needle = query.lowercased()
            scored = pool.compactMap { candidate in
                guard let title = candidate.title?.lowercased(), let score = titleScore(needle, in: title) else { return nil }
                return (candidate, score)
            }
        }
        // `sorted` is not stable; the enumeration offset keeps ties in order.
        return scored.enumerated()
            .sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }
            .prefix(limit)
            .map(\.element.candidate)
    }

    /// References in transcript `texts`, passed newest first, newest first
    /// within each text too: `#N` / `!N` tokens outside code and exact
    /// PR/MR/issue URLs of `repository`.
    public static func transcriptReferences(in texts: [String], repository: RemoteCodeHost) -> [CodeHostReference] {
        texts.flatMap { text -> [CodeHostReference] in
            let urls = UpstreamReferenceText.urlReferences(in: text, repository: repository)
            let tokens = UpstreamReferenceText.references(in: text, host: repository.kind).filter { token in
                !urls.contains { NSIntersectionRange($0.range, token.range).length > 0 }
            }
            return (urls + tokens).sorted { $0.range.location > $1.range.location }.map(\.reference)
        }
    }

    private static func titleScore(_ needle: String, in title: String) -> Int? {
        let words = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains(where: { $0.hasPrefix(needle) }) { return 3 }
        if title.contains(needle) { return 2 }
        var remaining = needle[...]
        for character in title where character == remaining.first {
            remaining = remaining.dropFirst()
            if remaining.isEmpty { return 1 }
        }
        return nil
    }
}
