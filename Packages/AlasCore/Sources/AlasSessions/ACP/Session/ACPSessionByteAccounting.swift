#if DEBUG
import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode

@MainActor
extension ACPSession {
    /// Sum of approximate UTF-8 byte sizes across every message in the transcript.
    /// Tool-call `content` and `preview` are counted in full; locations are
    /// counted by their joined path length.
    public func transcriptByteEstimate() -> UInt64 {
        var total: UInt64 = 0
        for m in transcript.messages {
            switch m {
            case .user(_, _, let text, let atts, _, _):
                total &+= UInt64(text.utf8.count)
                for a in atts {
                    total &+= UInt64(a.uri.utf8.count)
                    total &+= UInt64(a.name?.utf8.count ?? 0)
                    for path in a.fileChangeReport?.paths ?? [] { total &+= UInt64(path.utf8.count) }
                }
            case .agent(_, _, let buf), .thought(_, _, let buf):
                total &+= UInt64(buf.value.utf8.count)
            case .toolCall(let tc):
                total &+= UInt64(tc.content.utf8.count)
                total &+= UInt64(tc.preview?.utf8.count ?? 0)
                total &+= UInt64(tc.rawInput?.utf8.count ?? 0)
                total &+= UInt64(tc.title.utf8.count)
                for path in tc.locations { total &+= UInt64(path.utf8.count) }
            case .fileEdit(_, let edit):
                total &+= UInt64(edit.path.utf8.count)
            case .plan(_, let items):
                for item in items { total &+= UInt64(item.content.utf8.count) }
            case .planDocument(_, let document):
                total &+= UInt64(document.markdown?.utf8.count ?? 0)
                total &+= UInt64(document.file?.path.utf8.count ?? 0)
            case .systemNotice(_, let text):
                total &+= UInt64(text.utf8.count)
            case .failureIncident(_, let incident):
                total &+= UInt64(incident.displayText.utf8.count)
            case .questionAnswer(let answer):
                total &+= UInt64(answer.displayText.utf8.count)
            case .outcomeCard(let card):
                total &+= UInt64(card.text.utf8.count)
            case .visualAid(let visual):
                total &+= UInt64(visual.title.utf8.count + visual.html.utf8.count)
            case .artifact(let reference):
                total &+= UInt64(reference.title.utf8.count + reference.path.utf8.count)
            }
        }
        return total
    }

    /// What the transcript's render state retains, mostly parsed markdown.
    public func markdownCacheByteEstimate() -> UInt64 {
        transcript.renderState?.byteEstimate ?? 0
    }
}
#endif
