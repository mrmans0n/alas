import Foundation
import Testing
@testable import AlasCore

@Suite("Upstream reference completion")
struct UpstreamReferenceCompletionTests {
    private func candidate(_ spelling: String, _ title: String? = nil,
                           kind: CodeHostReferenceSummary.Kind? = nil) -> UpstreamReferenceCandidate {
        UpstreamReferenceCandidate(reference: CodeHostReference(spelling: spelling)!, title: title, kind: kind)
    }

    @Test("a duplicate keeps the first position and fills in what it lacked")
    func mergeKeepsFirstAndFillsGaps() {
        let merged = UpstreamReferenceCompletion.merged([
            candidate("#12"),
            candidate("#7", "Older"),
            candidate("#12", "Add picker", kind: .reviewRequest),
            candidate("#7", "Ignored"),
        ])
        #expect(merged == [candidate("#12", "Add picker", kind: .reviewRequest), candidate("#7", "Older")])
    }

    @Test(
        "digits match number prefixes with the exact number first; words match titles by word, substring, then subsequence",
        arguments: [
            ("", ["#123", "#12", "#45", "#9"]),
            ("12", ["#12", "#123"]),
            ("4", ["#45"]),
            ("pick", ["#45", "#12"]),
            ("trcr", ["#9"]),
            ("zzz", []),
        ]
    )
    func ranking(query: String, expected: [String]) {
        let candidates = [
            candidate("#123", nil),
            candidate("#12", "Repicking the base"),
            candidate("!12", "Merge request"),
            candidate("#45", "Add reference picker"),
            candidate("#9", "Track crashes"),
        ]
        let ranked = UpstreamReferenceCompletion.ranked(candidates, sigil: .hash, query: query)
        #expect(ranked.map(\.reference.spelling) == expected)
    }

    @Test("transcript references come newest first, URLs of the repository included, code skipped")
    func transcriptOrder() {
        let repository = RemoteCodeHost(
            kind: .github, host: "github.com", webURL: URL(string: "https://github.com/mrmans0n/alas")!
        )
        let references = UpstreamReferenceCompletion.transcriptReferences(
            in: [
                "Opened https://github.com/mrmans0n/alas/pull/30 after #20",
                "See #10 and `#99`, not https://github.com/other/repo/pull/5",
            ],
            repository: repository
        )
        #expect(references.map(\.spelling) == ["#20", "#30", "#10"])
    }
}
