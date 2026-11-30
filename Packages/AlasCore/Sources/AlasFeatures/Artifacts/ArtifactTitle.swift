import Foundation
import AlasFoundation

/// The title of a published file when the agent gave none: the HTML
/// `<title>`, else the first Markdown `#` heading, else the file name.
public enum ArtifactTitle {
    public static let maxScalars = 120
    public static let scanBytes = 64 * 1024

    /// Collapses whitespace runs to one space and cuts to `maxScalars` scalars.
    public static func clamp(_ title: String) -> String {
        let collapsed = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(String.UnicodeScalarView(collapsed.unicodeScalars.prefix(maxScalars)))
    }

    public static func derive(from data: Data, kind: ArtifactKind, fileName: String) -> String {
        let text = String(decoding: data.prefix(scanBytes), as: UTF8.self)
        let found: String? = switch kind {
        case .html: htmlTitle(in: text)
        case .markdown: markdownHeading(in: text)
        case .image, .other: nil
        }
        let title = found.map(clamp) ?? ""
        return title.isEmpty ? clamp(fileName) : title
    }

    private static func htmlTitle(in text: String) -> String? {
        guard let open = text.range(of: "<title", options: .caseInsensitive),
              let openEnd = text.range(of: ">", range: open.upperBound..<text.endIndex),
              let close = text.range(of: "</title", options: .caseInsensitive, range: openEnd.upperBound..<text.endIndex)
        else { return nil }
        return String(text[openEnd.upperBound..<close.lowerBound])
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func markdownHeading(in text: String) -> String? {
        var fence: String?
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let marker = ["```", "~~~"].first { line.hasPrefix($0) }
            if let open = fence {
                if marker == open { fence = nil }
            } else if let marker {
                fence = marker
            } else if line.hasPrefix("# ") {
                return String(line.dropFirst(2))
            }
        }
        return nil
    }
}
